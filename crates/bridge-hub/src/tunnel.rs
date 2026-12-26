use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;
use tokio::sync::{Notify, RwLock};

use crate::adapter_bus::HubBus;
use crate::network::{detect_tailscale_endpoint, discover_endpoints};
use crate::rendezvous::publish_endpoints;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x08000000;

fn default_provider_id() -> String {
    "auto".to_string()
}

fn default_ssh_port() -> u16 {
    22
}

fn default_remote_port() -> u16 {
    19528
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TunnelConfig {
    #[serde(default = "default_provider_id")]
    pub provider: String,
    #[serde(default)]
    pub custom_subdomain: String,
    #[serde(default)]
    pub token: String,
    #[serde(default)]
    pub custom_domain: String,
    #[serde(default)]
    pub public_url: String,
    #[serde(default)]
    pub ssh_host: String,
    #[serde(default = "default_ssh_port")]
    pub ssh_port: u16,
    #[serde(default = "default_remote_port")]
    pub remote_port: u16,
}

impl Default for TunnelConfig {
    fn default() -> Self {
        Self {
            provider: default_provider_id(),
            custom_subdomain: String::new(),
            token: String::new(),
            custom_domain: String::new(),
            public_url: String::new(),
            ssh_host: String::new(),
            ssh_port: default_ssh_port(),
            remote_port: default_remote_port(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TunnelRuntimeStatus {
    pub state: String,
    pub active_provider: String,
    pub current_url: Option<String>,
    pub last_error: Option<String>,
}

impl Default for TunnelRuntimeStatus {
    fn default() -> Self {
        Self {
            state: "connecting".into(),
            active_provider: "auto".into(),
            current_url: None,
            last_error: None,
        }
    }
}

pub struct TunnelController {
    config_path: Option<PathBuf>,
    config: RwLock<TunnelConfig>,
    status: RwLock<TunnelRuntimeStatus>,
    reload_notify: Notify,
    local_port: u16,
    tunnel_port: u16,
}

const VALID_PROVIDERS: &[&str] = &[
    "auto",
    "serveo_443",
    "pinggy_443",
    "serveo_22",
    "cloudflare_quick",
    "cloudflare_token",
    "ngrok",
    "localhost_run",
    "bore",
    "custom_ssh",
    "custom_url",
    "direct_only",
];

fn validate_safe_arg(val: &str, label: &str) -> Result<(), String> {
    if val.is_empty() {
        return Ok(());
    }
    if val.starts_with('-') {
        return Err(format!("{label} 不能以 '-' 开头"));
    }
    if val.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err(format!("{label} 不能包含空白或控制字符"));
    }
    Ok(())
}

fn validate_tunnel_config(mut cfg: TunnelConfig) -> Result<TunnelConfig, String> {
    cfg.provider = cfg.provider.trim().to_ascii_lowercase();
    cfg.custom_subdomain = cfg.custom_subdomain.trim().to_string();
    cfg.token = cfg.token.trim().to_string();
    cfg.custom_domain = cfg.custom_domain.trim().to_string();
    cfg.public_url = cfg.public_url.trim().trim_end_matches('/').to_string();
    cfg.ssh_host = cfg.ssh_host.trim().to_string();
    if cfg.ssh_port == 0 {
        cfg.ssh_port = 22;
    }
    if cfg.remote_port == 0 {
        cfg.remote_port = 19528;
    }

    if !VALID_PROVIDERS.contains(&cfg.provider.as_str()) {
        return Err(format!("不支持的穿透线路类型: {}", cfg.provider));
    }

    if !cfg.custom_subdomain.is_empty() {
        if cfg.custom_subdomain.len() > 63
            || cfg.custom_subdomain.starts_with('-')
            || !cfg
                .custom_subdomain
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-')
        {
            return Err("子域名仅允许字母、数字与短横线，且不能以 '-' 开头".into());
        }
    }
    validate_safe_arg(&cfg.token, "Token / 密钥")?;
    validate_safe_arg(&cfg.custom_domain, "自定义域名")?;
    if !cfg.ssh_host.is_empty() {
        validate_safe_arg(&cfg.ssh_host, "服务器地址")?;
        if !cfg
            .ssh_host
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '@' | ':'))
        {
            return Err("服务器地址包含非法字符".into());
        }
    }
    if !cfg.public_url.is_empty() {
        validate_safe_arg(&cfg.public_url, "公网地址")?;
        if !(cfg.public_url.starts_with("https://") || cfg.public_url.starts_with("http://")) {
            return Err("公网地址必须以 https:// 或 http:// 开头".into());
        }
    }

    match cfg.provider.as_str() {
        "cloudflare_token" => {
            if cfg.token.is_empty() {
                return Err("Cloudflare Named Tunnel 需要填写 Tunnel Token".into());
            }
            if cfg.public_url.is_empty() {
                return Err("Cloudflare Named Tunnel 需要填写已绑定的公网 HTTPS 地址".into());
            }
        }
        "custom_ssh" => {
            if cfg.ssh_host.is_empty() {
                return Err("自建 SSH 隧道需要填写 VPS 地址（如 user@vps.example.com）".into());
            }
            if cfg.public_url.is_empty() {
                return Err("自建 SSH 隧道需要填写外部访问公网地址（如 https://bridge.example.com）".into());
            }
        }
        "custom_url" => {
            if cfg.public_url.is_empty() {
                return Err("自定义公网地址模式需要填写公网访问 URL".into());
            }
        }
        _ => {}
    }

    Ok(cfg)
}

fn binary_exists(name: &str) -> bool {
    let candidates: Vec<String> = if cfg!(windows) {
        vec![format!("{name}.exe"), name.to_string()]
    } else {
        vec![name.to_string()]
    };
    if let Some(path_var) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path_var) {
            for c in &candidates {
                if dir.join(c).is_file() {
                    return true;
                }
            }
        }
    }
    #[cfg(windows)]
    {
        if name == "ssh"
            && Path::new(r"C:\Windows\System32\OpenSSH\ssh.exe").is_file()
        {
            return true;
        }
        if let Some(home) = std::env::var_os("USERPROFILE") {
            let h = PathBuf::from(home);
            for extra in [
                h.join(".cargo").join("bin"),
                h.join("scoop").join("shims"),
            ] {
                for c in &candidates {
                    if extra.join(c).is_file() {
                        return true;
                    }
                }
            }
        }
    }
    false
}

