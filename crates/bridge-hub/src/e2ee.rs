use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Nonce};
use hkdf::Hkdf;
use rand::RngCore;
use sha2::{Digest, Sha256};
use x25519_dalek::{PublicKey, StaticSecret};

const REPLAY_WINDOW_MS: i64 = 120_000;

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hasher.finalize().into()
}

pub fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    let mut k_block = [0u8; 64];
    if key.len() > 64 {
        let kh = sha256_bytes(key);
        k_block[..32].copy_from_slice(&kh);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= k_block[i];
        opad[i] ^= k_block[i];
    }
    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(msg);
    let inner_hash: [u8; 32] = inner.finalize().into();

    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_hash);
    outer.finalize().into()
}

pub fn hkdf_sha256_32(ikm: &[u8], salt: &[u8], info: &[u8]) -> [u8; 32] {
    let hk = Hkdf::<Sha256>::new(if salt.is_empty() { None } else { Some(salt) }, ikm);
    let mut okm = [0u8; 32];
    hk.expand(info, &mut okm)
        .expect("32-byte HKDF-SHA256 output is always valid");
    okm
}

pub fn ct_eq_bytes(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Non-secret 16-char key identifier derived from `token_hash`.
pub fn derive_device_key_id(token_hash: &str) -> String {
    let h = sha256_bytes(format!("ab-did-v1:{token_hash}").as_bytes());
    hex::encode(h)[..16].to_string()
}

/// Per-device 256-bit E2EE v2 master key derived from `token_hash` + `relay_secret`.
pub fn derive_device_master_key(token_hash: &str, relay_secret: &str) -> [u8; 32] {
    sha256_bytes(format!("ab-e2ee-v2:{token_hash}:{relay_secret}").as_bytes())
}

/// One-time pairing keys derived from the out-of-band QR `pair_token`.
pub fn derive_pair_keys(pair_token: &str) -> ([u8; 32], [u8; 32]) {
    let ikm = sha256_bytes(format!("ab-pair-v2:{pair_token}").as_bytes());
    let k_req = hkdf_sha256_32(&ikm, b"", b"ab2:pair:req");
    let k_resp = hkdf_sha256_32(&ikm, b"", b"ab2:pair:resp");
    (k_req, k_resp)
}

pub fn derive_rpc_req_key(master: &[u8; 32]) -> [u8; 32] {
    hkdf_sha256_32(master, b"", b"ab2:rpc:req")
}

pub fn derive_rpc_resp_key(dh_shared: &[u8; 32], master: &[u8; 32], req_nonce: &str) -> [u8; 32] {
    let mut ikm = [0u8; 64];
    ikm[..32].copy_from_slice(dh_shared);
    ikm[32..].copy_from_slice(master);
    hkdf_sha256_32(&ikm, req_nonce.as_bytes(), b"ab2:rpc:resp")
}

pub fn derive_ws_auth_key(master: &[u8; 32]) -> [u8; 32] {
    hkdf_sha256_32(master, b"", b"ab2:ws:auth")
}

pub fn derive_ws_session_keys(
    dh_shared: &[u8; 32],
    master: &[u8; 32],
    kid: &str,
    ts: i64,
    nonce: &str,
) -> ([u8; 32], [u8; 32]) {
    let mut ikm = [0u8; 64];
    ikm[..32].copy_from_slice(dh_shared);
    ikm[32..].copy_from_slice(master);
    let salt = format!("ab2-ws:{kid}:{ts}:{nonce}");
    let k_c2s = hkdf_sha256_32(&ikm, salt.as_bytes(), b"ab2:ws:c2s");
    let k_s2c = hkdf_sha256_32(&ikm, salt.as_bytes(), b"ab2:ws:s2c");
    (k_c2s, k_s2c)
}

/// Generate a fresh ephemeral X25519 keypair and compute Diffie-Hellman with peer's base64url public key.
pub fn ephemeral_x25519_exchange(peer_pub_b64: &str) -> Option<(String, [u8; 32])> {
    let peer_bytes = URL_SAFE_NO_PAD.decode(peer_pub_b64.trim()).ok()?;
    let peer_arr: [u8; 32] = peer_bytes.try_into().ok()?;
    let peer_pub = PublicKey::from(peer_arr);

    let mut priv_bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut priv_bytes);
    let my_secret = StaticSecret::from(priv_bytes);
    let my_pub = PublicKey::from(&my_secret);
    let shared = my_secret.diffie_hellman(&peer_pub);
    let shared_bytes = shared.to_bytes();
    // Reject all-zero low-order X25519 points
    if shared_bytes.iter().all(|&b| b == 0) {
        return None;
    }
    Some((URL_SAFE_NO_PAD.encode(my_pub.as_bytes()), shared_bytes))
}

