use std::collections::{HashMap, HashSet};
use std::env;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use bridge_protocol::{
    AdapterToHubFrame, AgentCapabilities, AgentDescriptor, BridgeMessage, BridgeSessionSummary,
    BridgeWorkspace, HubToAdapterFrame, MessageBlock, MessagesPage,
};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{mpsc, oneshot, Mutex, RwLock};

use crate::adapter_bus::HubBus;

mod desktop;
pub(crate) mod dot;
mod options;
mod projects;
mod queue;
mod side_chats;

const AGENT_ID: &str = "codex";
const PREVIEW_MAX_CHARS: usize = 600;

#[derive(Debug, Clone)]
struct CodexLocalProject {
    id: String,
    name: String,
    root_paths: Vec<String>,
    created_at: String,
    updated_at: String,
}

#[derive(Debug, Default)]
struct CodexGlobalState {
    projects: Vec<CodexLocalProject>,
    native_projects: HashMap<String, String>,
    thread_to_project: HashMap<String, String>,
    pinned_threads: HashSet<String>,
}

#[cfg(windows)]
fn registered_desktop_server() -> Option<PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    use std::ptr::null_mut;
    use windows_sys::Win32::Foundation::{ERROR_INSUFFICIENT_BUFFER, ERROR_SUCCESS};
    use windows_sys::Win32::Storage::Packaging::Appx::{
        GetPackagePathByFullName, GetPackagesByPackageFamily,
    };

    // The current user's Store registration is authoritative. A slow PowerShell
    // startup must not silently switch the app-server to an older npm CLI.
    let family = windows_sys::core::w!("OpenAI.Codex_2p2nqsd0c76g0");
    let (mut count, mut len) = (0, 0);
    // SAFETY: the family is NUL-terminated. The size query takes null outputs.
    let query = unsafe {
        GetPackagesByPackageFamily(family, &mut count, null_mut(), &mut len, null_mut())
    };
    if query != ERROR_INSUFFICIENT_BUFFER || count == 0 {
        return None;
    }
    let mut names = vec![null_mut(); count as usize];
    let mut buffer = vec![0u16; len as usize];
    // SAFETY: both buffers match the returned capacities and stay alive throughout
    // the loop. If registration changes and the buffers no longer fit, bail out.
    let result = unsafe {
        GetPackagesByPackageFamily(family, &mut count, names.as_mut_ptr(), &mut len, buffer.as_mut_ptr())
    };
    if result != ERROR_SUCCESS {
        return None;
    }
    for name in names.into_iter().take(count as usize).filter(|n| !n.is_null()) {
        let mut size = 0;
        // SAFETY: name points into buffer. Read the UTF-16 path only after success.
        let mut path = unsafe {
            if GetPackagePathByFullName(name, &mut size, null_mut()) != ERROR_INSUFFICIENT_BUFFER {
                continue;
            }
            let mut path = vec![0u16; size as usize];
            if GetPackagePathByFullName(name, &mut size, path.as_mut_ptr()) != ERROR_SUCCESS {
                continue;
            }
            path
        };
        path.truncate(path.iter().position(|c| *c == 0)?);
        let exe = PathBuf::from(std::ffi::OsString::from_wide(&path)).join(r"app\resources\codex.exe");
        if exe.is_absolute() && exe.is_file() {
            return Some(exe);
        }
    }
    None
}

#[cfg(all(windows, test))]
#[test]
#[ignore = "requires Codex Desktop installed for the current user"]
fn resolves_registered_desktop_without_powershell() {
    let start = std::time::Instant::now();
    let exe = registered_desktop_server().expect("desktop registration");
    assert!(exe.ends_with(r"app\resources\codex.exe"));
    eprintln!("native desktop lookup: {:?}", start.elapsed());
}

#[cfg(windows)]
async fn desktop_server() -> Option<PathBuf> {
    if let Ok(Some(exe)) = tokio::task::spawn_blocking(registered_desktop_server).await {
        return Some(exe);
    }
    // A Hub started at login does not inherit Codex Desktop's PATH. Resolve the
    // registered package for the current user, never an arbitrary project binary.
    let powershell = PathBuf::from(env::var_os("SystemRoot")?)
        .join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
    let mut probe = Command::new(powershell);
    probe
        .args(["-NoProfile", "-NonInteractive", "-Command",
            "[Console]::OutputEncoding=[Text.Encoding]::UTF8; (Get-AppxPackage -Name OpenAI.Codex | Where-Object PackageFamilyName -eq 'OpenAI.Codex_2p2nqsd0c76g0' | Select-Object -First 1).InstallLocation"])
        .creation_flags(0x08000000)
        .kill_on_drop(true)
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    let output = tokio::time::timeout(Duration::from_secs(5), probe.output())
        .await.ok()?.ok()?;
    let path = std::str::from_utf8(&output.stdout).ok()?.trim().trim_start_matches('\u{feff}');
    let exe = PathBuf::from(path).join(r"app\resources\codex.exe");
    (output.status.success() && exe.is_absolute() && exe.is_file()).then_some(exe)
}

struct CodexRpcClient {
    desktop: Option<PathBuf>,
    persistent_side_chats: bool,
    local_side_fork: bool,
    stdin: Mutex<ChildStdin>,
    pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Result<Value, String>>>>>,
    next_id: AtomicU64,
    _child: Mutex<Child>,
}

impl CodexRpcClient {
    async fn spawn(
        notif_tx: mpsc::UnboundedSender<(String, Value)>,
    ) -> Result<Arc<Self>, String> {
        if let Some(custom) = env::var_os("CODEX_BIN") {
            return Self::start(Command::new(custom), notif_tx).await;
        }
        #[cfg(windows)]
        {
            // The npm CLI can lag behind Desktop's catalog. Use one app-server for
            // listing, validating and sending, regardless of the thread filter.
            if let Some(exe) = desktop_server().await {
                match Self::start(Command::new(exe), notif_tx.clone()).await {
                    Ok(client) => return Ok(client),
                    Err(err) => tracing::warn!("Codex Desktop app-server unavailable: {err}"),
                }
            }
            let mut cli = Command::new("cmd");
            cli.args(["/D", "/C", "codex.cmd"]);
            Self::start(cli, notif_tx).await
        }
        #[cfg(not(windows))]
        Self::start(Command::new("codex"), notif_tx).await
    }

