use std::collections::{HashMap, HashSet};
use std::env;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::Arc;

use serde::{Deserialize, Serialize};

use crate::adapter_bus::HubBus;
use crate::connections::{self, AGY, CODEX, DESKTOP, DOT, DSH};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostAgentInfo {
    pub id: String,
    pub display_name: String,
    pub installed: bool,
    pub connected: bool,
    pub process_running: bool,
    pub launchable: bool,
    pub connection_mode: String,
    pub connection_modes: Vec<String>,
    pub connection_error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub launch_target: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct CustomAgentPaths {
    #[serde(default)]
    paths: HashMap<String, String>,
}

fn load_custom_paths() -> HashMap<String, String> {
    let Some(home) = env::var_os("USERPROFILE").or_else(|| env::var_os("HOME")) else {
        return HashMap::new();
    };
    let p = PathBuf::from(home)
        .join(".agent-bridge")
        .join("agents.json");
    let Ok(raw) = std::fs::read_to_string(p) else {
        return HashMap::new();
    };
    serde_json::from_str::<CustomAgentPaths>(&raw)
        .map(|c| c.paths)
        .unwrap_or_default()
}

fn find_first_existing(candidates: &[PathBuf]) -> Option<String> {
    for p in candidates {
        if p.exists() {
            return Some(p.to_string_lossy().to_string());
        }
    }
    None
}

fn find_deepseek_target(custom: &HashMap<String, String>) -> Option<String> {
    if let Some(p) = custom.get("deepseek-harness") {
        if !p.trim().is_empty() {
            return Some(p.trim().to_string());
        }
    }
    let mut candidates = vec![PathBuf::from(r"E:\Software\dsh\DeepSeek Harness.exe")];
    if let Some(local) = env::var_os("LOCALAPPDATA") {
        let base = PathBuf::from(local);
        candidates.push(base.join("Programs").join("DeepSeek Harness").join("DeepSeek Harness.exe"));
        candidates.push(base.join("Programs").join("dsh").join("DeepSeek Harness.exe"));
        candidates.push(base.join("dsh").join("DeepSeek Harness.exe"));
    }
    if let Some(pf) = env::var_os("ProgramFiles") {
        candidates.push(PathBuf::from(pf).join("DeepSeek Harness").join("DeepSeek Harness.exe"));
    }
    find_first_existing(&candidates)
}

#[cfg(windows)]
pub(crate) fn antigravity_executable() -> Option<PathBuf> {
    find_antigravity_target(&load_custom_paths()).map(PathBuf::from)
}

fn find_antigravity_target(custom: &HashMap<String, String>) -> Option<String> {
    if let Some(p) = custom.get("antigravity") {
        if !p.trim().is_empty() {
            return Some(p.trim().to_string());
        }
    }
    let mut candidates = Vec::new();
    if let Some(local) = env::var_os("LOCALAPPDATA") {
        candidates.push(
            PathBuf::from(local)
                .join("Programs")
                .join("antigravity")
                .join("Antigravity.exe"),
        );
    }
    if let Some(pf) = env::var_os("ProgramFiles") {
        candidates.push(PathBuf::from(pf).join("Antigravity").join("Antigravity.exe"));
    }
    find_first_existing(&candidates)
}

fn find_codex_target(custom: &HashMap<String, String>) -> Option<String> {
    if let Some(p) = custom.get("codex") {
        if !p.trim().is_empty() {
            return Some(p.trim().to_string());
        }
    }
    // Check Windows Store Codex Desktop installation or ~/.codex
    if cfg!(windows) {
        if let Ok(entries) = std::fs::read_dir(r"C:\Program Files\WindowsApps") {
            for e in entries.flatten() {
                let name = e.file_name().to_string_lossy().to_string();
                if name.starts_with("OpenAI.Codex_") {
                    return Some("shell:AppsFolder\\OpenAI.Codex_2p2nqsd0c76g0!App".to_string());
                }
            }
        }
        if let Some(home) = env::var_os("USERPROFILE") {
            if PathBuf::from(home).join(".codex").exists() {
                return Some("shell:AppsFolder\\OpenAI.Codex_2p2nqsd0c76g0!App".to_string());
            }
        }
    }
    None
}

fn running_process_names_lower() -> HashSet<String> {
    let mut set = HashSet::new();
    if cfg!(windows) {
        if let Ok(out) = Command::new("tasklist")
            .args(["/FO", "CSV", "/NH"])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
        {
            let text = String::from_utf8_lossy(&out.stdout);
            for line in text.lines() {
                if let Some(first) = line.split(',').next() {
                    let clean = first.trim().trim_matches('"').to_lowercase();
                    if !clean.is_empty() {
                        set.insert(clean);
                    }
                }
            }
        }
    }
    set
}

pub async fn list_host_agents(bus: &Arc<HubBus>) -> Vec<HostAgentInfo> {
    let connected_ids: HashSet<String> = bus.agent_ids().await.into_iter().collect();
    let (custom, procs) = tokio::task::spawn_blocking(|| {
        (load_custom_paths(), running_process_names_lower())
    })
    .await
    .unwrap_or_default();

    let dsh_target = find_deepseek_target(&custom);
    let codex_target = find_codex_target(&custom);
    let ag_target = find_antigravity_target(&custom);

    let cfg = &bus.connections;
    let choices = |id: &str| cfg.options(id).iter().map(|s| s.to_string()).collect();
    let mut agents = vec![
        HostAgentInfo {
            id: "deepseek-harness".into(),
            connection_mode: cfg.mode(DSH),
            connection_modes: choices(DSH),
            connection_error: cfg.error(DSH),
            display_name: "DeepSeek Harness".into(),
            installed: dsh_target.is_some() || connected_ids.contains(DSH) || connections::has_dsh_cli(),
            connected: connected_ids.contains("deepseek-harness"),
            process_running: procs.contains("deepseek harness.exe"),
            launchable: dsh_target.is_some(),
            launch_target: dsh_target,
        },
        HostAgentInfo {
            id: "codex".into(),
            connection_mode: cfg.mode(CODEX),
            connection_modes: choices(CODEX),
            connection_error: cfg.error(CODEX),
            display_name: "Codex (GPT)".into(),
            installed: codex_target.is_some() || connected_ids.contains("codex"),
            connected: connected_ids.contains("codex"),
            process_running: procs.contains("chatgpt.exe") || procs.contains("codex.exe"),
            launchable: codex_target.is_some(),
            launch_target: codex_target.clone(),
        },
        HostAgentInfo {
            id: DOT.into(),
            connection_mode: cfg.mode(DOT),
            connection_modes: choices(DOT),
            connection_error: cfg.error(DOT),
            display_name: "Dot".into(),
            installed: codex_target.is_some() || connected_ids.contains(DOT) || connected_ids.contains(CODEX),
            connected: connected_ids.contains(DOT),
            process_running: connected_ids.contains(DOT),
            launchable: !connected_ids.contains(DOT),
            launch_target: None,
        },
        HostAgentInfo {
            id: "antigravity".into(),
            connection_mode: cfg.mode(DESKTOP),
            connection_modes: choices(DESKTOP),
            connection_error: cfg.error(DESKTOP),
            display_name: "Antigravity (反重力)".into(),
            installed: ag_target.is_some() || connected_ids.contains("antigravity"),
            connected: connected_ids.contains("antigravity"),
            process_running: procs.contains("antigravity.exe"),
            launchable: ag_target.is_some(),
            launch_target: ag_target,
        },
        HostAgentInfo {
            id: AGY.into(),
            display_name: "Antigravity CLI (agy)".into(),
            connection_mode: cfg.mode(AGY),
            connection_modes: choices(AGY),
            connection_error: cfg.error(AGY),
            installed: connections::agy_path().is_some(),
            connected: connected_ids.contains(AGY),
            process_running: connected_ids.contains(AGY),
            launchable: false,
            launch_target: None,
        },
    ];
    for id in crate::cli::ADDED {
        let installed = crate::cli::Program::resolve(id).is_ok();
        let connected = connected_ids.contains(id);
        agents.push(HostAgentInfo {
            id: id.into(),
            display_name: crate::cli::label(id).into(),
            connection_mode: cfg.mode(id),
            connection_modes: choices(id),
            connection_error: cfg.error(id),
            installed, connected, process_running: connected, launchable: false, launch_target: None,
        });
    }
    for agent in &mut agents {
        match agent.connection_mode.as_str() {
            "off" => { agent.launchable = false; agent.connected = false; }
            "cli" => { agent.launchable = agent.installed; agent.launch_target = None; }
            _ => {}
        }
    }
    agents
}

fn spawn_detached_target(target: &str) -> Result<(), String> {
    if cfg!(windows) {
        if target.starts_with("shell:") {
            Command::new("explorer.exe")
                .arg(target)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|e| format!("启动应用失败: {e}"))?;
        } else {
            Command::new(target)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|e| format!("启动程序失败 ({target}): {e}"))?;
        }
        Ok(())
    } else {
        Command::new(target)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("Failed to spawn {target}: {e}"))?;
        Ok(())
    }
}

