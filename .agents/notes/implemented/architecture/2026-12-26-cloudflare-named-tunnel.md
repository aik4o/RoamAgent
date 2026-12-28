# Agent Note: Cloudflare Named Tunnel 持久化外网穿透

Status: implemented

## Problem

RoamAgent 手机端需要在脱离 USB 数据线与局域网的 4G/5G 环境下稳定连接多台电脑主机。早期依赖临时免费穿透（Serveo / Pinggy / 临时随机域名）存在三个致命问题：公网地址频繁失效导致手机失联、弱网下连接抖动严重，以及第三方陌生转发节点的安全性与可用性难以信任。

## Decision

采用由 cloudflared CLI 管理的 **Cloudflare Named Tunnel**，每台主机使用独立域名（如 `host-a.example.com`），只转发到本机的 `127.0.0.1:19528`，并配合 [E2EE v2](../../../../docs/glossary.md#e2ee-v2) 端到端加密防止 [边缘终结 TLS](../../../../docs/glossary.md#edge-tls) 暴露明文对话。

- 客户端在收到 Hub `hello` 帧时自动合并学习固定公网端点，优先使用持久化域名，过滤临时的随机隧道地址。
- 搭配 `ntfy.sh` 加密 [Rendezvous](../../../../docs/glossary.md#rendezvous) 作为兜底自动寻址通道。

## Alternatives considered

- **Serveo (`serveo.net:443`) 与 Pinggy (`pinggy.io:443`)**：免注册上手快，但属于第三方 SSH 临时转发，存在边缘明文信任顾虑、连接超时断流与免费配额重置问题，长期作为主链路不可靠。
- **Cloudflare Dashboard 远程托管模式**：需要在网页控制台绑定信用卡或零信任面板托管，命令行模式（`cloudflared tunnel run`）完全免费、零支付门槛且配置文件本地可控。
- **纯 Tailscale 组网**：安全可靠但要求手机端常驻 VPN 通道，容易与国内常用代理软件（Clash/FlClash）在 Android 单 VPN 槽位上冲突，因此仅作为可选辅助线路而非唯一方案。
- **自购公网 VPS + frp**：稳定性好但存在持续租赁与运维成本；在 Cloudflare 免费 Named Tunnel 已满足固定域名与高可用的前提下不作为默认必需项。

## Consequences

- **收益**：手机无需插线、不限局域网、不抢占 Android VPN 槽位即可秒连多台主机，且固定域名不会在重启后失效；叠加 E2EE v2 后即使经过 Cloudflare 边缘节点也无法解密业务载荷。
- **代价**：首次接入新主机需要为该主机执行一次 `cloudflared tunnel create` 与 DNS CNAME 绑定，且主机本机需常驻一个轻量 `cloudflared.exe` 进程。
- 删除文档示例无法撤回旧版本中的地址，因此同步撤销旧入口。新入口已通过公网健康检查，未更新配置的主机暂时无法经原地址连接。验证范围见[复盘 0016](../../../../docs/postmortem/0016-public-examples.md)。
