#[cfg(not(any(target_os = "android", target_os = "ios")))]
use std::path::PathBuf;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
use bridge_hub::{start_hub, HubConfig};

#[tauri::command]
fn app_mode() -> &'static str {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        "mobile"
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        "desktop"
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .setup(|_app| {
            // On desktop, automatically boot the embedded Rust Hub in-process
            // so users only launch ONE single executable.
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            {
                let auth_store_path = std::env::var_os("USERPROFILE")
                    .or_else(|| std::env::var_os("HOME"))
                    .map(|h| PathBuf::from(h).join(".agent-bridge").join("devices.json"));

                tauri::async_runtime::spawn(async move {
                    let _ = start_hub(HubConfig {
                        host: "0.0.0.0".into(),
                        port: 19527,
                        public_url: None,
                        auth_store_path,
                        host_name: None,
                    })
                    .await;
                });
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![app_mode])
        .run(tauri::generate_context!())
        .expect("error while running AgentBridge Tauri app");
}