impl TunnelController {
    pub fn new(
        config_path: Option<PathBuf>,
        local_port: u16,
        tunnel_port: u16,
        cli_public_url: Option<String>,
        cli_subdomain: Option<String>,
        disable_tunnel: bool,
    ) -> Self {
        let mut cfg = config_path
            .as_deref()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|raw| serde_json::from_str::<TunnelConfig>(&raw).ok())
            .and_then(|c| validate_tunnel_config(c).ok())
            .unwrap_or_default();

        if let Some(sub) = cli_subdomain.filter(|s| !s.trim().is_empty()) {
            if cfg.custom_subdomain.is_empty() {
                cfg.custom_subdomain = sub.trim().to_string();
            }
        }
        if let Some(url) = cli_public_url.filter(|s| !s.trim().is_empty()) {
            cfg.provider = "custom_url".into();
            cfg.public_url = url.trim().trim_end_matches('/').to_string();
        } else if disable_tunnel {
            cfg.provider = "direct_only".into();
        }

        let initial_status = TunnelRuntimeStatus {
            state: if cfg.provider == "direct_only" {
                "disabled".into()
            } else {
                "connecting".into()
            },
            active_provider: cfg.provider.clone(),
            current_url: if cfg.provider == "custom_url" && !cfg.public_url.is_empty() {
                Some(cfg.public_url.clone())
            } else {
                None
            },
            last_error: None,
        };