    async fn start(
        mut cmd: Command,
        notif_tx: mpsc::UnboundedSender<(String, Value)>,
    ) -> Result<Arc<Self>, String> {
        cmd.args(["app-server", "--stdio"]);

        // A Hub launched from inside Codex Desktop inherits its originator override.
        // Keep the app-server handshake's own identity for mobile-created threads.
        cmd.env_remove("CODEX_INTERNAL_ORIGINATOR_OVERRIDE");
        #[cfg(windows)]
        cmd.creation_flags(0x08000000);
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("Failed to spawn codex app-server: {e}"))?;

        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "Failed to capture codex stdin".to_string())?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| "Failed to capture codex stdout".to_string())?;

        let pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Result<Value, String>>>>> =
            Arc::new(Mutex::new(HashMap::new()));

        let reader_pending = Arc::clone(&pending);
        tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
                    continue;
                };
                if let Some(method) = val.get("method").and_then(|v| v.as_str()) {
                    let params = val.get("params").cloned().unwrap_or(Value::Null);
                    let _ = notif_tx.send((method.to_string(), params));
                } else if let Some(id) = val.get("id").and_then(|v| v.as_u64()) {
                    if let Some(tx) = reader_pending.lock().await.remove(&id) {
                        if let Some(err) = val.get("error") {
                            let msg = err
                                .get("message")
                                .and_then(|v| v.as_str())
                                .unwrap_or("Codex RPC error")
                                .to_string();
                            let _ = tx.send(Err(msg));
                        } else {
                            let _ = tx.send(Ok(val.get("result").cloned().unwrap_or(Value::Null)));
                        }
                    }
                }
            }
            // Fail all pending RPCs on EOF
            let mut guard = reader_pending.lock().await;
            for (_, tx) in guard.drain() {
                let _ = tx.send(Err("codex app-server exited".into()));
            }
        });

        let mut client = Self {
            desktop: None,
            persistent_side_chats: false,
            local_side_fork: false,
            stdin: Mutex::new(stdin),
            pending,
            next_id: AtomicU64::new(1),
            _child: Mutex::new(child),
        };

        // Perform JSON-RPC handshake
        let init = client
            .call(
                "initialize",
                json!({
                    "capabilities": {"experimentalApi":true},
                    "clientInfo": {
                        "name": "agent-bridge",
                        "version": "0.1.0"
                    }
                }),
            )
            .await?;
        client.persistent_side_chats = side_chats::supported(&init);
        client.local_side_fork = side_chats::local_fork_supported(&init);
        #[cfg(windows)]
        if env::var_os("CODEX_BIN").is_none() {
            client.desktop = desktop::wake_target(cmd.as_std().get_program(), &init);
        }
        client.notify("initialized", json!({})).await?;

        Ok(Arc::new(client))
    }

    async fn call(&self, method: &str, params: Value) -> Result<Value, String> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().await.insert(id, tx);

        let line = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        }))
        .map_err(|e| e.to_string())?;

        {
            let mut stdin = self.stdin.lock().await;
            stdin
                .write_all(line.as_bytes())
                .await
                .map_err(|e| format!("Codex stdin write error: {e}"))?;
            stdin
                .write_all(b"\n")
                .await
                .map_err(|e| format!("Codex stdin write error: {e}"))?;
            stdin
                .flush()
                .await
                .map_err(|e| format!("Codex stdin flush error: {e}"))?;
        }

        match tokio::time::timeout(Duration::from_secs(18), rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err("Codex RPC channel closed".into()),
            Err(_) => {
                self.pending.lock().await.remove(&id);
                Err(format!("Codex RPC timeout: {method}"))
            }
        }
    }

    async fn notify(&self, method: &str, params: Value) -> Result<(), String> {
        let line = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        }))
        .map_err(|e| e.to_string())?;
        let mut stdin = self.stdin.lock().await;
        stdin
            .write_all(line.as_bytes())
            .await
            .map_err(|e| e.to_string())?;
        stdin.write_all(b"\n").await.map_err(|e| e.to_string())?;
        stdin.flush().await.map_err(|e| e.to_string())?;
        Ok(())
    }
}

struct CodexAdapterState {
    bus: Arc<HubBus>,
    rpc: RwLock<Option<Arc<CodexRpcClient>>>,
    loaded_threads: Mutex<HashSet<String>>,
    writers: Mutex<HashMap<String, std::sync::Weak<Mutex<()>>>>,
    running_threads: RwLock<HashSet<String>>,
    selections: RwLock<HashMap<String, options::Selection>>,
    applied_models: RwLock<HashMap<String, options::ModelChoice>>,
    applied_permissions: RwLock<HashMap<String, String>>,
    workspace_overrides: RwLock<HashMap<String, String>>,
    followed_sessions: RwLock<HashSet<String>>,
    native_project_cache: RwLock<Vec<CodexLocalProject>>,
    last_workspaces: RwLock<HashMap<String, BridgeWorkspace>>,
    last_sessions: RwLock<HashMap<String, BridgeSessionSummary>>,
    side_chats: RwLock<HashMap<String, (String, BridgeSessionSummary)>>,
    side_creation: RwLock<()>,
    /// Per-thread synthetic seq counter for live committed messages
    live_seq: Mutex<HashMap<String, i64>>,
    notif_tx: mpsc::UnboundedSender<(String, Value)>,
}

fn codex_home_dir() -> Option<PathBuf> {
    if let Ok(v) = env::var("CODEX_HOME") {
        if !v.trim().is_empty() {
            return Some(PathBuf::from(v));
        }
    }
    let home = env::var_os("USERPROFILE").or_else(|| env::var_os("HOME"))?;
    Some(PathBuf::from(home).join(".codex"))
}

