//! Optional RPC transport. Only the owning encrypted WebSocket can signal this peer.
use super::{encrypted_rpc, AppState};
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::Duration;
use tokio::sync::mpsc;
use webrtc::{
    api::APIBuilder,
    data_channel::{data_channel_message::DataChannelMessage, RTCDataChannel},
    ice_transport::{ice_candidate::RTCIceCandidateInit, ice_server::RTCIceServer},
    peer_connection::{
        configuration::RTCConfiguration, sdp::session_description::RTCSessionDescription,
        RTCPeerConnection,
    },
};

type Out = mpsc::UnboundedSender<String>;
const MAX_FRAME: usize = 12 * 1024;

#[derive(Default)]
pub(super) struct Signaling {
    started: bool,
    candidates: Option<mpsc::Sender<String>>,
}

fn data_mid(sdp: &str) -> Option<String> {
    if sdp.len() > 16 * 1024 {
        return None;
    }
    let mut media = sdp.lines().filter(|s| s.starts_with("m="));
    if !media.next()?.starts_with("m=application ") || media.next().is_some() {
        return None;
    }
    let mut mids = sdp.lines().filter_map(|l| l.strip_prefix("a=mid:"));
    let mid = mids.next()?;
    if mid.is_empty() || mid.len() > 64 || mids.next().is_some() {
        return None;
    }
    Some(mid.to_owned())
}