        Self {
            config_path,
            config: RwLock::new(cfg),
            status: RwLock::new(initial_status),
            reload_notify: Notify::new(),
            local_port,
            tunnel_port,
        }
    }

    pub async fn get_config(&self) -> TunnelConfig {
        self.config.read().await.clone()
    }

    pub async fn set_status(
        &self,
        state: &str,
        active_provider: &str,
        current_url: Option<String>,
        last_error: Option<String>,
    ) {
        let mut s = self.status.write().await;
        s.state = state.to_string();
        s.active_provider = active_provider.to_string();
        s.current_url = current_url;
        s.last_error = last_error;
    }

    pub async fn update_config(&self, next: TunnelConfig) -> Result<TunnelConfig, String> {
        let validated = validate_tunnel_config(next)?;
        if let Some(ref path) = self.config_path {
            if let Some(parent) = path.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            let raw = serde_json::to_string_pretty(&validated)
                .map_err(|e| format!("序列化线路配置失败: {e}"))?;
            std::fs::write(path, raw).map_err(|e| format!("保存线路配置失败: {e}"))?;
        }
        {
            let mut guard = self.config.write().await;
            *guard = validated.clone();
        }
        {
            let mut st = self.status.write().await;
            st.state = if validated.provider == "direct_only" {
                "disabled".into()
            } else {
                "connecting".into()
            };
            st.active_provider = validated.provider.clone();
            st.last_error = None;
        }
        self.reload_notify.notify_one();
        Ok(validated)
    }

    pub async fn info_json(&self, live_public_url: Option<String>) -> Value {
        let cfg = self.config.read().await.clone();
        let mut st = self.status.read().await.clone();
        if st.current_url.is_none() {
            st.current_url = live_public_url;
        }
        let has_ssh = binary_exists("ssh");
        let has_cloudflared = binary_exists("cloudflared");
        let has_ngrok = binary_exists("ngrok");
        let has_bore = binary_exists("bore");
        let tailscale_ep = detect_tailscale_endpoint(self.local_port);
        let has_tailscale = tailscale_ep.is_some();

        let providers = json!([
            {
                "id": "auto",
                "name": "自动优选（推荐）",
                "category": "auto",
                "badge": "免费免注册",
                "summary": "自动在 Serveo 443、Pinggy 443、Serveo 22 间优选与故障秒切。",
                "requirements": "无额外要求（使用 Windows 自带 OpenSSH，兼容 Clash 等代理）。",
                "available": has_ssh,
                "fields": ["customSubdomain"]
            },
            {
                "id": "serveo_443",
                "name": "Serveo (443 端口)",
                "category": "free",
                "badge": "免费免注册",
                "summary": "免费 SSH 反向隧道，走 443 端口穿透防火墙，连接较持久。",
                "requirements": "无需注册，依赖系统 OpenSSH；可选填写自定义子域名。",
                "available": has_ssh,
                "fields": ["customSubdomain"]
            },
            {
                "id": "pinggy_443",
                "name": "Pinggy (443 端口)",
                "category": "free",
                "badge": "免费 / 可选 Token",
                "summary": "商业级 SSH 隧道，443 端口速度快、稳定性高。",
                "requirements": "免注册可用（免费版每 60 分钟自动续连换域名）；填写 Pinggy Token 可解除时长限制。",
                "available": has_ssh,
                "fields": ["token"]
            },
            {
                "id": "serveo_22",
                "name": "Serveo (22 端口)",
                "category": "free",
                "badge": "免费免注册",
                "summary": "Serveo 标准 22 端口线路，适合未封禁 22 端口的直连网络。",
                "requirements": "需要本地网络允许访问外网 22 端口（部分代理节点会拦截 22 端口）。",
                "available": has_ssh,
                "fields": ["customSubdomain"]
            },
            {
                "id": "cloudflare_quick",
                "name": "Cloudflare Quick Tunnel",
                "category": "free_cli",
                "badge": "免费 · 需 cloudflared",
                "summary": "Cloudflare 全球边缘节点（*.trycloudflare.com），无固定时长限制。",
                "requirements": "需在电脑安装 cloudflared（winget install Cloudflare.cloudflared），且网络可直连 trycloudflare。",
                "available": has_cloudflared,
                "fields": []
            },
            {
                "id": "cloudflare_token",
                "name": "Cloudflare 自有域名 Tunnel",
                "category": "account",
                "badge": "免费 · 需 CF 账号域名",
                "summary": "绑定你自己的域名走 Cloudflare Zero Trust 固定隧道，不换地址。",
                "requirements": "需安装 cloudflared，并在 CF Zero Trust 后台配置指向 http://127.0.0.1:19528 的公网域名与 Tunnel Token。",
                "available": has_cloudflared,
                "fields": ["token", "publicUrl"]
            },
            {
                "id": "ngrok",
                "name": "ngrok",
                "category": "account",
                "badge": "免费额度 · 需注册",
                "summary": "老牌稳定穿透服务，免费账号赠送 1 个永久固定域名。",
                "requirements": "需安装 ngrok 并注册获取 authtoken（可填下方 Token 或提前执行 ngrok config add-authtoken）。",
                "available": has_ngrok,
                "fields": ["token", "customDomain"]
            },
            {
                "id": "localhost_run",
                "name": "localhost.run (SSH)",
                "category": "free",
                "badge": "免费免注册 · 备用",
                "summary": "免注册 SSH 隧道（*.lhr.life），可作为应急备用线路。",
                "requirements": "无需注册；免费档带宽限速较明显，首次同步大列表较慢。",
                "available": has_ssh,
                "fields": []
            },
            {
                "id": "bore",
                "name": "bore.pub (开源极简中转)",
                "category": "free_cli",
                "badge": "开源 · 需 bore CLI",
                "summary": "Rust 编写的极简 TCP 穿透，支持公共 bore.pub 或自建 bore 服务端。",
                "requirements": "需安装 bore（cargo install bore-cli）；配合 AgentBridge E2EE v2 全程端到端加密。",
                "available": has_bore,
                "fields": ["sshHost", "token"]
            },
            {
                "id": "custom_ssh",
                "name": "自建 SSH 反向隧道 (VPS)",
                "category": "custom",
                "badge": "自建 · 高隐私",
                "summary": "流量仅经过你自己的云服务器（VPS），完全不经任何第三方免费中转。",
                "requirements": "需自有公网 VPS 并配置 SSH 免密登录，在 VPS 用 Nginx/Caddy 将远程端口反代到 HTTPS。",
                "available": has_ssh,
                "fields": ["sshHost", "sshPort", "remotePort", "publicUrl"]
            },
            {
                "id": "custom_url",
                "name": "自定义公网地址 (FRP / Caddy / 域名)",
                "category": "custom",
                "badge": "外部穿透 · 自由掌控",
                "summary": "关闭内置隧道，直接使用你自行搭建的 FRP、DDNS 或反向代理公网地址。",
                "requirements": "请将外部穿透指向电脑的 E2EE 专用隔离端口 127.0.0.1:19528，并在下方填入公网 URL。",
                "available": true,
                "fields": ["publicUrl"]
            },
            {
                "id": "direct_only",
                "name": "仅直连模式（局域网 / Tailscale）",
                "category": "direct",
                "badge": "零公网中转 · 最高隐私",
                "summary": "彻底关闭公网穿透进程，仅允许同局域网 Wi-Fi 或 Tailscale/ZeroTier 虚拟局域网直连。",
                "requirements": "需同一局域网，或电脑与手机均开启 Tailscale / WireGuard（注意 Android 上与 Clash VPN 互斥）。",
                "available": true,
                "fields": []
            }
        ]);

        json!({
            "config": cfg,
            "status": st,
            "tunnelPort": self.tunnel_port,
            "localPort": self.local_port,
            "tailscaleEndpoint": tailscale_ep,
            "environment": {
                "ssh": has_ssh,
                "cloudflared": has_cloudflared,
                "ngrok": has_ngrok,
                "bore": has_bore,
                "tailscale": has_tailscale,
            },
            "providers": providers,
        })
    }
}

