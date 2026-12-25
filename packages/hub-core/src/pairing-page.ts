import QRCode from 'qrcode'
import type { QrPairingPayload } from '@agent-bridge/protocol'

export interface PairingPageData {
  readonly payload: QrPairingPayload
  readonly devices: readonly {
    readonly id: string
    readonly name: string
    readonly createdAt: number
    readonly lastSeenAt: number
  }[]
  readonly activeClients: number
  readonly agentNames: readonly string[]
}

function escapeHtml(text: string): string {
  return text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;')
}

export function encodePairingUri(payload: QrPairingPayload): string {
  const json = JSON.stringify(payload)
  const b64 = Buffer.from(json, 'utf8').toString('base64url')
  return `agentbridge://pair?d=${b64}`
}

export async function renderTerminalQr(payload: QrPairingPayload): Promise<string> {
  return await QRCode.toString(encodePairingUri(payload), { type: 'terminal', small: true })
}

export async function renderPairingPageHtml(data: PairingPageData): Promise<string> {
  const uri = encodePairingUri(data.payload)
  const svg = await QRCode.toString(uri, {
    type: 'svg',
    margin: 2,
    width: 260,
    color: { dark: '#0f172a', light: '#ffffff' },
  })
  const endpointsHtml = data.payload.endpoints
    .map(ep => `<li><code>${escapeHtml(ep)}</code></li>`)
    .join('')
  const agentsHtml = data.agentNames
    .map(name => `<span class="badge">${escapeHtml(name)}</span>`)
    .join('')
  const devicesHtml = data.devices.length === 0
    ? '<p class="muted">尚未配对任何手机设备。打开 Android 端扫码即可自动互通。</p>'
    : `<ul class="device-list">${data.devices.map(d => `
      <li>
        <div>
          <strong>${escapeHtml(d.name)}</strong>
          <div class="muted">配对时间: ${new Date(d.createdAt).toLocaleString('zh-CN')}</div>
        </div>
        <button class="btn-danger" onclick="revokeDevice('${escapeHtml(d.id)}')">移除</button>
      </li>
    `).join('')}</ul>`

  return `<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>AgentBridge — 手机扫码配对</title>
  <style>
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #0b1120;
      color: #e2e8f0;
      display: flex;
      justify-content: center;
      padding: 32px 16px;
    }
    .card {
      width: 100%;
      max-width: 560px;
      background: #111827;
      border: 1px solid #1f2937;
      border-radius: 16px;
      padding: 28px;
      box-shadow: 0 20px 50px rgba(0, 0, 0, 0.45);
    }
    h1 { margin: 0 0 6px; font-size: 22px; }
    .subtitle { color: #94a3b8; font-size: 14px; margin: 0 0 20px; }
    .badges { display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 20px; }
    .badge {
      background: #1d4ed8;
      color: #eff6ff;
      font-size: 12px;
      padding: 4px 10px;
      border-radius: 999px;
    }
    .badge-ok { background: #065f46; color: #d1fae5; }
    .qr-wrap {
      background: #ffffff;
      border-radius: 14px;
      padding: 16px;
      width: fit-content;
      margin: 0 auto 18px;
    }
    .qr-wrap svg { display: block; width: 260px; height: 260px; }
    .actions { display: flex; justify-content: center; gap: 10px; margin-bottom: 22px; }
    button {
      border: none;
      border-radius: 8px;
      padding: 8px 14px;
      font-size: 13px;
      cursor: pointer;
      background: #2563eb;
      color: #fff;
    }
    button:hover { background: #1d4ed8; }
    .btn-secondary { background: #334155; }
    .btn-secondary:hover { background: #475569; }
    .btn-danger { background: #991b1b; padding: 6px 10px; font-size: 12px; }
    .btn-danger:hover { background: #b91c1c; }
    h2 { font-size: 15px; margin: 20px 0 10px; color: #cbd5e1; }
    ul { margin: 0; padding-left: 18px; }
    li { margin: 6px 0; font-size: 13px; }
    code {
      background: #1e293b;
      padding: 2px 6px;
      border-radius: 6px;
      color: #93c5fd;
      word-break: break-all;
    }
    .device-list { list-style: none; padding: 0; }
    .device-list li {
      display: flex;
      justify-content: space-between;
      align-items: center;
      background: #1e293b;
      padding: 10px 12px;
      border-radius: 10px;
    }
    .muted { color: #94a3b8; font-size: 12px; }
    .manual {
      margin-top: 12px;
      background: #0f172a;
      border: 1px solid #1e293b;
      border-radius: 10px;
      padding: 10px;
      font-size: 12px;
      word-break: break-all;
      color: #94a3b8;
    }
  </style>
</head>
<body>
  <div class="card">
    <h1>AgentBridge 手机扫码配对</h1>
    <p class="subtitle">主机: ${escapeHtml(data.payload.hostName)} · 打开 Android 端直接扫下方二维码，即可与桌面端 Agent 实时双向同步</p>
    <div class="badges">
      ${agentsHtml}
      <span class="badge badge-ok">当前在线手机: ${String(data.activeClients)}</span>
    </div>
    <div class="qr-wrap">${svg}</div>
    <div class="actions">
      <button onclick="rotateQr()">刷新二维码</button>
      <button class="btn-secondary" onclick="copyUri()">复制配对串</button>
    </div>
    <h2>可用连接地址（手机自动择优连接）</h2>
    <ul>${endpointsHtml}</ul>
    <div class="manual" id="pairUri">${escapeHtml(uri)}</div>
    <h2>已配对设备</h2>
    ${devicesHtml}
  </div>
  <script>
    async function rotateQr() {
      await fetch('/api/v1/local/rotate-pair', { method: 'POST' });
      location.reload();
    }
    async function revokeDevice(id) {
      await fetch('/api/v1/local/devices/' + encodeURIComponent(id), { method: 'DELETE' });
      location.reload();
    }
    async function copyUri() {
      const text = document.getElementById('pairUri').textContent;
      await navigator.clipboard.writeText(text);
      alert('已复制配对串，可在 Android 端手动粘贴连接');
    }
  </script>
</body>
</html>`
}
