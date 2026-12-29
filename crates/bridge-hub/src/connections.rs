use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};

use serde_json::{json, Value};
use tokio::task::JoinHandle;

use crate::adapter_bus::HubBus;
use crate::antigravity_adapter::{spawn_antigravity_adapter, AntigravityConfig};
use crate::cli::{Program, ADDED, CC, CURSOR, OC, PI};
use crate::codex_adapter::spawn_codex_adapter;

pub const CODEX: &str = "codex";
pub const DOT: &str = "dot";
pub const DSH: &str = "deepseek-harness";
pub const DESKTOP: &str = "antigravity";
pub const AGY: &str = "antigravity-cli";

fn modes(id: &str) -> &'static [&'static str] {
    match id {
        CODEX => &["desktop", "cli", "both", "off"],
        DOT => &["off", "desktop"],
        DSH => &["desktop", "cli", "off"],
        DESKTOP => &["desktop", "off"],
        AGY | CC | OC | CURSOR | PI => &["off", "cli"],
        _ => &[],
    }
}

#[derive(Default)]
pub struct Connections {
    path: Option<PathBuf>,
    port: u16,
    selected: RwLock<HashMap<String, String>>,
    managed: Mutex<HashMap<String, JoinHandle<()>>>,
    errors: Mutex<HashMap<String, String>>,
    pub(crate) edit: tokio::sync::RwLock<()>,
    pub(crate) changes: tokio::sync::watch::Sender<()>,
    blocked: RwLock<Vec<&'static str>>,
    ag_config: RwLock<Option<AntigravityConfig>>,
}

impl Connections {
    pub fn load(path: Option<PathBuf>, port: u16) -> std::io::Result<Self> {
        let selected = match path.as_deref().map(std::fs::read).transpose() {
            Ok(Some(raw)) => serde_json::from_slice::<HashMap<String, String>>(&raw)
                .map_err(std::io::Error::other)?,
            Ok(None) => HashMap::new(),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => HashMap::new(),
            Err(e) => return Err(e),
        };
        if selected
            .iter()
            .any(|(id, mode)| !modes(id).contains(&mode.as_str()))
        {
            return Err(std::io::Error::other("Agent 连接设置无效"));
        }
        Ok(Self {
            path,
            port,
            selected: RwLock::new(selected),
            ..Self::default()
        })
    }

    pub fn mode(&self, id: &str) -> String {
        if self.blocked.read().unwrap().contains(&id) {
            return "off".into();
        }
        self.selected
            .read()
            .unwrap()
            .get(id)
            .cloned()
            .unwrap_or_else(|| modes(id).first().copied().unwrap_or("desktop").into())
    }

    pub fn enabled(&self, id: &str) -> bool {
        self.mode(id) != "off"
    }

    pub(crate) fn accepts(&self, id: &str, plugin_cli: Option<bool>) -> bool {
        match plugin_cli {
            Some(cli) if id == DSH => self.mode(id) == if cli { "cli" } else { "desktop" },
            Some(cli) => !cli && modes(id).is_empty(),
            None => self.enabled(id),
        }
    }

    pub(crate) fn options(&self, id: &str) -> &'static [&'static str] {
        if self.blocked.read().unwrap().contains(&id) {
            &[]
        } else {
            modes(id)
        }
    }

    pub(crate) fn error(&self, id: &str) -> Option<String> {
        self.errors.lock().unwrap().get(id).cloned()
    }

    fn save(&self, id: &str, mode: &str) -> Result<(), String> {
        if !self.options(id).contains(&mode) {
            return Err("不支持的连接方式".into());
        }
        let mut values = self.selected.read().unwrap().clone();
        values.insert(id.to_owned(), mode.to_owned());
        if let Some(path) = &self.path {
            let persist = || -> std::io::Result<()> {
                if let Some(dir) = path.parent() {
                    std::fs::create_dir_all(dir)?;
                }
                let tmp = path.with_extension("tmp");
                std::fs::write(&tmp, serde_json::to_vec_pretty(&values)?)?;
                std::fs::rename(tmp, path)
            };
            persist().map_err(|e| format!("无法保存连接设置：{e}"))?;
        }
        *self.selected.write().unwrap() = values;
        Ok(())
    }

    pub(crate) fn failed(&self, id: &str, reason: String) {
        self.errors.lock().unwrap().insert(id.into(), reason);
    }

    pub(crate) async fn stop(&self, id: &str) {
        let worker = self.managed.lock().unwrap().remove(id);
        if let Some(worker) = worker {
            worker.abort();
            let _ = worker.await;
        }
    }
}

pub async fn start(
    bus: &Arc<HubBus>,
    codex: bool,
    antigravity: bool,
    ag: Option<AntigravityConfig>,
) {
    let cfg = &bus.connections;
    let _lock = cfg.edit.write().await;
    if !codex {
        cfg.blocked.write().unwrap().extend([CODEX, DOT]);
    }
    if !antigravity {
        cfg.blocked.write().unwrap().extend([DESKTOP, AGY]);
    }
    *cfg.ag_config.write().unwrap() = ag;
    for id in [CODEX, DOT, DESKTOP, AGY, DSH].into_iter().chain(ADDED) {
        if cfg.enabled(id) {
            if let Err(e) = ensure(bus, id) {
                cfg.failed(id, e);
            }
        }
    }
}

