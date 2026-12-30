# 系统架构总图

参见[术语表](glossary.md)与[决策记录](../.agents/notes/README.md)。

## 整体拓扑

```mermaid
flowchart LR
    Phone["Android 移动端 (Flutter)\napps/android"]
    Tunnel["公网穿透 / 局域网 / Tailscale\nCloudflare Named Tunnel · LAN"]
    Hub["Rust Hub 守护网关 (Tokio + Axum)\ncrates/bridge-hub"]
    DSH["DeepSeek Harness 桌面端或 dsh web\npackages/dsh-bridge-plugin"]
    Codex["Codex 桌面端和 CLI"]
    ACP["agy / OpenCode / Cursor CLI"]
    Local["Claude Code / Pi"]
    AG["Antigravity\nantigravity_adapter.rs"]
    ASR["本地离线 ASR Worker\nscripts/voice_asr_worker.py"]

    Phone <-- "E2EE v2 (RPC + WS /ws/v1/stream)" --> Tunnel
    Tunnel <--> Hub
    Hub <-- "Loopback WS (/ws/v1/adapter)" --> DSH
    Hub <-- "stdio JSON-RPC" --> Codex
    Hub <-- "HTTPS" --> Dot["个人 Dot 主对话"]
    Hub <-- "ACP stdio" --> ACP
    Hub <-- "JSONL" --> Local
    Hub <-- "本机 Connect HTTP" --> AG
    Hub <-- "stdio JSONL" --> ASR
```

## 核心子系统与职责边界

### 1. 共享协议层（`crates/bridge-protocol`）
- 定义跨 Agent 统一模型：`AgentDescriptor`、`Workspace`、`SessionSummary`、`Message`、`ApprovalRequest` 与实时事件枚举。
- 负责保持 Hub 与各 Adapter 之间的数据契约一致，不包含传输层或具体 Agent 细节。

### 2. Rust Hub 守护网关（`crates/bridge-hub`）
单进程轻量常驻服务（Windows 下由 [`start-hub-silent.vbs`](../start-hub-silent.vbs) 无窗启动），核心模块：
- **网络与接入**：[`server.rs`](../crates/bridge-hub/src/server.rs) 提供直连 HTTP/WS 路由与 `/api/v1/e2ee/rpc` 加密 RPC 网关；[`network.rs`](../crates/bridge-hub/src/network.rs) 聚合本机局域网、Tailscale 与公网端点。
- **配对与端到端加密**：[`auth.rs`](../crates/bridge-hub/src/auth.rs)、[`pairing.rs`](../crates/bridge-hub/src/pairing.rs) 与 [`e2ee.rs`](../crates/bridge-hub/src/e2ee.rs) 实现一次扫码持久化配对与 **E2EE v2**（X25519 临时密钥协商 + HKDF + AEAD，WS 帧带严格递增序号防重放与防降级）。
- **公网穿透与寻址**：[`tunnel.rs`](../crates/bridge-hub/src/tunnel.rs) 管理公网穿透线路（优先 Cloudflare Named Tunnel 等持久线路）；[`rendezvous.rs`](../crates/bridge-hub/src/rendezvous.rs) 借助 `ntfy.sh` 加密主题实现公网地址变更自动发现。
- [连接管理](../crates/bridge-hub/src/connections.rs)经 E2EE `POST /api/v1/host/agents/{id}/connection` 保存至 `~/.agent-bridge/agent-connections.json`。总线同步快照，`launcher.rs` 检测与唤醒。
- [Codex](../crates/bridge-hub/src/codex_adapter.rs) 分页读取项目和对话。Windows 依次选用 `CODEX_BIN`、桌面版（当前用户注册包优先，PowerShell 备用）、CLI。[后台唤醒桌面](../crates/bridge-hub/src/codex_adapter/desktop.rs)和写入冲突走原对话队列（`queued`、`queueId`）。Hub 自行执行时在回合结束且空闲后退订。0.180 本地侧聊写入分支归属和索引。Dot 经 Codex app-server 获取 ChatGPT 登录态，订阅期间轮询消息。[ACP](../crates/bridge-hub/src/agy.rs) 按软件隔离会话。[本机 CLI](../crates/bridge-hub/src/local_cli.rs) 读取 JSONL，按原 ID 或文件续聊。
- [Antigravity](../crates/bridge-hub/src/antigravity_adapter.rs) 在 Windows 匹配本机服务，用 `ConversationService` 管理对话。[手机添加的目录](../crates/bridge-hub/src/antigravity_adapter/local_projects.rs)在新建对话前核对桌面本地项目，缺失时先注册再回读。`StartCascade` 新建侧聊并核对归属，`UpdateConversationAnnotations` 合并并回读权限，`SendUserCascadeMessage` 追问。轮询推送消息并核验提问答复。
- **语音识别服务**：[`voice.rs`](../crates/bridge-hub/src/voice.rs) 管理 `GET/POST /api/v1/host/voice-asr` 多服务商配置（持久化至 `~/.agent-bridge/voice_asr.json`，支持硅基流动 / Groq 免费云端、自定义 OpenAI 兼容 `/audio/transcriptions` 接口及本地离线 `SenseVoiceSmall`），不记录语音文本日志；仅在选中本地离线模式时按需预热 Python Worker。

