use super::*;
use std::path::Path;

#[cfg(test)]
mod tests;

// Only the registered Windows package selected by desktop_server has a known
// wake handler. A CLI, alternate profile or user-supplied binary stays isolated.
#[cfg(windows)]
pub(super) fn wake_target(program: &std::ffi::OsStr, init: &Value) -> Option<PathBuf> {
    let server = Path::new(program);
    let home = PathBuf::from(env::var_os("USERPROFILE")?).join(".codex");
    if !server.is_absolute() || !server.ends_with(r"app\resources\codex.exe")
        || !side_chats::version(init)?.starts_with("0.180.")
        || Path::new(init["codexHome"].as_str()?) != home
        || codex_home_dir()? != home
    {
        return None;
    }
    let app = server.parent()?.parent()?.join("ChatGPT.exe");
    app.is_file().then_some(app)
}

#[cfg(windows)]
fn running(app: &Path) -> bool {
    use std::os::windows::ffi::OsStringExt;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
    };
    use windows_sys::Win32::System::RemoteDesktop::ProcessIdToSessionId;
    use windows_sys::Win32::System::Threading::{
        OpenProcess, QueryFullProcessImageNameW, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    // SAFETY: each valid handle has a single owner. The snapshot entry is
    // sized for the wide API and both path lengths are counts of UTF-16 units.
    unsafe {
        let mut session = 0;
        if ProcessIdToSessionId(std::process::id(), &mut session) == 0 { return false; }
        let raw = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if raw == INVALID_HANDLE_VALUE { return false; }
        let snapshot = OwnedHandle::from_raw_handle(raw);
        let mut row = PROCESSENTRY32W { dwSize: size_of::<PROCESSENTRY32W>() as u32, ..Default::default() };
        let mut more = Process32FirstW(snapshot.as_raw_handle(), &mut row);
        while more != 0 {
            let pid = row.th32ProcessID;
            let len = row.szExeFile.iter().position(|&c| c == 0).unwrap_or(row.szExeFile.len());
            let name = std::ffi::OsString::from_wide(&row.szExeFile[..len]);
            more = Process32NextW(snapshot.as_raw_handle(), &mut row);
            let mut other = 0;
            if !name.eq_ignore_ascii_case(std::ffi::OsStr::new("ChatGPT.exe"))
                || ProcessIdToSessionId(pid, &mut other) == 0 || other != session { continue; }
            let raw = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if raw.is_null() { continue; }
            let process = OwnedHandle::from_raw_handle(raw);
            let mut path = vec![0u16; 32768];
            let mut size = path.len() as u32;
            if QueryFullProcessImageNameW(process.as_raw_handle(), 0, path.as_mut_ptr(), &mut size) != 0
                && std::ffi::OsString::from_wide(&path[..size as usize]).eq_ignore_ascii_case(app.as_os_str())
            {
                return true;
            }
        }
    }
    false
}

#[cfg(not(windows))]
fn running(_: &Path) -> bool { false }

fn wake_link(id: &str) -> Option<String> {
    let uuid = uuid::Uuid::try_parse(id).ok()?;
    (uuid.to_string() == id).then(|| format!("codex://threads/wake/{uuid}"))
}

fn eligible(id: &str, row: &Value, loaded: bool) -> bool {
    row["id"] == id && row["archived"] != true && row["ephemeral"] != true
        && row["parentThreadId"].is_null()
        && matches!(row["historyMode"].as_str(), Some("paginated" | "legacy"))
        && matches!(row["source"].as_str(), Some("vscode" | "appServer"))
        && row["status"]["type"] == if loaded { "idle" } else { "notLoaded" }
}

fn needs_title(row: &Value) -> bool {
    row["name"].is_null() && row["preview"] == "" && row["attachedToThreadId"].is_null()
        && row["forkedFromId"].is_null() && row["originator"] == "agent-bridge"
}

impl CodexRpcClient {
    async fn read_state(&self, id: &str) -> Result<Value, String> {
        let mut response = self.call("thread/read", json!({"threadId":id,"includeTurns":false})).await?;
        if response["thread"]["id"] != id {
            return Err("无法核对 Codex 对话，请刷新".into());
        }
        Ok(response["thread"].take())
    }