pub async fn launch_host_agent(bus: &Arc<HubBus>, agent_id: &str) -> Result<String, (u16, String)> {
    let _lock = bus.connections.edit.write().await;
    let agents = list_host_agents(bus).await;
    let Some(info) = agents.into_iter().find(|a| a.id == agent_id) else {
        return Err((404, format!("未知的 Agent: {agent_id}")));
    };

    if info.connection_mode == "off" {
        return Err((403, "该 Agent 已关闭，请先在设置中启用".into()));
    }
    if !info.connected {
        if let Err(e) = connections::ensure(bus, agent_id) {
            if agent_id != DESKTOP || info.launch_target.is_none() {
                return Err((503, e));
            }
        }
    }
    if agent_id == DOT {
        return Ok("正在连接个人 Dot 主对话".into());
    }
    if info.connection_mode == "cli" {
        return Ok(format!("正在连接 {} 命令行", info.display_name));
    }

    if info.process_running && info.connected {
        return Ok(format!("{} 已在运行并在线", info.display_name));
    }

    let Some(target) = info.launch_target else {
        return Err((
            404,
            format!("未在电脑上找到 {} 的安装路径", info.display_name),
        ));
    };

    if !info.process_running {
        let target_clone = target.clone();
        tokio::task::spawn_blocking(move || spawn_detached_target(&target_clone))
            .await
            .map_err(|e| (500, e.to_string()))?
            .map_err(|e| (500, e))?;
    }

    Ok(format!("正在启动 {}，请稍候几秒自动接入...", info.display_name))
}
