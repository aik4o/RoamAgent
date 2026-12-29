use std::env;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use bridge_hub::antigravity_adapter::AntigravityConfig;
use bridge_hub::tunnel::spawn_managed_tunnel;
use bridge_hub::{start_hub, HubConfig};

struct CliOptions {
    hub: HubConfig,
    print_qr: bool,
    enable_codex: bool,
    enable_antigravity: bool,
    antigravity_ls_address: Option<String>,
    antigravity_csrf_token: Option<String>,
}

fn default_auth_path() -> Option<PathBuf> {
    let home = env::var_os("USERPROFILE").or_else(|| env::var_os("HOME"))?;
    Some(PathBuf::from(home).join(".agent-bridge").join("devices.json"))
}

fn default_tunnel_config_path() -> Option<PathBuf> {
    let home = env::var_os("USERPROFILE").or_else(|| env::var_os("HOME"))?;
    Some(PathBuf::from(home).join(".agent-bridge").join("tunnel.json"))
}

fn parse_args(args: impl Iterator<Item = String>) -> CliOptions {
    let mut cfg = HubConfig {
        auth_store_path: default_auth_path(),
        tunnel_config_path: default_tunnel_config_path(),
        disable_tunnel: env::var("AGENT_BRIDGE_NO_TUNNEL").is_ok(),
        tunnel_subdomain: env::var("AGENT_BRIDGE_TUNNEL_SUBDOMAIN")
            .ok()
            .filter(|s| !s.trim().is_empty()),
        ..HubConfig::default()
    };
    let mut print_qr = true;
    let mut enable_codex = true;
    let mut enable_antigravity = true;
    let mut antigravity_ls_address = None;
    let mut antigravity_csrf_token = None;

    let mut args = args;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--host-name" => {
                // A second profile on this PC must not replace the saved phone
                // pairing of the default host when their token stores differ.
                let name = args.next().unwrap_or_default();
                let name = name.trim();
                if name.is_empty() || name.starts_with('-') || name.chars().count() > 64
                    || name.chars().any(char::is_control)
                {
                    eprintln!("--host-name 需要 1 到 64 个有效字符");
                    std::process::exit(2);
                }
                cfg.host_name = Some(name.to_owned());
            }
            "--host" => {
                if let Some(v) = args.next() {
                    cfg.host = v;
                }
            }
            "--port" => {
                if let Some(v) = args.next() {
                    if let Ok(p) = v.parse::<u16>() {
                        cfg.port = p;
                    }
                }
            }
            "--public-url" => {
                cfg.public_url = args.next();
            }
            "--no-qr" => {
                print_qr = false;
            }
            "--no-tunnel" => {
                cfg.disable_tunnel = true;
            }
            "--tunnel-subdomain" => {
                cfg.tunnel_subdomain = args.next();
            }
            "--no-codex" => {
                enable_codex = false;
            }
            "--no-antigravity" => {
                enable_antigravity = false;
            }
            "--antigravity-ls-address" => {
                antigravity_ls_address = args.next();
            }
            "--antigravity-csrf-token" => {
                antigravity_csrf_token = args.next();
            }
            _ => {}
        }
    }
    CliOptions {
        hub: cfg,
        print_qr,
        enable_codex,
        enable_antigravity,
        antigravity_ls_address,
        antigravity_csrf_token,
    }
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "bridge_hub=info".into()),
        )
        .init();

    let opts = parse_args(env::args().skip(1));
    let hub = match start_hub(opts.hub).await {
        Ok(h) => h,
        Err(err) => {
            eprintln!("Failed to start AgentBridge Rust Hub: {err}");
            std::process::exit(1);
        }
    };

    let ag = AntigravityConfig::from_env_and_args(
        opts.antigravity_ls_address, opts.antigravity_csrf_token,
    );
    bridge_hub::connections::start(&hub.bus(), opts.enable_codex, opts.enable_antigravity, ag).await;

    // Pre-warm local voice ASR worker immediately on Hub startup (zero cold start on first tap)
    hub.state.voice.prewarm();

    spawn_managed_tunnel(
        Arc::clone(&hub.state.tunnel),
        Arc::clone(&hub.state.public_url),
        hub.bus(),
        hub.state.auth.relay_secret(),
    );
    if hub.state.tunnel.get_config().await.provider != "direct_only" {
        // Wait briefly so initial pairing QR already contains the wireless HTTPS URL
        for _ in 0..16 {
            if hub.state.public_url.read().await.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
    }

    let payload = hub.pairing_payload();
    let ts_ep = bridge_hub::network::detect_tailscale_endpoint(hub.addr.port());
    println!();
    println!("============================================================");
    println!("  AgentBridge Rust Hub 已启动");
    println!("  电脑扫码配对页:  http://127.0.0.1:{}/pair", hub.addr.port());
    println!("  本地适配器总线:  ws://127.0.0.1:{}/ws/v1/adapter", hub.addr.port());
    match ts_ep {
        Some(ts) => println!("  Tailscale 外网:  {ts} (已就绪，外网 4G/5G 可直连)"),
        None => println!("  Tailscale 外网:  未检测到（安装并登录 Tailscale 后自动解锁外网直连）"),
    }
    println!("  手机候选地址:    {}", payload.endpoints.join(", "));
    println!("============================================================");
    if opts.print_qr {
        println!("{}", hub.terminal_qr());
    }

    let _ = tokio::signal::ctrl_c().await;
    println!("\n正在关闭 AgentBridge Rust Hub...");
    hub.shutdown().await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn isolated_profile_can_use_a_distinct_pairing_name() {
        assert!(parse_args(std::iter::empty()).hub.host_name.is_none());
        let args = ["--host-name", "  QA  ", "--port", "20109"];
        let cfg = parse_args(args.into_iter().map(String::from)).hub;
        assert_eq!(cfg.host_name.as_deref(), Some("QA"));
        assert_eq!(cfg.port, 20109);
    }
}