fn normalize_path_key(p: &str) -> String {
    let path = p.trim().replace('/', "\\");
    path.strip_prefix(r"\\?\").unwrap_or(&path)
        .trim_end_matches('\\')
        .to_lowercase()
}

fn epoch_ms_to_iso(ms: i64) -> String {
    if ms <= 0 {
        return "1970-01-01T00:00:00Z".into();
    }
    // Simple RFC3339-like string representation using epoch ms (kept stable & sortable)
    ms.to_string()
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn normalize_ts_ms(ts: i64) -> i64 {
    if ts <= 0 {
        return now_ms();
    }
    if ts < 10_000_000_000 {
        ts * 1000
    } else {
        ts
    }
}

fn load_codex_global_state() -> CodexGlobalState {
    let mut out = CodexGlobalState::default();
    let Some(home) = codex_home_dir() else {
        return out;
    };
    let path = home.join(".codex-global-state.json");
    let Ok(raw) = std::fs::read_to_string(&path) else {
        return out;
    };
    let Ok(json) = serde_json::from_str::<Value>(&raw) else {
        return out;
    };

    let order: Vec<String> = json
        .get("project-order")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();

    let mut by_id: HashMap<String, CodexLocalProject> = HashMap::new();
    if let Some(lp) = json.get("local-projects").and_then(|v| v.as_object()) {
        for (key, val) in lp {
            let id = val
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or(key)
                .to_string();
            let name = val
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or(&id)
                .to_string();
            let root_paths: Vec<String> = val
                .get("rootPaths")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            let created_at = epoch_ms_to_iso(
                val.get("createdAt").and_then(|v| v.as_i64()).unwrap_or(0),
            );
            let updated_at = epoch_ms_to_iso(
                val.get("updatedAt").and_then(|v| v.as_i64()).unwrap_or(0),
            );
            by_id.insert(
                id.clone(),
                CodexLocalProject {
                    id,
                    name,
                    root_paths,
                    created_at,
                    updated_at,
                },
            );
        }
    }

    let mut used = HashSet::new();
    for pid in order {
        if let Some(proj) = by_id.get(&pid) {
            out.projects.push(proj.clone());
            used.insert(pid);
        }
    }
    for (pid, proj) in by_id {
        if !used.contains(&pid) {
            out.projects.push(proj);
        }
    }

    if let Some(tpa) = json
        .get("thread-project-assignments")
        .and_then(|v| v.as_object())
    {
        for (tid, val) in tpa {
            if let Some(pid) = val.get("projectId").and_then(|v| v.as_str()) {
                out.thread_to_project.insert(tid.clone(), pid.to_string());
            }
        }
    }

    if let Some(pinned) = json.get("pinned-thread-ids").and_then(|v| v.as_array()) {
        for item in pinned {
            if let Some(tid) = item.as_str() {
                out.pinned_threads.insert(tid.to_string());
            }
        }
    }

    out
}

fn save_codex_local_project(
    path: &str,
    custom_title: Option<&str>,
) -> Result<BridgeWorkspace, String> {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return Err("项目路径不能为空".into());
    }
    let dir = PathBuf::from(trimmed);
    if !dir.exists() {
        std::fs::create_dir_all(&dir).map_err(|e| format!("无法创建目录 {trimmed}: {e}"))?;
    } else if !dir.is_dir() {
        return Err(format!("路径不是文件夹: {trimmed}"));
    }

    let canonical = dir.to_string_lossy().to_string();
    let default_name = dir
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(&canonical)
        .to_string();
    let name = custom_title
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&default_name)
        .to_string();

    let home = codex_home_dir().ok_or_else(|| "找不到 ~/.codex 目录".to_string())?;
    let state_path = home.join(".codex-global-state.json");
    let mut root = if state_path.exists() {
        let raw = std::fs::read_to_string(&state_path)
            .map_err(|e| format!("读取 Codex 配置失败: {e}"))?;
        serde_json::from_str::<Value>(&raw).unwrap_or_else(|_| json!({}))
    } else {
        json!({})
    };

    let norm_new = normalize_path_key(&canonical);
    let now = now_ms();

    // Reuse existing project if rootPaths already includes this folder
    if let Some(lp) = root.get("local-projects").and_then(|v| v.as_object()) {
        for (pid, pval) in lp {
            let matches_path = pval
                .get("rootPaths")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str())
                        .any(|rp| normalize_path_key(rp) == norm_new)
                })
                .unwrap_or(false);
            if matches_path {
                let title = pval
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or(&name)
                    .to_string();
                let id = pval
                    .get("id")
                    .and_then(|v| v.as_str())
                    .unwrap_or(pid)
                    .to_string();
                return Ok(BridgeWorkspace {
                    id,
                    agent_id: AGENT_ID.to_string(),
                    title,
                    path: canonical,
                    session_ids: Vec::new(),
                    created_at: epoch_ms_to_iso(now),
                    updated_at: epoch_ms_to_iso(now),
                });
            }
        }
    }

    let new_id = uuid::Uuid::new_v4().to_string();
    if !root.is_object() {
        root = json!({});
    }
    let obj = root.as_object_mut().unwrap();
    let lp_val = obj
        .entry("local-projects".to_string())
        .or_insert_with(|| json!({}));
    if let Some(lp_map) = lp_val.as_object_mut() {
        lp_map.insert(
            new_id.clone(),
            json!({
                "id": new_id,
                "name": name,
                "rootPaths": [canonical],
                "createdAt": now,
                "updatedAt": now,
            }),
        );
    }
    let order_val = obj
        .entry("project-order".to_string())
        .or_insert_with(|| json!([]));
    if let Some(order_arr) = order_val.as_array_mut() {
        order_arr.insert(0, json!(new_id));
    }

    let tmp_path = home.join(".codex-global-state.json.agentbridge.tmp");
    let serialized = serde_json::to_string(&root).map_err(|e| e.to_string())?;
    std::fs::write(&tmp_path, serialized)
        .map_err(|e| format!("写入 Codex 项目配置失败: {e}"))?;
    std::fs::rename(&tmp_path, &state_path)
        .or_else(|_| std::fs::copy(&tmp_path, &state_path).map(|_| ()))
        .map_err(|e| format!("更新 Codex 项目配置失败: {e}"))?;
    let _ = std::fs::remove_file(&tmp_path);

    Ok(BridgeWorkspace {
        id: new_id,
        agent_id: AGENT_ID.to_string(),
        title: name,
        path: canonical,
        session_ids: Vec::new(),
        created_at: epoch_ms_to_iso(now),
        updated_at: epoch_ms_to_iso(now),
    })
}

fn match_workspace_id(
    thread_id: &str,
    project_id: Option<&str>,
    cwd: Option<&str>,
    state: &CodexGlobalState,
    overrides: &HashMap<String, String>,
) -> Option<String> {
    if let Some(id) = project_id.and_then(|id| state.native_projects.get(id)) {
        return Some(id.clone());
    }
    if let Some(ov) = overrides.get(thread_id) {
        return Some(ov.clone());
    }
    if let Some(pid) = state.thread_to_project.get(thread_id) {
        if state.projects.iter().any(|p| &p.id == pid) {
            return Some(pid.clone());
        }
    }
    let cwd_norm = cwd.map(normalize_path_key)?;
    if cwd_norm.is_empty() {
        return None;
    }
    let mut best = None;
    let mut longest = 0;
    for proj in &state.projects {
        for rp in &proj.root_paths {
            let root = normalize_path_key(rp);
            if root.len() > longest && (cwd_norm == root || cwd_norm.starts_with(&format!("{root}\\"))) {
                best = Some(proj.id.clone());
                longest = root.len();
            }
        }
    }
    best
}

fn truncate_preview(text: &str, max_chars: usize) -> (String, bool, usize) {
    let total = text.chars().count();
    if total <= max_chars {
        (text.to_string(), false, total)
    } else {
        let preview: String = text.chars().take(max_chars).collect();
        (format!("{preview}..."), true, total)
    }
}

fn thread_visible(mode: &str, item: &Value) -> bool {
    // A thread created by the phone remains available when switching sources.
    let cli = matches!(item["source"].as_str(), Some("cli" | "exec"));
    match mode {
        "desktop" => !cli,
        "cli" => cli || item["originator"] == "agent-bridge",
        "both" => true,
        _ => false,
    }
}

#[test]
fn codex_source_selection_keeps_shared_mobile_threads() {
    let terminal = json!({"source":"cli"});
    let batch = json!({"source":"exec"});
    let desktop = json!({"source":"vscode", "originator":"Codex Desktop"});
    let phone = json!({"source":"vscode", "originator":"agent-bridge"});
    for item in [&terminal, &batch, &desktop, &phone] {
        assert!(thread_visible("both", item));
        assert!(!thread_visible("off", item));
    }
    assert!(thread_visible("cli", &terminal));
    assert!(thread_visible("cli", &batch));
    assert!(!thread_visible("cli", &desktop));
    assert!(!thread_visible("desktop", &terminal));
    assert!(thread_visible("cli", &phone) && thread_visible("desktop", &phone));
}

