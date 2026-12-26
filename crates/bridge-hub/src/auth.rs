use std::fs;
use std::path::PathBuf;
use std::sync::RwLock;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairedDevice {
    pub id: String,
    pub name: String,
    pub token_hash: String,
    pub created_at: i64,
    pub last_seen_at: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PairedDeviceView {
    pub id: String,
    pub name: String,
    pub created_at: i64,
    pub last_seen_at: i64,
}

#[derive(Debug, Serialize, Deserialize)]
struct PersistedAuth {
    version: u8,
    #[serde(default)]
    relay_secret: Option<String>,
    devices: Vec<PairedDevice>,
}

struct Inner {
    pair_token: String,
    relay_secret: String,
    devices: Vec<PairedDevice>,
}

pub struct PairingAuthStore {
    persist_path: Option<PathBuf>,
    inner: RwLock<Inner>,
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn random_base64url(len: usize) -> String {
    let mut bytes = vec![0u8; len];
    rand::thread_rng().fill_bytes(&mut bytes);
    URL_SAFE_NO_PAD.encode(bytes)
}

fn sha256_hex(input: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(input.as_bytes());
    hex::encode(hasher.finalize())
}

fn ct_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.len() != bb.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

impl PairingAuthStore {
    pub fn new(persist_path: Option<PathBuf>) -> Self {
        let mut devices = Vec::new();
        let mut relay_secret: Option<String> = None;
        if let Some(ref p) = persist_path {
            if let Ok(raw) = fs::read_to_string(p) {
                if let Ok(parsed) = serde_json::from_str::<PersistedAuth>(&raw) {
                    if parsed.version == 1 {
                        devices = parsed.devices;
                        relay_secret = parsed.relay_secret.filter(|s| !s.trim().is_empty());
                    }
                }
            }
        }
        let generated_relay = relay_secret.is_none();
        let relay_secret = relay_secret.unwrap_or_else(|| random_base64url(32));
        let store = Self {
            persist_path,
            inner: RwLock::new(Inner {
                pair_token: random_base64url(24),
                relay_secret,
                devices,
            }),
        };
        if generated_relay {
            let guard = store.inner.read().unwrap();
            store.save_locked(&guard.devices, &guard.relay_secret);
        }
        store
    }

    pub fn relay_secret(&self) -> String {
        self.inner.read().unwrap().relay_secret.clone()
    }

    pub fn pair_token(&self) -> String {
        self.inner.read().unwrap().pair_token.clone()
    }

    pub fn rotate_pair_token(&self) -> String {
        let mut guard = self.inner.write().unwrap();
        guard.pair_token = random_base64url(24);
        guard.pair_token.clone()
    }

    pub fn list_devices(&self) -> Vec<PairedDeviceView> {
        self.inner
            .read()
            .unwrap()
            .devices
            .iter()
            .map(|d| PairedDeviceView {
                id: d.id.clone(),
                name: d.name.clone(),
                created_at: d.created_at,
                last_seen_at: d.last_seen_at,
            })
            .collect()
    }

    pub fn pair_with_token(&self, candidate: &str, device_name: &str) -> Option<(String, String)> {
        let mut guard = self.inner.write().unwrap();
        if candidate.is_empty()
            || !ct_eq(&sha256_hex(candidate), &sha256_hex(&guard.pair_token))
        {
            return None;
        }
        let token = random_base64url(32);
        let device_id = hex::encode(&rand::random::<[u8; 8]>());
        let now = now_ms();
        let clean_name = device_name.trim().chars().take(64).collect::<String>();
        guard.devices.push(PairedDevice {
            id: device_id.clone(),
            name: if clean_name.is_empty() {
                "Android Device".to_string()
            } else {
                clean_name
            },
            token_hash: sha256_hex(&token),
            created_at: now,
            last_seen_at: now,
        });
        // Rotate QR pair token after pairing succeeds.
        guard.pair_token = random_base64url(24);
        self.save_locked(&guard.devices, &guard.relay_secret);
        Some((device_id, token))
    }

    pub fn verify_access_token(&self, token: Option<&str>) -> Option<String> {
        let token = token?;
        if token.is_empty() {
            return None;
        }
        let hash = sha256_hex(token);
        let mut guard = self.inner.write().unwrap();
        for device in &mut guard.devices {
            if ct_eq(&device.token_hash, &hash) {
                device.last_seen_at = now_ms();
                return Some(device.id.clone());
            }
        }
        None
    }

    /// Look up a paired device by its non-secret E2EE key identifier and return
    /// `(device_id, master_key_32b)` without ever sending any raw token on the wire.
    pub fn resolve_e2ee_device(&self, key_id: &str) -> Option<(String, [u8; 32])> {
        if key_id.is_empty() {
            return None;
        }
        let mut guard = self.inner.write().unwrap();
        let relay = guard.relay_secret.clone();
        for device in &mut guard.devices {
            let expected_kid = crate::e2ee::derive_device_key_id(&device.token_hash);
            if ct_eq(&expected_kid, key_id) {
                device.last_seen_at = now_ms();
                let master = crate::e2ee::derive_device_master_key(&device.token_hash, &relay);
                return Some((device.id.clone(), master));
            }
        }
        None
    }

    pub fn revoke_device(&self, device_id: &str) -> bool {
        let mut guard = self.inner.write().unwrap();
        let before = guard.devices.len();
        guard.devices.retain(|d| d.id != device_id);
        if guard.devices.len() != before {
            self.save_locked(&guard.devices, &guard.relay_secret);
            return true;
        }
        false
    }

    fn save_locked(&self, devices: &[PairedDevice], relay_secret: &str) {
        if let Some(ref path) = self.persist_path {
            if let Some(parent) = path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let payload = PersistedAuth {
                version: 1,
                relay_secret: Some(relay_secret.to_string()),
                devices: devices.to_vec(),
            };
            if let Ok(json) = serde_json::to_string_pretty(&payload) {
                let _ = fs::write(path, json);
            }
        }
    }
}