impl Signaling {
    pub(super) fn receive(&mut self, state: &AppState, kid: &str, out: &Out, frame: Value) {
        match frame["type"].as_str() {
            Some("rtc.offer") if !self.started => {
                self.started = true;
                let Some(sdp) = frame["sdp"].as_str() else {
                    return;
                };
                let Some(mid) = data_mid(sdp) else { return };
                if state.auth.resolve_e2ee_device(kid).is_none() {
                    return;
                }
                let (tx, rx) = mpsc::channel(64);
                self.candidates = Some(tx);
                let (state, kid, out, sdp) =
                    (state.clone(), kid.to_owned(), out.clone(), sdp.to_owned());
                tokio::spawn(async move {
                    let config = RTCConfiguration {
                        ice_servers: vec![RTCIceServer {
                            urls: vec![
                                "stun:stun.cloudflare.com:3478".into(),
                                "stun:stun.l.google.com:19302".into(),
                            ],
                            ..Default::default()
                        }],
                        ..Default::default()
                    };
                    let Ok(pc) = APIBuilder::new().build().new_peer_connection(config).await else {
                        return;
                    };
                    let _ = serve(&pc, state, kid, &out, sdp, mid, rx).await;
                    let _ = pc.close().await;
                    let _ = out.send(json!({"type":"rtc.closed"}).to_string());
                });
            }
            Some("rtc.ice") => {
                if let (Some(tx), Some(line)) = (&self.candidates, frame["candidate"].as_str()) {
                    if line.starts_with("candidate:")
                        && line.len() <= 1024
                        && !line.contains(['\r', '\n'])
                    {
                        let _ = tx.try_send(line.to_owned());
                    }
                }
            }
            Some("rtc.close") => self.candidates = None,
            _ => {}
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    id: u64,
    epk: String,
    body: String,
}

fn request(bytes: &[u8], last: u64) -> Option<Request> {
    if bytes.len() > MAX_FRAME {
        return None;
    }
    let r: Request = serde_json::from_slice(bytes).ok()?;
    (r.id > last && !r.epk.is_empty() && r.epk.len() <= 64 && !r.body.is_empty()).then_some(r)
}

async fn serve(
    pc: &RTCPeerConnection,
    state: AppState,
    kid: String,
    out: &Out,
    offer: String,
    mid: String,
    mut ice: mpsc::Receiver<String>,
) -> webrtc::error::Result<()> {
    let wire = out.clone();
    pc.on_ice_candidate(Box::new(move |candidate| {
        if let Some(c) = candidate.and_then(|c| c.to_json().ok()) {
            let _ = wire.send(json!({"type":"rtc.ice","candidate":c.candidate}).to_string());
        }
        Box::pin(async {})
    }));

    let (inbox, mut messages) = mpsc::channel::<(Arc<RTCDataChannel>, DataChannelMessage)>(4);
    let claimed = AtomicBool::new(false);
    pc.on_data_channel(Box::new(move |dc| {
        let inbox = inbox.clone();
        let accept = dc.label() == "roam.rpc.v1" && !claimed.swap(true, Ordering::Relaxed);
        Box::pin(async move {
            if !accept {
                let _ = dc.close().await;
                return;
            }
            let weak = Arc::downgrade(&dc);
            dc.on_message(Box::new(move |message| {
                if message.is_string && message.data.len() <= MAX_FRAME {
                    if let Some(channel) = weak.upgrade() {
                        let _ = inbox.try_send((channel, message));
                    }
                }
                Box::pin(async {})
            }));
        })
    }));

    pc.set_remote_description(RTCSessionDescription::offer(offer)?)
        .await?;
    let answer = pc.create_answer(None).await?;
    let sdp = answer.sdp.clone();
    pc.set_local_description(answer).await?;
    let _ = out.send(json!({"type":"rtc.answer","sdp":sdp}).to_string());

    let expires = tokio::time::sleep(Duration::from_secs(18));
    tokio::pin!(expires);
    let mut last = 0;
    let mut count = 0;
    loop {
        tokio::select! {
            biased;
            _ = &mut expires, if last == 0 => break,
            candidate = ice.recv() => {
                let Some(candidate) = candidate else { break };
                count += 1;
                if count > 64 { break; }
                // The authenticated offer has exactly one data section. Never forward
                // a native floating-point media index from the signaling layer.
                let _ = pc.add_ice_candidate(RTCIceCandidateInit {
                    candidate, sdp_mid: Some(mid.clone()), sdp_mline_index: Some(0),
                    username_fragment: None,
                }).await;
            }
            Some((channel, message)) = messages.recv() => {
                let Some(r) = request(&message.data, last) else { break };
                last = r.id;
                let Ok((epk, body)) = encrypted_rpc(&state, &kid, &r.epk, &r.body).await else { break };
                let reply = json!({"type":"rtc.result","id":last,"epk":epk,"body":body}).to_string();
                // Large replies keep their existing E2EE envelope. Never replay the request.
                if reply.len() > MAX_FRAME || channel.send_text(reply.clone()).await.is_err() {
                    let _ = out.send(reply);
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::e2ee::{aead_seal, derive_device_key_id, derive_rpc_req_key, sha256_bytes};
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};

    #[tokio::test]
    async fn direct_and_http_share_replay_and_revocation_checks() {
        let hub = crate::start_hub(crate::HubConfig {
            host: "127.0.0.1".into(),
            port: 0,
            disable_tunnel: true,
            ..Default::default()
        })
        .await
        .unwrap();
        let auth = &hub.state.auth;
        let (device, token) = auth.pair_with_token(&auth.pair_token(), "test").unwrap();
        let kid = derive_device_key_id(&hex::encode(sha256_bytes(token.as_bytes())));
        let (_, master) = auth.resolve_e2ee_device(&kid).unwrap();
        let key = x25519_dalek::StaticSecret::from(rand::random::<[u8; 32]>());
        let epk = URL_SAFE_NO_PAD.encode(x25519_dalek::PublicKey::from(&key).as_bytes());
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis();
        let payload =
            json!({"method":"GET","path":"/api/v1/rtc/probe","nonce":"first","ts":ts}).to_string();
        let frame = aead_seal(
            &derive_rpc_req_key(&master),
            format!("ab2:rpc:req:{kid}:{epk}").as_bytes(),
            payload.as_bytes(),
        );
        assert!(encrypted_rpc(&hub.state, &kid, &epk, &payload)
            .await
            .is_err());
        assert!(encrypted_rpc(&hub.state, &kid, &epk, &frame).await.is_ok());
        let response = reqwest::Client::builder()
            .no_proxy()
            .build()
            .unwrap()
            .post(format!("http://{}/api/v1/e2ee/rpc", hub.addr))
            .header("x-ab-key-id", &kid)
            .header("x-ab-epk", &epk)
            .body(frame.clone())
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), 401);
        assert!(response.text().await.unwrap().contains("replayed"));
        assert!(auth.revoke_device(&device));
        let (code, message) = encrypted_rpc(&hub.state, &kid, &epk, &frame)
            .await
            .unwrap_err();
        assert_eq!(code, 401);
        assert!(message.contains("revoked"));
    }
    #[test]
    fn require_one_unambiguous_data_section() {
        let s = "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=mid:data\r\n";
        assert_eq!(data_mid(s).as_deref(), Some("data"));
        assert_eq!(data_mid(&format!("{s}m=audio 9 RTP/AVP 0\r\n")), None);
        assert_eq!(data_mid(&format!("{s}a=mid:other\r\n")), None);
        assert_eq!(data_mid("m=application 9\r\n"), None);
    }

    #[test]
    fn direct_frames_are_bounded_and_monotonic() {
        let bytes = br#"{"id":4,"epk":"key","body":"sealed"}"#;
        assert!(request(bytes, 3).is_some());
        assert!(request(bytes, 4).is_none());
        assert!(request(bytes, 5).is_none());
        assert!(request(br#"{"id":7,"kid":"other","epk":"k","body":"b"}"#, 0).is_none());
        assert!(request(&[b' '; MAX_FRAME + 1], 0).is_none());
    }
}