fn extract_tunnel_url(line: &str, provider: &str, bore_host: &str) -> Option<String> {
    if provider == "bore" {
        if let Some(pos) = line.find("listening at ") {
            let rest = line[pos + "listening at ".len()..].trim();
            let host_port = rest
                .split_whitespace()
                .next()
                .unwrap_or("")
                .trim_matches(|c: char| matches!(c, '"' | '\'' | ',' | ';'));
            if host_port.contains(':') {
                let target = if host_port.starts_with(':') {
                    format!("{bore_host}{host_port}")
                } else {
                    host_port.to_string()
                };
                return Some(format!("http://{target}"));
            }
        }
        return None;
    }

    if provider == "ngrok" {
        for token in line.split_whitespace() {
            if let Some(raw) = token.strip_prefix("url=") {
                let cleaned = raw
                    .trim_matches(|c: char| matches!(c, '"' | '\'' | ',' | ';'))
                    .trim_end_matches('/');
                if cleaned.starts_with("https://") {
                    return Some(cleaned.to_string());
                }
            }
        }
    }

    for token in line.split_whitespace() {
        let cleaned = token
            .trim_matches(|c: char| matches!(c, '"' | '\'' | ',' | ';' | ')' | '(' | '[' | ']'))
            .trim_end_matches('/');
        if !cleaned.starts_with("https://") {
            continue;
        }
        let host = cleaned
            .trim_start_matches("https://")
            .split('/')
            .next()
            .unwrap_or("");
        if host.is_empty() {
            continue;
        }
        let matched = match provider {
            "serveo_443" | "serveo_22" => {
                (host.ends_with(".serveousercontent.com") || host.ends_with(".serveo.net"))
                    && host != "console.serveo.net"
                    && host != "serveo.net"
            }
            "pinggy_443" => {
                (host.ends_with(".free.pinggy.link")
                    || host.ends_with(".free.pinggy.net")
                    || host.ends_with(".pinggy-free.link")
                    || host.ends_with(".a.pinggy.link")
                    || host.ends_with(".pinggy.link"))
                    && host != "dashboard.pinggy.io"
                    && host != "pinggy.io"
            }
            "cloudflare_quick" => host.ends_with(".trycloudflare.com"),
            "localhost_run" => {
                (host.ends_with(".lhr.life") || host.ends_with(".localhost.run"))
                    && host != "admin.localhost.run"
                    && host != "localhost.run"
            }
            "ngrok" => {
                host.ends_with(".ngrok-free.app")
                    || host.ends_with(".ngrok-free.dev")
                    || host.ends_with(".ngrok.io")
                    || host.ends_with(".ngrok.app")
            }
            _ => false,
        };
        if matched {
            return Some(format!("https://{host}"));
        }
    }
    None
}