pub(crate) fn ensure(bus: &Arc<HubBus>, id: &str) -> Result<(), String> {
    let cfg = &bus.connections;
    let mode = cfg.mode(id);
    if mode == "off" {
        return Err("请先启用此连接".into());
    }
    let mut workers = cfg.managed.lock().unwrap();
    if workers.get(id).is_some_and(|task| !task.is_finished()) {
        return Ok(());
    }
    cfg.errors.lock().unwrap().remove(id);
    let worker = match id {
        CODEX => spawn_codex_adapter(bus.clone()),
        DOT => crate::codex_adapter::dot::spawn(bus.clone()),
        DESKTOP => {
            let ag = cfg
                .ag_config
                .read()
                .unwrap()
                .clone()
                .or_else(|| AntigravityConfig::from_env_and_args(None, None))
                .ok_or("未检测到 Antigravity 桌面端")?;
            spawn_antigravity_adapter(bus.clone(), ag)
        }
        AGY | OC | CURSOR => crate::agy::spawn(bus.clone(), Program::resolve(id)?),
        PI | CC => crate::local_cli::spawn(bus.clone(), Program::resolve(id)?),
        DSH if mode == "cli" => spawn_dsh(bus.clone())?,
        DSH => return Ok(()),
        _ => return Err("未知 Agent".into()),
    };
    workers.insert(id.into(), worker);
    Ok(())
}

pub async fn change(bus: &Arc<HubBus>, id: &str, body: &Value) -> Result<Value, (u16, String)> {
    let mode = body["mode"].as_str().ok_or((400, "缺少连接方式".into()))?;
    let cfg = &bus.connections;
    let _lock = cfg.edit.write().await;
    if !cfg.options(id).contains(&mode) {
        return Err((400, "此主机不支持该连接方式".into()));
    }
    let old = cfg.mode(id);
    if body["previous"] != old {
        return Err((409, "连接状态已变化，请刷新".into()));
    }
    if mode == "cli" && id == DSH {
        dsh_command().map_err(|e| (404, e))?;
    }
    if mode == "cli" && (id == AGY || ADDED.contains(&id)) {
        Program::resolve(id).map_err(|e| (404, e))?;
    }
    if old != mode {
        if bus.agent_ids().await.iter().any(|s| s == id) {
            let sessions = bus.call_rpc(id, "listSessions", json!({})).await?;
            if sessions
                .as_array()
                .is_some_and(|s| s.iter().any(|v| v["running"] == true))
            {
                return Err((409, "该 Agent 正在处理消息，请完成或停止后切换".into()));
            }
        }
        cfg.save(id, mode).map_err(|e| (500, e))?;
        cfg.stop(id).await;
        cfg.changes.send_replace(());
        bus.detach(id, None).await;
        cfg.errors.lock().unwrap().remove(id);
    }
    if mode != "off" {
        if let Err(e) = ensure(bus, id) {
            cfg.failed(id, e);
        }
    }
    bus.refresh_clients();
    Ok(json!({"id":id,"mode":mode,"error":cfg.error(id)}))
}

pub(crate) fn find(name: &str) -> Option<PathBuf> {
    std::env::split_paths(&std::env::var_os("PATH")?)
        .filter(|dir| dir.is_absolute())
        .map(|dir| dir.join(name))
        .find(|p| p.is_file())
}

pub(crate) fn agy_path() -> Option<PathBuf> {
    find(if cfg!(windows) { "agy.exe" } else { "agy" }).or_else(|| {
        let path = PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("agy/bin/agy.exe");
        path.is_file().then_some(path)
    })
}

fn plugin_path() -> Option<PathBuf> {
    #[cfg(debug_assertions)]
    if let Some(root) = Path::new(env!("CARGO_MANIFEST_DIR")).ancestors().nth(2) {
        let entry = root.join("packages/dsh-bridge-plugin/dist/index.js");
        if entry.is_file() {
            return Some(entry);
        }
    }
    let mut exe = std::env::current_exe().ok()?;
    while exe.pop() {
        let entry = exe.join("packages/dsh-bridge-plugin/dist/index.js");
        if entry.is_file() {
            return Some(entry);
        }
    }
    None
}

fn dsh_command() -> Result<(tokio::process::Command, PathBuf), String> {
    let entry = plugin_path().ok_or("请将 DSH 插件与 Hub 一起安装")?;
    let mut cmd = if cfg!(windows) {
        if let Some(bin) = find("dsh.exe") {
            tokio::process::Command::new(bin)
        } else {
            let launcher = find("dsh.cmd").ok_or("找不到 dsh 命令")?;
            let js = launcher
                .with_file_name("node_modules")
                .join("@deepseek-ai/dsh/lib/bin.js");
            if !js.is_file() {
                return Err("找不到 npm 安装的 dsh 入口".into());
            }
            let mut c = tokio::process::Command::new(find("node.exe").ok_or("找不到 Node.js")?);
            c.arg(js);
            c
        }
    } else {
        tokio::process::Command::new(find("dsh").ok_or("找不到 dsh 命令")?)
    };
    cmd.arg("web");
    Ok((cmd, entry))
}