/// RFC 8439 ChaCha20-Poly1305 AEAD seal with AAD.
/// Wire format: `ab2.<base64url_nopad(nonce[12] || ciphertext || tag[16])>`.
pub fn aead_seal(key: &[u8; 32], aad: &[u8], plaintext: &[u8]) -> String {
    let mut nonce = [0u8; 12];
    rand::thread_rng().fill_bytes(&mut nonce);
    aead_seal_with_nonce(key, &nonce, aad, plaintext)
}

pub fn aead_seal_with_nonce(
    key: &[u8; 32],
    nonce_bytes: &[u8; 12],
    aad: &[u8],
    plaintext: &[u8],
) -> String {
    let cipher = ChaCha20Poly1305::new(key.into());
    let nonce = Nonce::from_slice(nonce_bytes);
    let ct = cipher
        .encrypt(
            nonce,
            Payload {
                msg: plaintext,
                aad,
            },
        )
        .expect("ChaCha20-Poly1305 encryption cannot fail for valid inputs");
    let mut wire = Vec::with_capacity(12 + ct.len());
    wire.extend_from_slice(nonce_bytes);
    wire.extend_from_slice(&ct);
    format!("ab2.{}", URL_SAFE_NO_PAD.encode(wire))
}

/// RFC 8439 ChaCha20-Poly1305 AEAD open with AAD.
pub fn aead_open(key: &[u8; 32], aad: &[u8], encoded: &str) -> Option<Vec<u8>> {
    let body = encoded.trim().strip_prefix("ab2.")?;
    let wire = URL_SAFE_NO_PAD.decode(body).ok()?;
    if wire.len() < 12 + 16 {
        return None;
    }
    let nonce = Nonce::from_slice(&wire[0..12]);
    let ct = &wire[12..];
    let cipher = ChaCha20Poly1305::new(key.into());
    cipher
        .decrypt(nonce, Payload { msg: ct, aad })
        .ok()
}

/// Seal a sequenced WebSocket frame: `ab2.<seq>.<base64url(nonce[12] || ct || tag[16])>`.
pub fn seal_ws_frame(
    key: &[u8; 32],
    direction: &str,
    kid: &str,
    seq: u64,
    plaintext: &[u8],
) -> String {
    let aad = format!("ab2:ws:{direction}:{kid}:{seq}");
    let sealed = aead_seal(key, aad.as_bytes(), plaintext);
    let b64 = sealed.strip_prefix("ab2.").unwrap_or("");
    format!("ab2.{seq}.{b64}")
}

/// Open a sequenced WebSocket frame and enforce strict monotonic sequence number.
pub fn open_ws_frame(
    key: &[u8; 32],
    direction: &str,
    kid: &str,
    last_seq: u64,
    raw: &str,
) -> Option<(u64, Vec<u8>)> {
    let rest = raw.trim().strip_prefix("ab2.")?;
    let (seq_str, b64) = rest.split_once('.')?;
    let seq = seq_str.parse::<u64>().ok()?;
    if seq <= last_seq {
        return None;
    }
    let aad = format!("ab2:ws:{direction}:{kid}:{seq}");
    let plain = aead_open(key, aad.as_bytes(), &format!("ab2.{b64}"))?;
    Some((seq, plain))
}

pub fn sign_ws_auth_v2(
    ws_auth_key: &[u8; 32],
    kid: &str,
    ts: i64,
    nonce: &str,
    client_epk: &str,
) -> String {
    let msg = format!("ws-auth-v2:{kid}:{ts}:{nonce}:{client_epk}");
    hex::encode(hmac_sha256(ws_auth_key, msg.as_bytes()))
}

pub fn verify_ws_auth_v2(
    ws_auth_key: &[u8; 32],
    kid: &str,
    ts: i64,
    nonce: &str,
    client_epk: &str,
    sig_hex: &str,
) -> bool {
    let expected = sign_ws_auth_v2(ws_auth_key, kid, ts, nonce, client_epk);
    ct_eq_bytes(
        expected.as_bytes(),
        sig_hex.trim().to_ascii_lowercase().as_bytes(),
    )
}