async fn verify_tunnel_health(http: &Client, url: &str) -> bool {
    let health_url = format!("{}/api/v1/health", url.trim_end_matches('/'));
    let Ok(res) = http
        .get(&health_url)
        .header("X-Pinggy-No-Screen", "true")
        .header("ngrok-skip-browser-warning", "true")
        .timeout(Duration::from_secs(8))
        .send()
        .await
    else {
        return false;
    };
    if !res.status().is_success() {
        return false;
    }
    match res.json::<Value>().await {
        Ok(v) => v.get("ok").and_then(|x| x.as_bool()) == Some(true),
        Err(_) => false,
    }
}

async fn announce_endpoints(
    http: &Client,
    local_port: u16,
    url: Option<&str>,
    relay_secret: &str,
    public_url: &Arc<RwLock<Option<String>>>,
    bus: &Arc<HubBus>,
) {
    {
        let mut guard = public_url.write().await;
        *guard = url.map(|u| u.to_string());
    }
    let endpoints = discover_endpoints(local_port, url);
    bus.broadcast_global(&json!({
        "type": "hello",
        "hostName": bus.host_name(),
        "protocolVersion": 2,
        "endpoints": endpoints,
        "relaySecret": relay_secret,
    }))
    .await;

    if let Err(err) = publish_endpoints(http, relay_secret, bus.host_name(), &endpoints).await {
        tracing::warn!("Rendezvous publish warning: {err}");
    }
}

enum RunOutcome {
    ReloadRequested,
    Failed(String),
}

