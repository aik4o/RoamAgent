//! Resolve supported CLI entry points without invoking a shell or trusting project-local launchers.
use crate::connections::{find, AGY};
use std::path::PathBuf;
use tokio::process::Command;

pub const CC: &str = "claude-code";
pub const PI: &str = "pi";
pub const OC: &str = "opencode";
pub const CURSOR: &str = "cursor";
pub const ADDED: [&str; 4] = [CC, OC, CURSOR, PI];

pub fn label(id: &str) -> &'static str {
    match id {
        CC => "Claude Code",
        PI => "Pi",
        OC => "OpenCode",
        CURSOR => "Cursor CLI",
        AGY => "Antigravity CLI (agy)",
        _ => "Agent",
    }
}

#[derive(Clone)]
pub struct Program {
    pub id: &'static str,
    exe: PathBuf,
    script: Option<PathBuf>,
}
impl Program {
    pub fn command(&self) -> Command {
        let mut c = Command::new(&self.exe);
        if let Some(script) = &self.script {
            c.arg(script);
        }
        // With a launcher-injected HTTPS proxy, OpenCode can stop answering
        // local ACP requests. Keep any proxy explicitly set by the CLI user.
        #[cfg(windows)]
        if self.id == OC && std::env::var("ROAM_HUB_ADDED_HTTPS_PROXY").as_deref() == Ok("1") {
            c.env_remove("HTTPS_PROXY");
        }
        c.kill_on_drop(true);
        #[cfg(windows)]
        c.creation_flags(0x08000000);
        c
    }
    pub fn resolve(id: &str) -> Result<Self, String> {
        let id = ADDED
            .into_iter()
            .chain([AGY])
            .find(|v| *v == id)
            .ok_or("未知 Agent")?;
        let (exe, script) =
            locate(id).ok_or_else(|| format!("未找到 {} 命令，请先在电脑上安装", label(id)))?;
        Ok(Self { id, exe, script })
    }
}
fn locate(id: &str) -> Option<(PathBuf, Option<PathBuf>)> {
    if id == AGY {
        return Some((crate::connections::agy_path()?, None));
    }
    let name = match id {
        CC => "claude",
        CURSOR => "cursor-agent",
        PI => "pi",
        OC => "opencode",
        _ => return None,
    };
    if !cfg!(windows) {
        return Some((find(name)?, None));
    }
    if id == CC {
        let native = PathBuf::from(std::env::var_os("USERPROFILE")?).join(".local/bin/claude.exe");
        if native.is_file() {
            return Some((native, None));
        }
    }
    if let Some(exe) = find(&format!("{name}.exe")) {
        return Some((exe, None));
    }
    if id == CURSOR {
        let versions =
            PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("cursor-agent/versions");
        let ver = std::fs::read_dir(versions)
            .ok()?
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.file_name().and_then(|s| s.to_str()).is_some_and(|v| {
                    v.starts_with("20") && !v.contains("previous") && !v.contains("staged")
                }) && p.join("node.exe").is_file()
                    && p.join("index.js").is_file()
            })
            .max()?;
        return Some((ver.join("node.exe"), Some(ver.join("index.js"))));
    }
    let modules = find(&format!("{name}.cmd"))?.with_file_name("node_modules");
    if id == OC {
        let native = modules.join("opencode-ai/bin/opencode.exe");
        if native.is_file() {
            return Some((native, None));
        }
    }
    let scripts: &[&str] = match id {
        PI => &[
            "@earendil-works/pi-coding-agent/dist/bundle/cli.js",
            "@earendil-works/pi-coding-agent/dist/cli.js",
            "@mariozechner/pi-coding-agent/dist/cli.js",
        ],
        CC => &["@anthropic-ai/claude-code/cli.js"],
        OC => &["opencode-ai/bin/opencode"],
        _ => return None,
    };
    let entry = scripts
        .iter()
        .map(|s| modules.join(s))
        .find(|p| p.is_file())?;
    Some((find("node.exe")?, Some(entry)))
}