pub fn sign_ws_server_hs_v2(
    ws_auth_key: &[u8; 32],
    kid: &str,
    ts: i64,
    nonce: &str,
    client_epk: &str,
    server_epk: &str,
) -> String {
    let msg = format!("ws-hs-v2:{kid}:{ts}:{nonce}:{client_epk}:{server_epk}");
    hex::encode(hmac_sha256(ws_auth_key, msg.as_bytes()))
}

/// In-memory nonce replay guard with 2-minute timestamp freshness window.
pub struct ReplayGuard {
    seen: Mutex<HashMap<String, i64>>,
}

impl Default for ReplayGuard {
    fn default() -> Self {
        Self::new()
    }
}

impl ReplayGuard {
    pub fn new() -> Self {
        Self {
            seen: Mutex::new(HashMap::new()),
        }
    }

    pub fn check_and_record(&self, scope: &str, ts: i64, nonce: &str) -> bool {
        if nonce.trim().is_empty() || nonce.len() > 128 {
            return false;
        }
        let now = now_ms();
        if (now - ts).abs() > REPLAY_WINDOW_MS {
            return false;
        }
        let mut guard = self.seen.lock().unwrap();
        if guard.len() > 2048 {
            guard.retain(|_, seen_at| (now - *seen_at).abs() <= REPLAY_WINDOW_MS);
        }
        let key = format!("{scope}:{nonce}");
        if guard.contains_key(&key) {
            return false;
        }
        guard.insert(key, now);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deterministic_e2ee_v2_cross_language_vector() {
        let token_hash = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
        let relay = "test-relay-secret";
        let kid = derive_device_key_id(token_hash);
        let master = derive_device_master_key(token_hash, relay);

        // Deterministic X25519 keypairs
        let c_priv = StaticSecret::from([0x11u8; 32]);
        let c_pub = PublicKey::from(&c_priv);
        let s_priv = StaticSecret::from([0x22u8; 32]);
        let s_pub = PublicKey::from(&s_priv);
        let dh = c_priv.diffie_hellman(&s_pub).to_bytes();
        assert_eq!(dh, s_priv.diffie_hellman(&c_pub).to_bytes());

        let c_epk = URL_SAFE_NO_PAD.encode(c_pub.as_bytes());
        let s_epk = URL_SAFE_NO_PAD.encode(s_pub.as_bytes());
        let (k_c2s, k_s2c) = derive_ws_session_keys(&dh, &master, &kid, 1735147600000, "n1");
        let k_auth = derive_ws_auth_key(&master);
        let client_sig = sign_ws_auth_v2(&k_auth, &kid, 1735147600000, "n1", &c_epk);
        let server_sig = sign_ws_server_hs_v2(&k_auth, &kid, 1735147600000, "n1", &c_epk, &s_epk);

        let nonce = [1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
        let aad = format!("ab2:ws:c2s:{kid}:1");
        let sealed = aead_seal_with_nonce(&k_c2s, &nonce, aad.as_bytes(), b"hello-chacha20-pfs");
        let opened = aead_open(&k_c2s, aad.as_bytes(), &sealed).expect("open ok");
        assert_eq!(opened, b"hello-chacha20-pfs");
        // Wrong direction / wrong AAD MUST fail
        assert!(aead_open(&k_s2c, aad.as_bytes(), &sealed).is_none());
        assert!(aead_open(&k_c2s, b"wrong-aad", &sealed).is_none());

        // Sequenced WS frame monotonic check
        let f1 = seal_ws_frame(&k_c2s, "c2s", &kid, 1, b"msg1");
        let (seq1, p1) = open_ws_frame(&k_c2s, "c2s", &kid, 0, &f1).expect("seq 1 ok");
        assert_eq!(seq1, 1);
        assert_eq!(p1, b"msg1");
        // Replaying seq 1 MUST fail!
        assert!(open_ws_frame(&k_c2s, "c2s", &kid, seq1, &f1).is_none());
        // Reflecting c2s frame to s2c MUST fail!
        assert!(open_ws_frame(&k_s2c, "s2c", &kid, 0, &f1).is_none());

        println!("V2_KID={kid}");
        println!("V2_CEPK={c_epk}");
        println!("V2_SEPK={s_epk}");
        println!("V2_KC2S={}", hex::encode(k_c2s));
        println!("V2_KS2C={}", hex::encode(k_s2c));
        println!("V2_CSIG={client_sig}");
        println!("V2_SSIG={server_sig}");
        println!("V2_SEALED={sealed}");
    }
}
