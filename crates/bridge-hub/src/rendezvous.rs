use std::time::{Duration, SystemTime, UNIX_EPOCH};

use reqwest::Client;
use serde::{Deserialize, Serialize};

use crate::e2ee::{aead_open, aead_seal, hkdf_sha256_32, sha256_bytes};

const NTFY_BASE: &str = "https://ntfy.sh";

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RelayEndpointsPayload {
    pub v: u8,
    pub host_name: String,
    pub endpoints: Vec<String>,
    pub ts: i64,
}

pub fn derive_topic(relay_secret: &str) -> String {
    let h = sha256_bytes(format!("ab-topic-v1:{relay_secret}").as_bytes());
    let hex_str = hex::encode(h);
    format!("ab-{}", &hex_str[..24])
}

fn derive_relay_key(relay_secret: &str) -> [u8; 32] {
    hkdf_sha256_32(relay_secret.as_bytes(), b"", b"ab2:relay:v2")
}

pub fn encrypt_relay_payload(relay_secret: &str, plaintext: &[u8]) -> String {
    let topic = derive_topic(relay_secret);
    let key = derive_relay_key(relay_secret);
    let aad = format!("ab2:relay:{topic}");
    aead_seal(&key, aad.as_bytes(), plaintext)
}

pub fn decrypt_relay_payload(relay_secret: &str, encoded: &str) -> Option<Vec<u8>> {
    let topic = derive_topic(relay_secret);
    let key = derive_relay_key(relay_secret);
    let aad = format!("ab2:relay:{topic}");
    aead_open(&key, aad.as_bytes(), encoded)
}

pub async fn publish_endpoints(
    http: &Client,
    relay_secret: &str,
    host_name: &str,
    endpoints: &[String],
) -> Result<(), String> {
    if relay_secret.trim().is_empty() || endpoints.is_empty() {
        return Ok(());
    }
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let payload = RelayEndpointsPayload {
        v: 2,
        host_name: host_name.to_string(),
        endpoints: endpoints.to_vec(),
        ts,
    };
    let json_bytes = serde_json::to_vec(&payload).map_err(|e| e.to_string())?;
    let blob = encrypt_relay_payload(relay_secret, &json_bytes);
    let topic = derive_topic(relay_secret);
    let url = format!("{NTFY_BASE}/{topic}");

    let res = http
        .post(&url)
        .timeout(Duration::from_secs(10))
        .body(blob)
        .send()
        .await
        .map_err(|e| format!("发布无线寻址信息失败: {e}"))?;

    if !res.status().is_success() {
        return Err(format!("发布无线寻址信息返回 HTTP {}", res.status()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_chacha20_relay() {
        let secret = "test-relay-secret-1234567890abcdef";
        let msg = br#"{"v":2,"hostName":"office-pc","endpoints":["https://a.example.com"],"ts":123}"#;
        let blob = encrypt_relay_payload(secret, msg);
        assert!(blob.starts_with("ab2."));
        let plain = decrypt_relay_payload(secret, &blob).expect("decrypt ok");
        assert_eq!(plain, msg);
        assert!(decrypt_relay_payload("wrong-secret", &blob).is_none());
    }
}