fn build_provider_command(
    provider: &str,
    cfg: &TunnelConfig,
    tunnel_port: u16,
) -> Result<(Command, Option<String>), String> {
    let null_hosts = if cfg!(windows) { "NUL" } else { "/dev/null" };

    match provider {
        "serveo_443" | "serveo_22" | "pinggy_443" | "localhost_run" | "custom_ssh" => {
            let mut cmd = Command::new("ssh");
            cmd.arg("-T")
                .arg("-o")
                .arg("StrictHostKeyChecking=no")
                .arg("-o")
                .arg(format!("UserKnownHostsFile={null_hosts}"))
                .arg("-o")
                .arg("ExitOnForwardFailure=yes")
                .arg("-o")
                .arg("ServerAliveInterval=20")
                .arg("-o")
                .arg("ServerAliveCountMax=3")
                .arg("-o")
                .arg("ConnectTimeout=10");

            let mut fixed_url = None;
            match provider {
                "serveo_443" => {
                    cmd.arg("-p").arg("443");
                    if !cfg.custom_subdomain.is_empty() {
                        cmd.arg("-R")
                            .arg(format!("{}:80:127.0.0.1:{tunnel_port}", cfg.custom_subdomain));
                    } else {
                        cmd.arg("-R").arg(format!("80:127.0.0.1:{tunnel_port}"));
                    }
                    cmd.arg("serveo.net");
                }
                "serveo_22" => {
                    if !cfg.custom_subdomain.is_empty() {
                        cmd.arg("-R")
                            .arg(format!("{}:80:127.0.0.1:{tunnel_port}", cfg.custom_subdomain));
                    } else {
                        cmd.arg("-R").arg(format!("80:127.0.0.1:{tunnel_port}"));
                    }
                    cmd.arg("serveo.net");
                }
                "pinggy_443" => {
                    cmd.arg("-p")
                        .arg("443")
                        .arg(format!("-R0:127.0.0.1:{tunnel_port}"));
                    if !cfg.token.is_empty() {
                        cmd.arg(format!("{}@a.pinggy.io", cfg.token));
                    } else {
                        cmd.arg("a.pinggy.io");
                    }
                }
                "localhost_run" => {
                    cmd.arg("-R")
                        .arg(format!("80:127.0.0.1:{tunnel_port}"))
                        .arg("nokey@localhost.run");
                }
                "custom_ssh" => {
                    cmd.arg("-N")
                        .arg("-p")
                        .arg(cfg.ssh_port.to_string())
                        .arg("-R")
                        .arg(format!("127.0.0.1:{}:127.0.0.1:{tunnel_port}", cfg.remote_port))
                        .arg(&cfg.ssh_host);
                    fixed_url = Some(cfg.public_url.clone());
                }
                _ => {}
            }
            Ok((cmd, fixed_url))
        }
        "cloudflare_quick" => {
            let mut cmd = Command::new("cloudflared");
            cmd.arg("tunnel")
                .arg("--no-autoupdate")
                .arg("--url")
                .arg(format!("http://127.0.0.1:{tunnel_port}"));
            Ok((cmd, None))
        }
        "cloudflare_token" => {
            let mut cmd = Command::new("cloudflared");
            cmd.arg("tunnel")
                .arg("--no-autoupdate")
                .arg("run")
                .arg("--token")
                .arg(&cfg.token);
            Ok((cmd, Some(cfg.public_url.clone())))
        }
        "ngrok" => {
            let mut cmd = Command::new("ngrok");
            cmd.arg("http")
                .arg(format!("127.0.0.1:{tunnel_port}"))
                .arg("--log=stdout")
                .arg("--log-format=logfmt");
            if !cfg.token.is_empty() {
                cmd.arg("--authtoken").arg(&cfg.token);
            }
            if !cfg.custom_domain.is_empty() {
                cmd.arg("--url").arg(&cfg.custom_domain);
            }
            Ok((cmd, None))
        }
        "bore" => {
            let host = if cfg.ssh_host.is_empty() {
                "bore.pub".to_string()
            } else {
                cfg.ssh_host.clone()
            };
            let mut cmd = Command::new("bore");
            cmd.arg("local")
                .arg(tunnel_port.to_string())
                .arg("--to")
                .arg(&host);
            if !cfg.token.is_empty() {
                cmd.arg("--secret").arg(&cfg.token);
            }
            Ok((cmd, None))
        }
        other => Err(format!("未知隧道提供方: {other}")),
    }
}