fn thread_value_to_summary(
    t: &Value,
    gstate: &CodexGlobalState,
    overrides: &HashMap<String, String>,
    running_set: &HashSet<String>,
) -> Option<BridgeSessionSummary> {
    let id = t.get("id")?.as_str()?.to_string();
    let cwd = t.get("cwd").and_then(|v| v.as_str()).map(String::from);
    let name = t
        .get("name")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let preview = t
        .get("preview")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let raw_title = name.or(preview).unwrap_or("新对话");
    let first_line = raw_title.lines().next().unwrap_or(raw_title).trim();
    let title = name.map(str::to_owned).unwrap_or_else(|| truncate_preview(first_line, 160).0);

    let ts_raw = t
        .get("recencyAt")
        .and_then(|v| v.as_i64())
        .or_else(|| t.get("updatedAt").and_then(|v| v.as_i64()))
        .or_else(|| t.get("createdAt").and_then(|v| v.as_i64()))
        .unwrap_or(0);
    let updated_at = normalize_ts_ms(ts_raw);

    let status_type = t
        .get("status")
        .and_then(|v| v.get("type"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let running = running_set.contains(&id)
        || matches!(status_type, "running" | "inProgress" | "active");

    let workspace_id = match_workspace_id(&id, t["projectId"].as_str(), cwd.as_deref(), gstate, overrides);
    let pinned = gstate.pinned_threads.contains(&id);
    let model = t.get("model").and_then(|v| v.as_str()).map(String::from);

    Some(BridgeSessionSummary {
        id,
        agent_id: AGENT_ID.to_string(),
        workspace_id,
        title,
        cwd,
        updated_at,
        running,
        blank: name.is_none() && preview.is_none(),
        archived: false,
        pinned,
        model,
    })
}

fn codex_item_to_message(
    item: &Value,
    seq: i64,
    time_ms: i64,
    full_detail: bool,
) -> Option<BridgeMessage> {
    let kind = item.get("type")?.as_str()?;
    let limit = if full_detail { usize::MAX } else { PREVIEW_MAX_CHARS };

    match kind {
        "userMessage" => {
            let mut texts = Vec::new();
            if let Some(arr) = item.get("content").and_then(|v| v.as_array()) {
                for part in arr {
                    if part["type"] == "localImage" {
                        if let Some(link) = part["path"].as_str().and_then(|p| crate::files::markdown(std::path::Path::new(p))) {
                            if !texts.iter().any(|t: &String| t.contains(&link)) { texts.push(link); }
                        }
                    }
                    if let Some(t) = part.get("text").and_then(|v| v.as_str()) {
                        if !t.trim().is_empty() {
                            texts.push(t.trim().to_string());
                        }
                    }
                }
            }
            if texts.is_empty() {
                return None;
            }
            Some(BridgeMessage {
                seq,
                time: time_ms,
                role: "user".into(),
                blocks: vec![MessageBlock::Text {
                    text: texts.join("\n"),
                }],
                interrupted: None,
                streaming: None,
            })
        }
        "agentMessage" => {
            let text = item.get("text").and_then(|v| v.as_str())?.trim();
            if text.is_empty() {
                return None;
            }
            Some(BridgeMessage {
                seq,
                time: time_ms,
                role: "assistant".into(),
                blocks: vec![MessageBlock::Text {
                    text: text.to_string(),
                }],
                interrupted: None,
                streaming: None,
            })
        }
        "reasoning" => {
            let mut parts = Vec::new();
            if let Some(arr) = item.get("summary").and_then(|v| v.as_array()) {
                for s in arr {
                    if let Some(t) = s.as_str() {
                        if !t.trim().is_empty() {
                            parts.push(t.trim().to_string());
                        }
                    }
                }
            }
            if parts.is_empty() {
                if let Some(arr) = item.get("content").and_then(|v| v.as_array()) {
                    for s in arr {
                        if let Some(t) = s.as_str() {
                            if !t.trim().is_empty() {
                                parts.push(t.trim().to_string());
                            }
                        }
                    }
                }
            }
            if parts.is_empty() {
                return None;
            }
            let (text, _, _) = truncate_preview(&parts.join("\n"), limit);
            Some(BridgeMessage {
                seq,
                time: time_ms,
                role: "assistant".into(),
                blocks: vec![MessageBlock::Reasoning { text }],
                interrupted: None,
                streaming: None,
            })
        }
        "commandExecution" => {
            let call_id = item
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("cmd")
                .to_string();
            let command = item
                .get("command")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let output = item
                .get("aggregatedOutput")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let exit_code = item.get("exitCode").and_then(|v| v.as_i64()).unwrap_or(0);
            let (arg_preview, arg_trunc, _) = truncate_preview(&command, limit);
            let (out_preview, out_trunc, total_chars) = truncate_preview(output, limit);

            let mut blocks = vec![MessageBlock::ToolCall {
                call_id: call_id.clone(),
                name: "shell".into(),
                arguments_preview: arg_preview,
                arguments_truncated: arg_trunc,
            }];
            if !output.is_empty() || exit_code != 0 {
                blocks.push(MessageBlock::ToolResult {
                    call_id,
                    name: Some("shell".into()),
                    is_error: exit_code != 0,
                    output_preview: out_preview,
                    output_truncated: out_trunc,
                    total_chars,
                });
            }
            Some(BridgeMessage {
                seq,
                time: time_ms,
                role: "assistant".into(),
                blocks,
                interrupted: None,
                streaming: None,
            })
        }
        "fileChange" => {
            let call_id = item
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("patch")
                .to_string();
            let summary = item
                .get("changes")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|c| c.get("path").and_then(|p| p.as_str()))
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_else(|| "文件修改".into());
            let (arg_preview, arg_trunc, _) = truncate_preview(&summary, limit);
            let mut blocks = vec![MessageBlock::ToolCall {
                call_id,
                name: "file_change".into(),
                arguments_preview: arg_preview,
                arguments_truncated: arg_trunc,
            }];
            let links: Vec<_> = item["changes"].as_array().into_iter().flatten()
                .filter(|c| c["kind"]["type"] != "delete")
                .filter_map(|c| c["path"].as_str())
                .filter(|p| !p.contains(['<', '>', '\r', '\n']))
                .filter_map(|p| {
                    let name = std::path::Path::new(p).file_name()?.to_str()?.replace(['[', ']'], "_");
                    Some(format!("[{name}](<{p}>)"))
                }).take(12).collect();
            if !links.is_empty() {
                blocks.push(MessageBlock::Text { text: links.join("\n") });
            }
            Some(BridgeMessage {
                seq,
                time: time_ms,
                role: "assistant".into(),
                blocks,
                interrupted: None,
                streaming: None,
            })
        }
        "mcpToolCall" => {
            let call_id = item
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("mcp")
                .to_string();
            let name = item
                .get("tool")
                .and_then(|v| v.as_str())
                .unwrap_or("mcp_tool")
                .to_string();
            let args = item
                .get("arguments")
                .map(|v| v.to_string())
                .unwrap_or_default();
            let (arg_preview, arg_trunc, _) = truncate_preview(&args, limit);
            Some(BridgeMessage {
                seq,
                time: time_ms,
                role: "assistant".into(),
                blocks: vec![MessageBlock::ToolCall {
                    call_id,
                    name,
                    arguments_preview: arg_preview,
                    arguments_truncated: arg_trunc,
                }],
                interrupted: None,
                streaming: None,
            })
        }
        _ => None,
    }
}

impl CodexAdapterState {
    async fn ensure_rpc(&self) -> Result<Arc<CodexRpcClient>, String> {
        if let Some(existing) = self.rpc.read().await.clone() {
            return Ok(existing);
        }
        let client = CodexRpcClient::spawn(self.notif_tx.clone()).await?;
        *self.rpc.write().await = Some(Arc::clone(&client));
        Ok(client)
    }

    async fn rpc_call(&self, method: &str, params: Value) -> Result<Value, String> {
        let client = self.ensure_rpc().await?;
        match client.call(method, params.clone()).await {
            Ok(v) => Ok(v),
            Err(err) if err.contains("exited") || err.contains("closed") => {
                *self.rpc.write().await = None;
                self.loaded_threads.lock().await.clear();
                self.applied_models.write().await.clear();
                self.applied_permissions.write().await.clear();
                if method == "turn/start" {
                    return Err("Codex 未确认发送，请查看原对话，避免重复发送".into());
                }
                let client2 = self.ensure_rpc().await?;
                client2.call(method, params).await
            }
            Err(err) => Err(err),
        }
    }

    async fn project_snapshot(&self, alerts: Option<&mut crate::conversation_alerts::AlertLog>) -> Result<(Vec<BridgeWorkspace>, Vec<BridgeSessionSummary>), String> {
        let mode = self.bus.connections.mode(AGENT_ID);
        let gstate = self.project_state().await;
        // A new local fork is ordinary until Codex's two attachment records agree.
        let snapshot = self.side_creation.read().await;
        let desktop = self.thread_pages(&["vscode", "appServer"]);
        let (desktop, terminal) = if mode == "desktop" {
            (desktop.await?, Vec::new())
        } else {
            tokio::try_join!(desktop, self.thread_pages(&["cli", "exec"]))?
        };
        drop(snapshot);
        let overrides = self.workspace_overrides.read().await.clone();
        let running = self.running_threads.read().await.clone();

        let mut sessions = Vec::new();
        let mut paths = Vec::new();
        let mut seen = HashSet::new();
        for item in desktop.iter().chain(&terminal) {
            if item["attachedToThreadId"].is_string() || !thread_visible(&mode, item) {
                continue;
            }
            if let Some(s) = thread_value_to_summary(item, &gstate, &overrides, &running) {
                if !seen.insert(s.id.clone()) { continue; }
                if alerts.is_some() {
                    if let Some(path) = item["path"].as_str().filter(|p| p.ends_with(".jsonl")) {
                        paths.push((s.id.clone(), PathBuf::from(path)));
                    }
                }
                sessions.push(s);
            }
        }
        if let (Some(log), Some(home)) = (alerts, codex_home_dir()) {
            log.poll(&self.bus, home.join("sessions"), paths, crate::conversation_alerts::codex_events).await;
        }
        sessions.sort_by(|a, b| {
            b.pinned
                .cmp(&a.pinned)
                .then_with(|| b.updated_at.cmp(&a.updated_at))
        });
        let workspaces = Self::list_workspaces_with_sessions(gstate, &sessions);
        Ok((workspaces, sessions))
    }

    fn list_workspaces_with_sessions(
        gstate: CodexGlobalState,
        sessions: &[BridgeSessionSummary],
    ) -> Vec<BridgeWorkspace> {
        let mut by_ws: HashMap<String, Vec<String>> = HashMap::new();
        for s in sessions {
            if let Some(wid) = &s.workspace_id {
                by_ws.entry(wid.clone()).or_default().push(s.id.clone());
            }
        }
        gstate
            .projects
            .into_iter()
            .map(|p| {
                let sids = by_ws.remove(&p.id).unwrap_or_default();
                let path = p.root_paths.into_iter().next().unwrap_or_default();
                BridgeWorkspace {
                    id: p.id,
                    agent_id: AGENT_ID.to_string(),
                    title: p.name,
                    path,
                    session_ids: sids,
                    created_at: p.created_at,
                    updated_at: p.updated_at,
                }
            })
            .collect()
    }

    async fn poll_once(&self, alerts: &mut crate::conversation_alerts::AlertLog) {
        let Ok((fresh_ws, fresh_sessions)) = self.project_snapshot(Some(alerts)).await else {
            return;
        };
        {
            let mut prev_ws = self.last_workspaces.write().await;
            let mut seen_ws = HashSet::new();
            for w in fresh_ws {
                seen_ws.insert(w.id.clone());
                let changed = prev_ws.get(&w.id).map(|old| old != &w).unwrap_or(true);
                if changed {
                    prev_ws.insert(w.id.clone(), w.clone());
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "workspace.upsert",
                                    "workspace": w,
                                }),
                            },
                        )
                        .await;
                }
            }
            let removed_ws: Vec<String> = prev_ws
                .keys()
                .filter(|k| !seen_ws.contains(*k))
                .cloned()
                .collect();
            for rid in removed_ws {
                prev_ws.remove(&rid);
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "workspace.remove",
                                "agentId": AGENT_ID,
                                "workspaceId": rid,
                            }),
                        },
                    )
                    .await;
            }
        }

        let mut prev_s = self.last_sessions.write().await;
        let mut seen_s = HashSet::new();
        for s in fresh_sessions {
            seen_s.insert(s.id.clone());
            let changed = prev_s.get(&s.id).map(|old| old != &s).unwrap_or(true);
            if changed {
                prev_s.insert(s.id.clone(), s.clone());
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "session.upsert",
                                "session": s,
                            }),
                        },
                    )
                    .await;
            }
        }
        // thread/list omits newly started threads until their first turn is persisted.
        // Keep the composer attached while the phone applies first-turn settings.
        let now = now_ms();
        let removed_s: Vec<String> = prev_s
            .iter()
            .filter(|(id, s)| !seen_s.contains(*id)
                && !(s.blank && now.saturating_sub(s.updated_at) < 60_000))
            .map(|(id, _)| id.clone())
            .collect();
        for rid in removed_s {
            prev_s.remove(&rid);
            self.side_chats.write().await.retain(|_, (parent, _)| parent != &rid);
            self.bus
                .handle_adapter_frame(
                    AGENT_ID,
                    AdapterToHubFrame::GlobalEvent {
                        event: json!({
                            "type": "session.remove",
                            "agentId": AGENT_ID,
                            "sessionId": rid,
                        }),
                    },
                )
                .await;
        }
    }

    async fn fetch_thread_messages(
        &self,
        thread_id: &str,
        full_detail: bool,
    ) -> Result<Vec<BridgeMessage>, String> {
        // Prefer thread/items/list (paginated thread history), fallback to thread/read(includeTurns: true)
        let mut raw_items: Vec<(Value, i64)> = Vec::new();
        if let Ok(res) = self
            .rpc_call(
                "thread/items/list",
                json!({
                    "threadId": thread_id,
                    "limit": 100,
                    "sortDirection": "desc"
                }),
            )
            .await
        {
            if let Some(arr) = res.get("data").and_then(|v| v.as_array()) {
                for entry in arr.iter().rev() {
                    if let Some(item) = entry.get("item") {
                        let ts = entry
                            .get("completedAtMs")
                            .and_then(|v| v.as_i64())
                            .or_else(|| entry.get("startedAtMs").and_then(|v| v.as_i64()))
                            .unwrap_or_else(now_ms);
                        raw_items.push((item.clone(), normalize_ts_ms(ts)));
                    }
                }
            }
        }

        if raw_items.is_empty() {
            if let Ok(res) = self
                .rpc_call(
                    "thread/read",
                    json!({
                        "threadId": thread_id,
                        "includeTurns": true
                    }),
                )
                .await
            {
                if let Some(turns) = res
                    .get("thread")
                    .and_then(|t| t.get("turns"))
                    .and_then(|v| v.as_array())
                {
                    let base_ts = now_ms();
                    for turn in turns {
                        if let Some(items) = turn.get("items").and_then(|v| v.as_array()) {
                            for item in items {
                                raw_items.push((item.clone(), base_ts));
                            }
                        }
                    }
                }
            }
        }

        let mut messages = Vec::new();
        let mut seq: i64 = 1;
        for (item, ts) in raw_items {
            if let Some(msg) = codex_item_to_message(&item, seq, ts, full_detail) {
                messages.push(msg);
                seq += 1;
            }
        }
        self.live_seq
            .lock()
            .await
            .insert(thread_id.to_string(), seq);
        Ok(messages)
    }

    async fn handle_rpc(&self, method: &str, params: Value) -> Result<Value, String> {
        if let Some(id) = params["sessionId"].as_str() {
            if self.connected_session(id).await.is_none() {
                return Err("对话未连接，请检查 Codex 的连接方式".into());
            }
        }
        match method {
            "listWorkspaces" => {
                let mut cached: Vec<BridgeWorkspace> =
                    self.last_workspaces.read().await.values().cloned().collect();
                let ws = if !cached.is_empty() {
                    cached.sort_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.title.cmp(&b.title)));
                    cached
                } else {
                    self.project_snapshot(None).await?.0
                };
                serde_json::to_value(ws).map_err(|e| e.to_string())
            }
            "listSessions" => {
                let mut cached: Vec<BridgeSessionSummary> =
                    self.last_sessions.read().await.values().cloned().collect();
                let ss = if !cached.is_empty() {
                    cached.sort_by(|a, b| b.pinned.cmp(&a.pinned).then_with(|| b.updated_at.cmp(&a.updated_at)));
                    cached
                } else {
                    self.project_snapshot(None).await?.1
                };
                serde_json::to_value(ss).map_err(|e| e.to_string())
            }
            "listSideChats" | "createSideChat" => {
                let parent = params["sessionId"].as_str().ok_or("缺少主对话")?;
                self.side_chats_for(parent, method == "createSideChat").await
            }
            "listPendingApprovals" => Ok(json!([])),
            "createWorkspace" => {
                let path = params
                    .get("path")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing path".to_string())?
                    .to_string();
                let title = params
                    .get("title")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let ws = tokio::task::spawn_blocking(move || {
                    save_codex_local_project(&path, title.as_deref())
                })
                .await
                .map_err(|e| e.to_string())??;

                self.last_workspaces
                    .write()
                    .await
                    .insert(ws.id.clone(), ws.clone());
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "workspace.upsert",
                                "workspace": ws,
                            }),
                        },
                    )
                    .await;
                serde_json::to_value(ws).map_err(|e| e.to_string())
            }
            "createSession" => {
                let workspace_id = params
                    .get("workspaceId")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let explicit_cwd = params
                    .get("cwd")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let initial_prompt = params
                    .get("initialPrompt")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);

                let gstate = self.project_state().await;
                let cwd = explicit_cwd.or_else(|| {
                    workspace_id.as_ref().and_then(|wid| {
                        gstate
                            .projects
                            .iter()
                            .find(|p| &p.id == wid)
                            .and_then(|p| p.root_paths.first().cloned())
                    })
                });

                let mut start_params = serde_json::Map::new();
                start_params.insert("config".into(), json!({"thread_unload_delay_secs":0}));
                if let Some(wid) = &workspace_id {
                    if let Some((native, _)) = gstate.native_projects.iter().find(|(_, id)| *id == wid) {
                        start_params.insert("projectId".into(), json!(native));
                    } else if cwd.is_none() {
                        return Err("找不到所选项目，请刷新项目列表".into());
                    }
                }
                if let Some(c) = &cwd {
                    start_params.insert("cwd".into(), json!(c));
                }
                let res = self
                    .rpc_call("thread/start", Value::Object(start_params))
                    .await?;
                let thread = res
                    .get("thread")
                    .ok_or_else(|| "Codex thread/start returned no thread".to_string())?;
                let tid = thread
                    .get("id")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Codex thread missing id".to_string())?
                    .to_string();

                self.loaded_threads.lock().await.insert(tid.clone());
                if let Some(wid) = &workspace_id {
                    self.workspace_overrides
                        .write()
                        .await
                        .insert(tid.clone(), wid.clone());
                }

                if let Some(prompt) = initial_prompt {
                    self.send_message_internal(&tid, &prompt, &[], false).await?;
                }

                let overrides = self.workspace_overrides.read().await.clone();
                let running = self.running_threads.read().await.clone();
                let summary = thread_value_to_summary(thread, &gstate, &overrides, &running)
                    .unwrap_or(BridgeSessionSummary {
                        id: tid.clone(),
                        agent_id: AGENT_ID.to_string(),
                        workspace_id,
                        title: "新对话".into(),
                        cwd,
                        updated_at: now_ms(),
                        running: running.contains(&tid),
                        blank: true,
                        archived: false,
                        pinned: false,
                        model: None,
                    });

                self.last_sessions
                    .write()
                    .await
                    .insert(summary.id.clone(), summary.clone());
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "session.upsert",
                                "session": summary,
                            }),
                        },
                    )
                    .await;

                serde_json::to_value(summary).map_err(|e| e.to_string())
            }
            "deleteSession" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let _writer = self.lock_writer(sid).await;
                let _ = self
                    .rpc_call("thread/archive", json!({ "threadId": sid }))
                    .await?;
                self.forget_options(sid).await;
                self.last_sessions.write().await.remove(sid);
                self.remove_side_link(sid).await;
                self.loaded_threads.lock().await.remove(sid);
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "session.remove",
                                "agentId": AGENT_ID,
                                "sessionId": sid,
                            }),
                        },
                    )
                    .await;
                Ok(json!({ "deleted": true }))
            }
            "renameSession" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let title = params
                    .get("title")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing title".to_string())?;
                let _writer = self.lock_writer(sid).await;
                let _ = self
                    .rpc_call("thread/name/set", json!({ "threadId": sid, "name": title }))
                    .await?;
                Ok(json!({ "title": title }))
            }
            "setPinSession" => Err("Codex 暂不支持远程置顶会话".into()),
            "getMessagesPage" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let before_seq = params.get("beforeSeq").and_then(|v| v.as_i64());
                let limit = params
                    .get("limit")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(25)
                    .clamp(1, 100) as usize;

                let all = self.fetch_thread_messages(sid, false).await?;
                let cursor = all.last().map(|m| m.seq).unwrap_or(0);
                let filtered: Vec<BridgeMessage> = match before_seq {
                    Some(b) => all.into_iter().filter(|m| m.seq < b).collect(),
                    None => all,
                };
                let total = filtered.len();
                let start = total.saturating_sub(limit);
                let page_msgs = filtered[start..].to_vec();
                let has_more = start > 0;
                let next_before_seq = if has_more {
                    page_msgs.first().map(|m| m.seq)
                } else {
                    None
                };

                let page = MessagesPage {
                    session_id: sid.to_string(),
                    cursor,
                    messages: page_msgs,
                    has_more,
                    next_before_seq,
                };
                serde_json::to_value(page).map_err(|e| e.to_string())
            }
            "getMessageDetail" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let seq = params
                    .get("seq")
                    .and_then(|v| v.as_i64())
                    .ok_or_else(|| "Missing seq".to_string())?;
                let all = self.fetch_thread_messages(sid, true).await?;
                match all.into_iter().find(|m| m.seq == seq) {
                    Some(msg) => serde_json::to_value(msg).map_err(|e| e.to_string()),
                    None => Ok(Value::Null),
                }
            }
            "sendMessage" | "sendAttachments" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let text = params
                    .get("text")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing text".to_string())?;
                let files = if method == "sendAttachments" { params["files"].as_array().map(Vec::as_slice) } else { None };
                self.send_message_internal(
                    sid, text, files.unwrap_or_default(), params["confirmDesktopSettings"] == true,
                ).await
            }
            "cancelSession" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let _ = self
                    .rpc_call("turn/interrupt", json!({ "threadId": sid }))
                    .await?;
                Ok(json!({ "cancelled": true }))
            }
            "getSessionOptions" | "selectModel" | "selectPermission" => self.options(method, params).await,
            "getModelCatalog" => {
                let res = self.rpc_call("model/list", json!({})).await?;
                Ok(res)
            }
            _ => Err(format!("Unsupported Codex RPC method: {method}")),
        }
    }

    async fn send_message_internal(
        &self, thread_id: &str, text: &str, files: &[Value], confirm_desktop_settings: bool,
    ) -> Result<Value, String> {
        let mut input = vec![json!({"type":"text","text":text})];
        for f in files.iter().filter(|f| f["mediaType"].is_string()) {
            input.push(json!({"type":"localImage","path":f["path"]}));
        }
        let _writer = self.lock_writer(thread_id).await;
        let client = self.ensure_rpc().await?;
        let already_loaded = self.loaded_threads.lock().await.contains(thread_id);
        let selection = self.selections.read().await.get(thread_id).cloned();
        let desktop = if confirm_desktop_settings || self.running_threads.read().await.contains(thread_id) {
            None
        } else {
            client.desktop_route(thread_id, &self.bus.connections.mode(AGENT_ID), already_loaded).await?
        };
        // An existing desktop conversation needs no Hub writer unless the
        // phone requested a settings change that the queue cannot carry.
        let need_writer = desktop.is_none() || selection.is_some();
        if !already_loaded && need_writer {
            // History is paged separately. Do not return the entire transcript before turn/start.
            match client.call("thread/resume", json!({ "threadId": thread_id, "excludeTurns": true,
                "config":{"thread_unload_delay_secs":0} })).await {
                Err(e) if queue::writer_conflict(thread_id, &e) => {
                    return self.queue_for_writer(&client, thread_id, input, confirm_desktop_settings).await;
                }
                Err(e) => return Err(e),
                Ok(res) if res["thread"]["id"] == thread_id => {}
                Ok(_) => return Err("无法核对 Codex 对话，未发送".into()),
            }
            self.loaded_threads
                .lock()
                .await
                .insert(thread_id.to_string());
        }

        if confirm_desktop_settings {
            if !already_loaded {
                self.release_if_idle(&client, thread_id).await;
            }
            return Err("原客户端已释放对话，未发送。请核对手机选择的模型和权限后重新发送".into());
        }

        if let Some(link) = desktop {
            if already_loaded || need_writer {
                if let Err(error) = self.prepare_desktop(&client, thread_id, selection.as_ref()).await {
                    self.release_if_idle(&client, thread_id).await;
                    return Err(error);
                }
                // Verified settings are already durable, even if enqueue fails.
                self.selections.write().await.remove(thread_id);
            }
            let receipt = self.queue_for_writer(&client, thread_id, input, false).await?;
            if !client.wake(link).await {
                self.bus.broadcast_global(&json!({"type":"session.error","agentId":AGENT_ID,
                    "sessionId":thread_id,"message":"消息已排队，请在电脑打开原对话查看，避免重复发送"})).await;
            }
            return Ok(receipt);
        }

        // Emit immediate user message to subscribed mobile clients
        let next_seq = {
            let mut map = self.live_seq.lock().await;
            let entry = map.entry(thread_id.to_string()).or_insert(1);
            let s = *entry;
            *entry += 1;
            s
        };
        let user_msg = BridgeMessage {
            seq: next_seq,
            time: now_ms(),
            role: "user".into(),
            blocks: vec![MessageBlock::Text {
                text: text.to_string(),
            }],
            interrupted: None,
            streaming: None,
        };
        self.bus
            .handle_adapter_frame(
                AGENT_ID,
                AdapterToHubFrame::SessionEvent {
                    session_id: thread_id.to_string(),
                    event: json!({
                        "type": "message.committed",
                        "agentId": AGENT_ID,
                        "sessionId": thread_id,
                        "message": user_msg,
                    }),
                },
            )
            .await;

        let mut turn = json!({"threadId": thread_id, "input": input});
        if let Some(s) = &selection {
            s.apply(&mut turn)?;
        }
        if let Err(error) = self.rpc_call("turn/start", turn).await {
            self.release_if_idle(&client, thread_id).await;
            return Err(error);
        }
        // Codex carries the overrides forward. Never reapply an old grant over later desktop changes.
        if let Some(accepted) = selection {
            if let Some(model) = &accepted.model {
                self.applied_models.write().await.insert(thread_id.into(), model.clone());
            }
            let mut pending = self.selections.write().await;
            if pending.get_mut(thread_id).is_some_and(|next| next.consume(&accepted)) {
                pending.remove(thread_id);
            }
        }
        Ok(json!({"accepted":true}))
    }

    async fn handle_notification(self: &Arc<Self>, method: &str, params: Value) {
        let tid = params
            .get("threadId")
            .and_then(|v| v.as_str())
            .or_else(|| {
                params
                    .get("thread")
                    .and_then(|t| t.get("id"))
                    .and_then(|v| v.as_str())
            })
            .map(String::from);

        match method {
            "item/tool/requestUserInput" | "item/commandExecution/requestApproval" |
            "item/fileChange/requestApproval" | "item/permissions/requestApproval" => {
                if let Some(tid) = tid {
                    self.bus.broadcast_global(&json!({
                        "type":"session.question","agentId":AGENT_ID,"sessionId":tid,
                        "callId":params["itemId"],"approval":method.ends_with("requestApproval"),
                    })).await;
                }
            }
            "turn/started" => {
                if let Some(tid) = tid {
                    self.running_threads.write().await.insert(tid.clone());
                    if let Some(session) = self.last_sessions.write().await.get_mut(&tid) {
                        session.running = true;
                    } else if let Some((_, side)) = self.side_chats.write().await.get_mut(&tid) {
                        side.running = true;
                    }
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "session.status",
                                    "agentId": AGENT_ID,
                                    "sessionId": tid,
                                    "running": true,
                                }),
                            },
                        )
                        .await;
                    let turn_id = params
                        .get("turn")
                        .and_then(|t| t.get("id"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("turn")
                        .to_string();
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::SessionEvent {
                                session_id: tid.clone(),
                                event: json!({
                                    "type": "message.stream_start",
                                    "agentId": AGENT_ID,
                                    "sessionId": tid,
                                    "attemptId": turn_id,
                                }),
                            },
                        )
                        .await;
                }
            }
            "turn/completed" => {
                if let Some(tid) = tid {
                    self.running_threads.write().await.remove(&tid);
                    if let Some(session) = self.last_sessions.write().await.get_mut(&tid) {
                        session.running = false;
                    } else if let Some((_, side)) = self.side_chats.write().await.get_mut(&tid) {
                        side.running = false;
                    }
                    if let Some(message) = params.pointer("/turn/error/message").and_then(Value::as_str) {
                        self.bus.handle_adapter_frame(AGENT_ID, AdapterToHubFrame::GlobalEvent {
                            event: json!({"type":"session.error","agentId":AGENT_ID,"sessionId":tid,
                                "turnId":params["turn"]["id"],
                                "message":message.chars().take(350).collect::<String>()}),
                        }).await;
                    }
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::SessionEvent {
                                session_id: tid.clone(),
                                event: json!({
                                    "type": "message.stream_end",
                                    "agentId": AGENT_ID,
                                    "sessionId": tid,
                                }),
                            },
                        )
                        .await;
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "session.status",
                                    "agentId": AGENT_ID,
                                    "sessionId": tid,
                                    "running": false,
                                    "turnId": params["turn"]["id"],
                                    "interrupted": matches!(params["turn"]["status"].as_str(),
                                        Some("interrupted" | "failed" | "cancelled" | "canceled"))
                                        || !params["turn"]["error"].is_null(),
                                }),
                            },
                        )
                        .await;
                    let state = Arc::downgrade(self);
                    tokio::spawn(async move {
                        if let Some(state) = state.upgrade() {
                            state.release_idle(&tid).await;
                        }
                    });
                }
            }
            "item/agentMessage/delta" => {
                if let Some(tid) = tid {
                    let delta = params
                        .get("delta")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    if !delta.is_empty() {
                        let attempt = params
                            .get("turnId")
                            .and_then(|v| v.as_str())
                            .unwrap_or("turn");
                        self.bus
                            .handle_adapter_frame(
                                AGENT_ID,
                                AdapterToHubFrame::SessionEvent {
                                    session_id: tid.clone(),
                                    event: json!({
                                        "type": "message.stream_delta",
                                        "agentId": AGENT_ID,
                                        "sessionId": tid,
                                        "attemptId": attempt,
                                        "channel": "text",
                                        "delta": delta,
                                    }),
                                },
                            )
                            .await;
                    }
                }
            }
            "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
                if let Some(tid) = tid {
                    let delta = params
                        .get("delta")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    if !delta.is_empty() {
                        let attempt = params
                            .get("turnId")
                            .and_then(|v| v.as_str())
                            .unwrap_or("turn");
                        self.bus
                            .handle_adapter_frame(
                                AGENT_ID,
                                AdapterToHubFrame::SessionEvent {
                                    session_id: tid.clone(),
                                    event: json!({
                                        "type": "message.stream_delta",
                                        "agentId": AGENT_ID,
                                        "sessionId": tid,
                                        "attemptId": attempt,
                                        "channel": "reasoning",
                                        "delta": delta,
                                    }),
                                },
                            )
                            .await;
                    }
                }
            }
            "item/completed" => {
                if let (Some(tid), Some(item)) = (tid, params.get("item")) {
                    // Skip userMessage here since we already emitted it optimistically on send
                    if item.get("type").and_then(|v| v.as_str()) == Some("userMessage") {
                        return;
                    }
                    let seq = {
                        let mut map = self.live_seq.lock().await;
                        let entry = map.entry(tid.clone()).or_insert(1);
                        let s = *entry;
                        *entry += 1;
                        s
                    };
                    if let Some(msg) = codex_item_to_message(item, seq, now_ms(), false) {
                        self.bus
                            .handle_adapter_frame(
                                AGENT_ID,
                                AdapterToHubFrame::SessionEvent {
                                    session_id: tid.clone(),
                                    event: json!({
                                        "type": "message.committed",
                                        "agentId": AGENT_ID,
                                        "sessionId": tid,
                                        "message": msg,
                                    }),
                                },
                            )
                            .await;
                    }
                }
            }
            "thread/settings/updated" => {
                if let Some(id) = tid {
                    self.remember_settings(&id, &params["threadSettings"]).await;
                }
            }
            "thread/closed" => {
                if let Some(id) = tid {
                    self.loaded_threads.lock().await.remove(&id);
                    self.applied_models.write().await.remove(&id);
                    self.applied_permissions.write().await.remove(&id);
                }
            }
            "thread/archived" | "thread/deleted" => {
                if let Some(tid) = tid {
                    self.forget_options(&tid).await;
                    self.last_sessions.write().await.remove(&tid);
                    self.remove_side_link(&tid).await;
                    self.loaded_threads.lock().await.remove(&tid);
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "session.remove",
                                    "agentId": AGENT_ID,
                                    "sessionId": tid,
                                }),
                            },
                        )
                        .await;
                }
            }
            _ => {}
        }
    }
}

