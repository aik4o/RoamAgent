use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use bridge_protocol::QrPairingPayload;
use qrcode::render::svg;
use qrcode::render::unicode;
use qrcode::QrCode;

use crate::auth::PairedDeviceView;
use crate::network::{DiscoveredEndpoint, EndpointKind};

pub fn encode_pairing_uri(payload: &QrPairingPayload) -> String {
    let json = serde_json::to_string(payload).unwrap_or_default();
    let b64 = URL_SAFE_NO_PAD.encode(json.as_bytes());
    format!("agentbridge://pair?d={b64}")
}

pub fn render_terminal_qr(payload: &QrPairingPayload) -> String {
    let uri = encode_pairing_uri(payload);
    match QrCode::new(uri.as_bytes()) {
        Ok(code) => code
            .render::<unicode::Dense1x2>()
            .dark_color(unicode::Dense1x2::Light)
            .light_color(unicode::Dense1x2::Dark)
            .quiet_zone(true)
            .build(),
        Err(_) => uri,
    }
}

fn escape_html(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

pub fn render_pairing_page_html(
    payload: &QrPairingPayload,
    detailed_endpoints: &[DiscoveredEndpoint],
    devices: &[PairedDeviceView],
    active_clients: usize,
    agent_names: &[String],
) -> String {
    let uri = encode_pairing_uri(payload);
    let svg_html = QrCode::new(uri.as_bytes())
        .map(|code| {
            code.render::<svg::Color>()
                .min_dimensions(260, 260)
                .dark_color(svg::Color("#0f172a"))
                .light_color(svg::Color("#ffffff"))
                .build()
        })
        .unwrap_or_default();

    let pub_endpoint = detailed_endpoints
        .iter()
        .find(|e| e.kind == EndpointKind::Public);
    let ts_endpoint = detailed_endpoints
        .iter()
        .find(|e| e.kind == EndpointKind::Tailscale);

    let ts_banner = match (pub_endpoint, ts_endpoint) {
        (Some(pub_ep), _) => format!(
            r#"<div class="banner banner-ok"><strong>无线外网穿透已自动就绪</strong>：<code>{}</code>（手机在 4G/5G、任意 Wi-Fi、甚至开代理 VPN 下均可免数据线直连）</div>"#,
            escape_html(&pub_ep.url)
        ),
        (None, Some(ts)) => format!(
            r#"<div class="banner banner-ok"><strong>Tailscale 外网穿透已就绪</strong>：<code>{}</code>（手机在 4G/5G 下可直接安全穿透直连，无需暴露公网端口）</div>"#,
            escape_html(&ts.url)
        ),
        (None, None) => r#"<div class="banner banner-warn"><strong>无线外网隧道正在初始化</strong>（请等待 3~5 秒后刷新本页；若持续未就绪，请确认电脑联网或安装 Tailscale）。</div>"#.to_string(),
    };

    let endpoints_html = detailed_endpoints
        .iter()
        .map(|ep| {
            let tag = match ep.kind {
                EndpointKind::Tailscale => r#"<span class="tag tag-ts">Tailscale 外网</span>"#,
                EndpointKind::Public => r#"<span class="tag tag-pub">公网地址</span>"#,
                EndpointKind::Lan => r#"<span class="tag tag-lan">局域网 Wi-Fi</span>"#,
                EndpointKind::Loopback => r#"<span class="tag">本机</span>"#,
            };
            format!("<li>{tag} <code>{}</code></li>", escape_html(&ep.url))
        })
        .collect::<Vec<_>>()
        .join("");

    let agents_html = if agent_names.is_empty() {
        r#"<span class="badge badge-warn">等待 Agent 接入（请启动 DeepSeek Harness）</span>"#.to_string()
    } else {
        agent_names
            .iter()
            .map(|n| format!(r#"<span class="badge">{}</span>"#, escape_html(n)))
            .collect::<Vec<_>>()
            .join("")
    };

    let devices_html = if devices.is_empty() {
        r#"<p class="muted">尚未配对手机设备。打开 Android 端扫码即可自动互通。</p>"#.to_string()
    } else {
        let items = devices
            .iter()
            .map(|d| {
                format!(
                    r#"<li>
                        <div><strong>{}</strong><div class="muted">ID: {}</div></div>
                        <button class="btn-danger" onclick="revokeDevice('{}')">移除</button>
                    </li>"#,
                    escape_html(&d.name),
                    escape_html(&d.id),
                    escape_html(&d.id)
                )
            })
            .collect::<Vec<_>>()
            .join("");
        format!(r#"<ul class="device-list">{items}</ul>"#)
    };

    format!(
        r#"<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>AgentBridge (Rust Hub) — 手机扫码配对</title>
  <style>
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #0b1120;
      color: #e2e8f0;
      display: flex;
      justify-content: center;
      padding: 32px 16px;
    }}
    .card {{
      width: 100%;
      max-width: 580px;
      background: #111827;
      border: 1px solid #1f2937;
      border-radius: 16px;
      padding: 28px;
      box-shadow: 0 20px 50px rgba(0,0,0,0.45);
    }}
    h1 {{ margin: 0 0 6px; font-size: 22px; }}
    .subtitle {{ color: #94a3b8; font-size: 14px; margin: 0 0 16px; }}
    .badges {{ display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 14px; }}
    .badge {{ background: #1d4ed8; color: #eff6ff; font-size: 12px; padding: 4px 10px; border-radius: 999px; }}
    .badge-ok {{ background: #065f46; color: #d1fae5; }}
    .badge-warn {{ background: #92400e; color: #fef3c7; }}
    .banner {{ font-size: 13px; line-height: 1.5; padding: 10px 12px; border-radius: 10px; margin-bottom: 18px; }}
    .banner-ok {{ background: #052e16; border: 1px solid #166534; color: #bbf7d0; }}
    .banner-warn {{ background: #291d06; border: 1px solid #854d0e; color: #fde68a; }}
    .banner a {{ color: #93c5fd; }}
    .qr-wrap {{ background: #fff; border-radius: 14px; padding: 16px; width: fit-content; margin: 0 auto 18px; }}
    .qr-wrap svg {{ display: block; width: 260px; height: 260px; }}
    .actions {{ display: flex; justify-content: center; gap: 10px; margin-bottom: 22px; }}
    button {{ border: none; border-radius: 8px; padding: 8px 14px; font-size: 13px; cursor: pointer; background: #2563eb; color: #fff; }}
    button:hover {{ background: #1d4ed8; }}
    .btn-secondary {{ background: #334155; }}
    .btn-danger {{ background: #991b1b; padding: 6px 10px; font-size: 12px; }}
    h2 {{ font-size: 15px; margin: 20px 0 10px; color: #cbd5e1; }}
    ul {{ margin: 0; padding-left: 0; list-style: none; }}
    li {{ margin: 7px 0; font-size: 13px; display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }}
    .tag {{ font-size: 11px; padding: 2px 7px; border-radius: 6px; background: #334155; color: #e2e8f0; }}
    .tag-ts {{ background: #0f766e; color: #ccfbf1; }}
    .tag-lan {{ background: #1e40af; color: #dbeafe; }}
    .tag-pub {{ background: #6b21a8; color: #f3e8ff; }}
    code {{ background: #1e293b; padding: 2px 6px; border-radius: 6px; color: #93c5fd; word-break: break-all; }}
    .device-list li {{ display: flex; justify-content: space-between; align-items: center; background: #1e293b; padding: 10px 12px; border-radius: 10px; }}
    .muted {{ color: #94a3b8; font-size: 12px; }}
    .manual {{ margin-top: 12px; background: #0f172a; border: 1px solid #1e293b; border-radius: 10px; padding: 10px; font-size: 12px; word-break: break-all; color: #94a3b8; }}
  </style>
</head>
<body>
  <div class="card">
    <h1>AgentBridge Rust Hub · 手机扫码配对</h1>
    <p class="subtitle">主机: {} · Rust 统一中控核心 · 扫码即可与桌面端原生 Agent 实时双向同步</p>
    <div class="badges">
      {}
      <span class="badge badge-ok">当前在线客户端: {}</span>
    </div>
    {}
    <div class="qr-wrap">{}</div>
    <div class="actions">
      <button onclick="rotateQr()">刷新二维码</button>
      <button class="btn-secondary" onclick="copyUri()">复制配对串</button>
    </div>
    <h2>已打包进二维码的连接地址（手机自动择优切换）</h2>
    <ul>{}</ul>
    <div class="manual" id="pairUri">{}</div>
    <h2>已配对设备</h2>
    {}
  </div>
  <script>
    async function rotateQr() {{
      await fetch('/api/v1/local/rotate-pair', {{ method: 'POST' }});
      location.reload();
    }}
    async function revokeDevice(id) {{
      await fetch('/api/v1/local/devices/' + encodeURIComponent(id), {{ method: 'DELETE' }});
      location.reload();
    }}
    async function copyUri() {{
      const text = document.getElementById('pairUri').textContent;
      await navigator.clipboard.writeText(text);
      alert('已复制配对串，可在手机端手动粘贴连接');
    }}
  </script>
</body>
</html>"#,
        escape_html(&payload.host_name),
        agents_html,
        active_clients,
        ts_banner,
        svg_html,
        endpoints_html,
        escape_html(&uri),
        devices_html
    )
}