async fn run_provider_once(
    http: &Client,
    provider: &str,
    cfg: &TunnelConfig,
    controller: &Arc<TunnelController>,
    relay_secret: &str,
    public_url: &Arc<RwLock<Option<String>>>,
    bus: &Arc<HubBus>,
) -> RunOutcome {
    controller
        .set_status("connecting", provider, None, None)
        .await;

    let (mut cmd, fixed_url) = match build_provider_command(provider, cfg, controller.tunnel_port) {
        Ok(v) => v,
        Err(e) => return RunOutcome::Failed(e),
    };

    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    #[cfg(windows)]
    {
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            return RunOutcome::Failed(format!("无法启动 {provider} 进程（请确认已安装对应程序）: {e}"));
        }
    };

    let stdout = match child.stdout.take() {
        Some(s) => s,
        None => return RunOutcome::Failed("无法读取隧道进程 stdout".into()),
    };
    let stderr = match child.stderr.take() {
        Some(s) => s,
        None => return RunOutcome::Failed("无法读取隧道进程 stderr".into()),
    };

    let (line_tx, mut line_rx) = tokio::sync::mpsc::unbounded_channel::<String>();

    let tx_out = line_tx.clone();
    tokio::spawn(async move {
        let mut lines = BufReader::new(stdout).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let _ = tx_out.send(line);
        }
    });

    let tx_err = line_tx;
    tokio::spawn(async move {
        let mut lines = BufReader::new(stderr).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let _ = tx_err.send(line);
        }
    });

    let bore_host = if cfg.ssh_host.is_empty() {
        "bore.pub".to_string()
    } else {
        cfg.ssh_host.clone()
    };

    let mut assigned_url: Option<String> = None;
    let mut fixed_probe_tick = tokio::time::interval(Duration::from_secs(2));
    fixed_probe_tick.tick().await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    let mut health_tick = tokio::time::interval(Duration::from_secs(60));
    health_tick.tick().await;
    let mut publish_tick = tokio::time::interval(Duration::from_secs(20 * 60));
    publish_tick.tick().await;
    let mut consecutive_health_failures: u32 = 0;
    let mut last_log_hint: Option<String> = None;

    loop {
        tokio::select! {
            _ = controller.reload_notify.notified() => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return RunOutcome::ReloadRequested;
            }
            maybe_line = line_rx.recv() => {
                let Some(line) = maybe_line else {
                    break;
                };
                let trimmed = line.trim();
                if !trimmed.is_empty() && trimmed.len() <= 200 {
                    last_log_hint = Some(trimmed.to_string());
                }
                if fixed_url.is_none() {
                    if let Some(url) = extract_tunnel_url(&line, provider, &bore_host) {
                        if assigned_url.as_deref() != Some(url.as_str()) {
                            tokio::time::sleep(Duration::from_secs(1)).await;
                            if verify_tunnel_health(http, &url).await {
                                assigned_url = Some(url.clone());
                                consecutive_health_failures = 0;
                                tracing::info!("Wireless tunnel verified ({provider}): {url}");
                                controller
                                    .set_status("connected", provider, Some(url.clone()), None)
                                    .await;
                                announce_endpoints(
                                    http,
                                    controller.local_port,
                                    Some(&url),
                                    relay_secret,
                                    public_url,
                                    bus,
                                )
                                .await;
                            } else {
                                tracing::warn!("Tunnel URL failed self-health check ({provider}): {url}");
                            }
                        }
                    }
                }
            }
            _ = fixed_probe_tick.tick(), if fixed_url.is_some() && assigned_url.is_none() => {
                if let Some(ref url) = fixed_url {
                    if verify_tunnel_health(http, url).await {
                        assigned_url = Some(url.clone());
                        consecutive_health_failures = 0;
                        tracing::info!("Fixed-URL tunnel verified ({provider}): {url}");
                        controller
                            .set_status("connected", provider, Some(url.clone()), None)
                            .await;
                        announce_endpoints(
                            http,
                            controller.local_port,
                            Some(url),
                            relay_secret,
                            public_url,
                            bus,
                        )
                        .await;
                    }
                }
            }
            _ = tokio::time::sleep_until(deadline), if assigned_url.is_none() => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                let detail = last_log_hint
                    .map(|h| format!(" ({h})"))
                    .unwrap_or_default();
                return RunOutcome::Failed(format!("{provider} 隧道建立超时{detail}"));
            }
            _ = health_tick.tick(), if assigned_url.is_some() => {
                if let Some(ref url) = assigned_url {
                    if verify_tunnel_health(http, url).await {
                        consecutive_health_failures = 0;
                    } else {
                        consecutive_health_failures += 1;
                        tracing::warn!(
                            "Tunnel health check failed ({}/{}) for {}",
                            consecutive_health_failures, 2, url
                        );
                        if consecutive_health_failures >= 2 {
                            let _ = child.kill().await;
                            let _ = child.wait().await;
                            return RunOutcome::Failed(format!("{provider} 隧道健康检查连续失败，正在重建"));
                        }
                    }
                }
            }
            _ = publish_tick.tick(), if assigned_url.is_some() => {
                if let Some(ref url) = assigned_url {
                    let endpoints = discover_endpoints(controller.local_port, Some(url.as_str()));
                    if let Err(err) = publish_endpoints(http, relay_secret, bus.host_name(), &endpoints).await {
                        tracing::warn!("Periodic rendezvous refresh warning: {err}");
                    }
                }
            }
            status = child.wait() => {
                let detail = last_log_hint
                    .map(|h| format!(" · {h}"))
                    .unwrap_or_default();
                let msg = match status {
                    Ok(s) => format!("{provider} 隧道断开 ({s}){detail}"),
                    Err(e) => format!("{provider} 隧道异常退出: {e}"),
                };
                return RunOutcome::Failed(msg);
            }
        }
    }

    let _ = child.wait().await;
    RunOutcome::Failed(format!("{provider} 隧道已结束"))
}