    pub(super) async fn desktop_route(&self, id: &str, mode: &str, loaded: bool) -> Result<Option<String>, String> {
        let Some(app) = &self.desktop else { return Ok(None) };
        if !matches!(mode, "desktop" | "both") { return Ok(None); }
        let link = wake_link(id).ok_or("Codex 对话 ID 无效")?;
        let row = self.read_state(id).await?;
        if !eligible(id, &row, loaded) || !running(app) { return Ok(None); }
        Ok(Some(link))
    }

    // Wake only after the matching queue receipt. No prompt or path goes on
    // the command line. Failure here never authorizes another submission.
    pub(super) async fn wake(&self, link: String) -> bool {
        let Some(app) = &self.desktop else { return false };
        let mut command = Command::new(app);
        #[cfg(windows)]
        command.creation_flags(0x08000000);
        command.args(["--single-argument", &link])
            .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        matches!(tokio::time::timeout(Duration::from_secs(2), command.status()).await,
            Ok(Ok(status)) if status.success())
    }
}

impl CodexAdapterState {
    // Serialize release, settings and sends for this conversation only.
    pub(super) async fn lock_writer(&self, id: &str) -> tokio::sync::OwnedMutexGuard<()> {
        let lock = {
            let mut writers = self.writers.lock().await;
            writers.retain(|_, lock| lock.strong_count() > 0);
            let entry = writers.entry(id.to_owned()).or_default();
            entry.upgrade().unwrap_or_else(|| {
                let lock = Arc::new(Mutex::new(()));
                *entry = Arc::downgrade(&lock);
                lock
            })
        };
        lock.lock_owned().await
    }

    pub(super) async fn prepare_desktop(
        &self, client: &CodexRpcClient, id: &str, choice: Option<&options::Selection>,
    ) -> Result<(), String> {
        let row = client.read_state(id).await?;
        if !eligible(id, &row, true) {
            return Err("Codex 对话已变化，请刷新后发送".into());
        }
        // thread/start has no durable history before the first turn. Giving
        // just this empty thread a neutral title persists it without a prompt.
        if needs_title(&row) {
            let title = format!("手机对话 · {}", &id[id.len()-4..]);
            client.call("thread/name/set", json!({"threadId":id,"name":title})).await?;
        }
        if let Some(choice) = choice {
            if !self.write_settings(client, id, choice).await? {
                return Err("Codex 未确认手机设置，未发送".into());
            }
        }
        self.unload(client, id).await
    }

    async fn unload(&self, client: &CodexRpcClient, id: &str) -> Result<(), String> {
        let ack = client.call("thread/unsubscribe", json!({"threadId":id})).await?;
        if !matches!(ack["status"].as_str(), Some("unsubscribed" | "notLoaded" | "notSubscribed")) {
            return Err("Codex 未确认释放对话".into());
        }
        // An unsubscribe receipt precedes the actual release of the writer.
        tokio::time::timeout(Duration::from_secs(6), async {
            let mut wait = Duration::from_millis(40);
            loop {
                tokio::time::sleep(wait).await;
                let row = client.read_state(id).await?;
                if row["status"]["type"] == "notLoaded" && row["archived"] != true {
                    self.loaded_threads.lock().await.remove(id);
                    return Ok(());
                }
                if row["status"]["type"] != "idle" {
                    return Err("Codex 对话状态已变化，请刷新后确认".into());
                }
                wait = (wait * 2).min(Duration::from_millis(400));
            }
        }).await.unwrap_or_else(|_| Err("Codex 仍在释放对话，请稍后再试".into()))
    }

    pub(super) async fn release_idle(&self, id: &str) {
        let _writer = self.lock_writer(id).await;
        let Some(client) = self.rpc.read().await.clone() else { return };
        self.release_if_idle(&client, id).await;
    }

    pub(super) async fn release_if_idle(&self, client: &CodexRpcClient, id: &str) {
        if !self.loaded_threads.lock().await.contains(id) || self.running_threads.read().await.contains(id) {
            return;
        }
        if let Ok(row) = client.read_state(id).await {
            if row["status"]["type"] == "idle" && self.unload(client, id).await.is_err() {
                tracing::warn!("Codex 未确认释放空闲对话");
            }
        }
    }
}