pub(crate) fn has_dsh_cli() -> bool {
    dsh_command().is_ok()
}

fn spawn_dsh(bus: Arc<HubBus>) -> Result<JoinHandle<()>, String> {
    let (mut cmd, entry) = dsh_command()?;
    let cfg = &bus.connections;
    let root = cfg
        .path
        .as_deref()
        .and_then(Path::parent)
        .ok_or("未配置主机数据目录")?;
    let patch = root.join(format!("dsh-cli-{}.yml", cfg.port));
    // JSON is valid YAML. A per-launch overlay leaves the user's CLI and desktop profiles intact.
    let config = json!([{"insert":[{"id":"agent-bridge-dsh","name":entry.to_string_lossy().replace('\\',"/"),
        "config":{"hubUrl":format!("ws://127.0.0.1:{}/ws/v1/adapter?cli=1",cfg.port)}}]}]);
    std::fs::write(&patch, config.to_string()).map_err(|e| e.to_string())?;
    cmd.arg("--patch")
        .arg(patch)
        .args(["--host", "127.0.0.1", "--port", "0", "--no-open"])
        .env("ROAM_DSH_MANAGED", "1")
        .current_dir(root)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    #[cfg(windows)]
    cmd.creation_flags(0x08000000);
    let mut child = cmd.spawn().map_err(|e| format!("无法启动 dsh：{e}"))?;
    let input = child.stdin.take();
    Ok(tokio::spawn(async move {
        let _input = input;
        tokio::select! {
            _ = child.wait() => {},
            _ = tokio::time::sleep(std::time::Duration::from_secs(60)) => {
                if !bus.agent_ids().await.iter().any(|id|id == DSH) {
                    bus.connections.failed(DSH, "dsh 未连接，请检查插件和 CLI 配置后重连".into());
                    bus.refresh_clients();
                    return;
                }
                let _ = child.wait().await;
            }
        }
        bus.connections
            .failed(DSH, "dsh CLI 已退出，请检查版本和配置后重连".into());
        bus.refresh_clients();
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn disabled_agent_cannot_rejoin_or_be_launched_from_stale_settings() {
        let bus = HubBus::new("test".to_owned());
        let off = json!({"mode":"off", "previous":"desktop"});
        change(&bus, DSH, &off).await.unwrap();
        assert!(!bus.connections.accepts(DSH, Some(false)));
        assert!(!bus.connections.accepts(DSH, Some(true)));
        assert_eq!(
            bus.call_rpc(DSH, "listSessions", json!({}))
                .await
                .unwrap_err()
                .0,
            403
        );
        assert!(ensure(&bus, DSH).is_err());
        assert_eq!(change(&bus, DSH, &off).await.unwrap_err().0, 409);
        assert_eq!(
            change(&bus, DSH, &json!({"mode":"both","previous":"off"}))
                .await
                .unwrap_err()
                .0,
            400
        );
        change(&bus, DSH, &json!({"mode":"desktop","previous":"off"}))
            .await
            .unwrap();
        assert!(bus.connections.accepts(DSH, Some(false)));
        assert!(!bus.connections.accepts(DSH, Some(true)));
    }

    #[tokio::test]
    async fn startup_flags_are_not_overridden_by_remote_changes() {
        let bus = HubBus::new("test".to_owned());
        start(&bus, false, false, None).await;
        for id in [CODEX, DESKTOP, AGY] {
            assert!(!bus.connections.enabled(id));
            assert!(bus.connections.options(id).is_empty());
            assert_eq!(
                change(&bus, id, &json!({"mode":"cli","previous":"off"}))
                    .await
                    .unwrap_err()
                    .0,
                400
            );
        }
    }

    #[test]
    fn preferences_survive_restart_and_dsh_has_only_one_owner() {
        let path = std::env::temp_dir().join(format!("roam-{}.json", uuid::Uuid::new_v4()));
        let cfg = Connections::load(Some(path.clone()), 123).unwrap();
        assert!(cfg.accepts(DSH, Some(false)));
        assert!(!cfg.accepts(DSH, Some(true)));
        assert!(!cfg.enabled(AGY));
        assert!(cfg.save(DSH, "both").is_err());
        cfg.save(DSH, "cli").unwrap();
        cfg.save(CODEX, "off").unwrap();
        let fresh = Connections::load(Some(path.clone()), 123).unwrap();
        assert!(!fresh.accepts(DSH, Some(false)));
        assert!(fresh.accepts(DSH, Some(true)));
        assert!(!fresh.enabled(CODEX));
        assert!(!fresh.accepts(CODEX, Some(false)));
        std::fs::remove_file(path).unwrap();
    }
}
