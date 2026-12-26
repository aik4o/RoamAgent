# 系统架构总图

本文件描述 RoamAgent（AgentBridge）当前生效的整体拓扑、模块边界与核心数据流。术语定义以 [术语表](glossary.md) 为准；历史决策动机与否决方案见 [Agent Notes](../.agents/notes/README.md)。

## 整体拓扑

```mermaid
flowchart LR
    Phone["Android 移动端 (Flutter)\napps/android"]
    Tunnel["公网穿透 / 局域网 / Tailscale\nCloudflare Named Tunnel · LAN"]
    Hub["Rust Hub 守护网关 (Tokio + Axum)\ncrates/bridge-hub"]
    DSH["DeepSeek Harness\npackages/dsh-bridge-plugin"]
    Codex["OpenAI Codex Desktop\ncodex_adapter.rs"]
    AG["Antigravity\nantigravity_adapter.rs"]
    ASR["本地离线 ASR Worker\nscripts/voice_asr_worker.py"]

    Phone <-- "E2EE v2 (RPC + WS /ws/v1/stream)" --> Tunnel
    Tunnel <--> Hub
    Hub <-- "Loopback WS (/ws/v1/adapter)" --> DSH
    Hub <-- "stdio JSON-RPC (codex app-server)" --> Codex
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
- **多 Agent 适配与远程唤醒**：[`adapter_bus.rs`](../crates/bridge-hub/src/adapter_bus.rs) 维护多移动端订阅分发，[`codex_adapter.rs`](../crates/bridge-hub/src/codex_adapter.rs) 对接 Codex Desktop，[`launcher.rs`](../crates/bridge-hub/src/launcher.rs) 负责检测并远程拉起桌面 Agent。
- **Antigravity** 在 Windows 按监听进程和版本匹配本机服务。[Adapter](../crates/bridge-hub/src/antigravity_adapter.rs) 用 `ConversationService` 管理对话和首条消息，追问用 `GetAvailableModels` 和 `SendUserCascadeMessage`。工具提问由 `GetCascadeTrajectorySteps` 核验，`HandleCascadeUserInteraction` 提交。Hub 轮询推送 `message.committed`。
- **语音识别服务**：[`voice.rs`](../crates/bridge-hub/src/voice.rs) 管理 `GET/POST /api/v1/host/voice-asr` 多服务商配置（持久化至 `~/.agent-bridge/voice_asr.json`，支持硅基流动 / Groq 免费云端、自定义 OpenAI 兼容 `/audio/transcriptions` 接口及本地离线 `SenseVoiceSmall`），不记录语音文本日志；仅在选中本地离线模式时按需预热 Python Worker。

### 3. DeepSeek Harness 插件（`packages/dsh-bridge-plugin`）
- 以 Cordis 插件形式运行在 DeepSeek Harness 桌面端进程内，通过本机回环 WebSocket 接入 Rust Hub。
- 实时双向同步项目、会话、流式输出（文本与思考通道）以及工具审批卡片。

### 4. 本地离线语音 Worker（[`scripts/voice_asr_worker.py`](../scripts/voice_asr_worker.py)）
- 仅在用户选择「本地离线 · SenseVoiceSmall」时启用，通过 `stdin/stdout` JSONL 与 Rust Hub 通信，后台异步加载 `SenseVoiceSmall` INT8（自带标点与 ITN）。
- 对长音频按静音停顿切分为 ≤14 秒窗口分段识别并附带 CTC 重复崩塌保护，移除易产生卡顿重复的流式模型与外部 LLM 润色，不落盘任何语音文本日志。

### 5. Android 移动端（`apps/android`）
- **通信与加密**：[`bridge_client.dart`](../apps/android/lib/services/bridge_client.dart)、[`e2ee_v2.dart`](../apps/android/lib/services/e2ee_v2.dart) 与 [`bridge_controller.dart`](../apps/android/lib/services/bridge_controller.dart) 负责多主机持久化、自动寻址重连、E2EE v2 握手及实时状态管理。
- **聊天与侧边栏**：[`workspace_home_screen.dart`](../apps/android/lib/screens/workspace_home_screen.dart) 采用反向分页列表，折叠思考/工具卡片，渲染 `user_question` 与 A/B/C/D 互动卡片，维护按会话持久化草稿与一键清空；语音经原生通道录 16kHz WAV 后整段提交 E2EE 识别并追加至输入框。
- **偏好与更新**：[`settings_screen.dart`](../apps/android/lib/screens/settings_screen.dart)、[`tunnel_settings_screen.dart`](../apps/android/lib/screens/tunnel_settings_screen.dart)、[`voice_asr_settings_screen.dart`](../apps/android/lib/screens/voice_asr_settings_screen.dart) 与 [`app_updater.dart`](../apps/android/lib/services/app_updater.dart) 管理主机、线路、ASR 服务商及 GitHub Release 自动更新。

## 核心数据流

1. **聊天与同步流**：手机端发消息（E2EE RPC）→ Rust Hub 路由至对应 Adapter → 桌面 Agent 执行并推送流式 delta → Hub `adapter_bus` 扇出至所有已订阅移动端的 E2EE WebSocket。
   - 反重力的 `POST …/messages` 互斥接收 `text` 或 `questionAnswer`（`callId` 与逐题选择、自填答案）。同一提问的完成回执或工具结果确认已答。
2. **多服务商语音识别流**：手机按下麦克风开始本地 16kHz 录音（仅显示时长与音量，不覆盖输入框）→ 停录打包完整 WAV 经 E2EE RPC 发送至 `/api/v1/voice/transcribe` → Hub 按配置直接调用硅基流动 / Groq / 自定义 OpenAI 兼容 `/audio/transcriptions` 接口，或送入本地离线 `SenseVoiceSmall` Worker → 返回带标点结果追加到当前输入框。