/// Spawn the managed background tunnel supervisor supporting dynamic provider switching,
/// persistence (`tunnel.json`), custom/self-hosted routes, and encrypted ntfy rendezvous.
pub fn spawn_managed_tunnel(
    controller: Arc<TunnelController>,
    public_url: Arc<RwLock<Option<String>>>,
    bus: Arc<HubBus>,
    relay_secret: String,
) {
    tokio::spawn(async move {
        let http = Client::builder()
            .user_agent("AgentBridgeHub/1.0")
            .build()
            .unwrap_or_else(|_| Client::new());
        let auto_providers = ["serveo_443", "pinggy_443", "serveo_22"];
        let mut auto_idx: usize = 0;

        loop {
            let cfg = controller.get_config().await;
            match cfg.provider.as_str() {
                "direct_only" => {
                    controller
                        .set_status("disabled", "direct_only", None, None)
                        .await;
                    announce_endpoints(
                        &http,
                        controller.local_port,
                        None,
                        &relay_secret,
                        &public_url,
                        &bus,
                    )
                    .await;
                    controller.reload_notify.notified().await;
                }
                "custom_url" => {
                    let url = cfg.public_url.clone();
                    let ok = verify_tunnel_health(&http, &url).await;
                    controller
                        .set_status(
                            if ok { "connected" } else { "error" },
                            "custom_url",
                            Some(url.clone()),
                            if ok {
                                None
                            } else {
                                Some("已配置自定义地址，但当前健康检查未通过（请确认已转发到 127.0.0.1:19528）".into())
                            },
                        )
                        .await;
                    announce_endpoints(
                        &http,
                        controller.local_port,
                        Some(&url),
                        &relay_secret,
                        &public_url,
                        &bus,
                    )
                    .await;
                    let mut refresh = tokio::time::interval(Duration::from_secs(20 * 60));
                    refresh.tick().await;
                    loop {
                        tokio::select! {
                            _ = controller.reload_notify.notified() => break,
                            _ = refresh.tick() => {
                                let ok_now = verify_tunnel_health(&http, &url).await;
                                controller
                                    .set_status(
                                        if ok_now { "connected" } else { "error" },
                                        "custom_url",
                                        Some(url.clone()),
                                        if ok_now { None } else { Some("自定义地址健康检查未通过".into()) },
                                    )
                                    .await;
                                let endpoints = discover_endpoints(controller.local_port, Some(&url));
                                let _ = publish_endpoints(&http, &relay_secret, bus.host_name(), &endpoints).await;
                            }
                        }
                    }
                }
                other => {
                    let actual_provider = if other == "auto" {
                        let p = auto_providers[auto_idx % auto_providers.len()];
                        auto_idx = auto_idx.wrapping_add(1);
                        p
                    } else {
                        other
                    };

                    match run_provider_once(
                        &http,
                        actual_provider,
                        &cfg,
                        &controller,
                        &relay_secret,
                        &public_url,
                        &bus,
                    )
                    .await
                    {
                        RunOutcome::ReloadRequested => {
                            auto_idx = 0;
                            continue;
                        }
                        RunOutcome::Failed(err) => {
                            tracing::warn!("Wireless tunnel retry ({actual_provider}): {err}");
                            controller
                                .set_status("error", actual_provider, None, Some(err))
                                .await;
                        }
                    }

                    tokio::select! {
                        _ = controller.reload_notify.notified() => {
                            auto_idx = 0;
                        }
                        _ = tokio::time::sleep(Duration::from_secs(3)) => {}
                    }
                }
            }
        }
    });
}