### 3. DeepSeek Harness 插件（`packages/dsh-bridge-plugin`）
- 桌面端与 Hub 托管的 CLI 进程共用会话库，Hub 只接入所选端的 Cordis 插件，经回环 WebSocket 同步项目、会话、文本与思考流、原生附件和工具审批。

### 4. 本地离线语音 Worker（[`scripts/voice_asr_worker.py`](../scripts/voice_asr_worker.py)）
- 仅在用户选择「本地离线 · SenseVoiceSmall」时启用，通过 `stdin/stdout` JSONL 与 Rust Hub 通信，后台异步加载 `SenseVoiceSmall` INT8（自带标点与 ITN）。
- 对长音频按静音停顿切分为 ≤14 秒窗口分段识别并附带 CTC 重复崩塌保护，移除易产生卡顿重复的流式模型与外部 LLM 润色，不落盘任何语音文本日志。

### 5. Android 移动端（`apps/android`）
- [客户端](../apps/android/lib/services/bridge_client.dart)和[控制器](../apps/android/lib/services/bridge_controller.dart)并行探测无线地址，失败后可走 USB 19528。首份快照经 E2EE v2 验帧再解压。
- 公网连接在加密 WebSocket 协商 [WebRTC 直连](glossary.md#webrtc)。[手机](../apps/android/lib/services/direct_rpc.dart)和 [Hub](../crates/bridge-hub/src/server/rtc.rs)验证加密探测后，短消息和新建对话可走直连。订阅和大请求沿用原线路。
- [聊天页](../apps/android/lib/screens/workspace_home_screen.dart)左滑或点分栏图标看侧聊，右滑看按更新时间排序的项目与对话。点标题设置模型、思考强度和权限。支持分页、工具折叠、提问、草稿、附件和 `/` 命令。
- [设置](../apps/android/lib/screens/settings_screen.dart)管理主机、线路、ASR、Agent 和后台持续连接。[更新器](../apps/android/lib/services/app_updater.dart)检查 GitHub Release。
- 状态、审批、`session.question` 和 `session.result` 触发通知，按主机、Agent、对话跳转。

### 6. 版本发布与兼容

- [GitHub Actions](../.github/workflows/android-auto-release.yml) 从 main 构建 APK 和 Windows ZIP。[真机验收](release-verification.md)通过后手动发布同一份原包、摘要和 `update.json`。两端按[清单](../.agents/notes/implemented/bug-fix/2026-12-27-release-download.md)校验下载。[Windows 更新器](../scripts/update-windows.ps1)在回环接口核对版本、进程和空闲状态，切换后检查健康状态。
- 快照可带 `hubVersion` 和[能力清单](glossary.md#features)。能力随连接刷新，配对不看版本。旧 Hub 缺清单时沿用原接口，发附件前以加密只读请求核实支持情况。

## 核心数据流

1. **聊天**：手机 → E2EE RPC → Hub → Adapter → 桌面端、CLI 或 Dot。`adapter_bus` 经加密 WebSocket 向订阅者分发回复。
   - `side-chats` 按 Codex 或 Antigravity 主对话列出（GET）或创建（POST）[侧边聊天](glossary.md#side-chat)，不进入普通快照。
   - `session-options` 查询、选模和切换权限。目录可带 `efforts` 和 `defaultEffort`。[思考强度](glossary.md#reasoning-effort)用 `effort` 传递，独立 ID 由[手机端](../apps/android/lib/models/model_groups.dart)分组。Codex 按模型声明 `supportsPersistent` 和 `supportsFast`，选择、回执和当前值用 `persistent` 和 `fast` 分别传递[持续](glossary.md#persistent-mode)与 [Fast](glossary.md#fast-mode)。同一 Codex 服务中的空闲对话通过 `thread/settings/update` 写入。核对成功返回 `appliedToOwner: true` 与 `deferred: false`。
   - [附件](../crates/bridge-hub/src/files.rs)仅走 E2EE v2。`POST …/attachments` 发送，`GET …/attachments/{id}` 凭对话内引用下载。
   - 反重力的 `POST …/messages` 互斥接收 `text` 或 `questionAnswer`（`callId` 与逐题选择、自填答案）。同一提问的完成回执或工具结果确认已答。
2. **语音**：手机录制 16 kHz WAV，经 E2EE RPC 发送至 `/api/v1/voice/transcribe`。识别结果追加到起录时的草稿，切换主机后丢弃。