/// Spawn the built-in OpenAI Codex (GPT) adapter and register it directly onto `HubBus`.
pub fn spawn_codex_adapter(bus: Arc<HubBus>) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let (notif_tx, mut notif_rx) = mpsc::unbounded_channel::<(String, Value)>();

        // Probe codex app-server availability before registering so we don't register a broken agent
        let initial_rpc = match CodexRpcClient::spawn(notif_tx.clone()).await {
            Ok(c) => c,
            Err(err) => {
                bus.connections.failed(AGENT_ID, "无法启动 codex app-server，请检查 CLI 是否安装".into());
                bus.refresh_clients();
                tracing::warn!("Codex adapter not started (codex app-server unavailable): {err}");
                return;
            }
        };

        let state = Arc::new(CodexAdapterState {
            bus: Arc::clone(&bus),
            rpc: RwLock::new(Some(initial_rpc)),
            loaded_threads: Mutex::new(HashSet::new()),
            writers: Mutex::default(),
            running_threads: RwLock::new(HashSet::new()),
            selections: RwLock::default(),
            applied_models: RwLock::default(),
            applied_permissions: RwLock::default(),
            workspace_overrides: RwLock::new(HashMap::new()),
            followed_sessions: RwLock::new(HashSet::new()),
            native_project_cache: RwLock::default(),
            last_workspaces: RwLock::new(HashMap::new()),
            last_sessions: RwLock::new(HashMap::new()),
            side_chats: RwLock::default(),
            side_creation: RwLock::default(),
            live_seq: Mutex::new(HashMap::new()),
            notif_tx,
        });

        // Pre-populate initial workspace & session maps so background poller only broadcasts real diffs
        let mut alerts = crate::conversation_alerts::AlertLog::default();
        if let Ok((initial_ws, initial)) = state.project_snapshot(Some(&mut alerts)).await {
            {
                let mut ws_map = state.last_workspaces.write().await;
                for w in initial_ws {
                    ws_map.insert(w.id.clone(), w);
                }
            }
            let mut s_map = state.last_sessions.write().await;
            for s in initial {
                s_map.insert(s.id.clone(), s);
            }
        }

        let descriptor = AgentDescriptor {
            id: AGENT_ID.to_string(),
            kind: "codex".to_string(),
            display_name: match bus.connections.mode(AGENT_ID).as_str() {
                "cli" => "Codex CLI",
                "both" => "Codex (GPT) · 桌面 + CLI",
                _ => "Codex (GPT)",
            }.to_string(),
            available: true,
            capabilities: AgentCapabilities {
                create_workspace: true,
                delete_workspace: false,
                create_session: true,
                delete_session: true,
                rename_session: true,
                pin_session: false,
                stream_delta: true,
                approvals: false,
                model_selection: true,
            },
        };

        let (hub_tx, mut hub_rx) = mpsc::unbounded_channel::<String>();
        if !bus.register_adapter(descriptor, hub_tx).await { return; }
        let mut workers = tokio::task::JoinSet::new();
        tracing::info!("Built-in Codex (GPT) adapter registered on HubBus");

        // Notification forwarder
        let notif_state = Arc::clone(&state);
        workers.spawn(async move {
            while let Some((method, params)) = notif_rx.recv().await {
                notif_state.handle_notification(&method, params).await;
            }
        });

        // Background live sync poller for desktop-side Codex project/session changes
        let poll_state = Arc::clone(&state);
        workers.spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(4));
            ticker.tick().await;
            loop {
                ticker.tick().await;
                poll_state.poll_once(&mut alerts).await;
            }
        });

        // Hub -> Adapter command loop
        while let Some(raw) = hub_rx.recv().await {
            let Ok(frame) = serde_json::from_str::<HubToAdapterFrame>(&raw) else {
                continue;
            };
            while workers.try_join_next().is_some() {}
            let st = Arc::clone(&state);
            workers.spawn(async move {
                match frame {
                    HubToAdapterFrame::RpcRequest {
                        rpc_id,
                        method,
                        params,
                    } => {
                        let resp = match st.handle_rpc(&method, params).await {
                            Ok(result) => AdapterToHubFrame::RpcResponse {
                                rpc_id,
                                ok: true,
                                result: Some(result),
                                error: None,
                            },
                            Err(err) => AdapterToHubFrame::RpcResponse {
                                rpc_id,
                                ok: false,
                                result: None,
                                error: Some(err),
                            },
                        };
                        st.bus.handle_adapter_frame(AGENT_ID, resp).await;
                    }
                    HubToAdapterFrame::SessionFollow { session_id } => {
                        st.followed_sessions.write().await.insert(session_id);
                    }
                    HubToAdapterFrame::SessionUnfollow { session_id } => {
                        st.followed_sessions.write().await.remove(&session_id);
                    }
                }
            });
        }
    })
}
