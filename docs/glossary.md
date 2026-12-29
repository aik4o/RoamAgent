# 术语表（Glossary）

本表为 RoamAgent 的每个核心概念规定**唯一规范术语**。所有文档、Agent Notes、代码注释与 UI 文案均以本表为准；跨文档引用可通过标题或锚点链接到对应条目。

## 架构与角色

- **Hub**：运行在电脑端的 Rust 后台守护网关（`crates/bridge-hub` / `agent-bridge-hub.exe`），统一托管配对、E2EE v2、穿透寻址、多 Agent 路由与本地语音服务。不要混称为“后端服务器”或“中转站”。<a id="hub"></a>
- **Adapter**：接入桌面端或 CLI 的适配层，包括 Hub 内置 Rust 模块和进程内插件。不要混称为“驱动”或“桥接器”。<a id="adapter"></a>
- **Host（主机）**：已配对的一台电脑端实例（如 `office-pc`、`home-pc`），手机端可持久化保存多台 Host 并一键切换。<a id="host"></a>
- **Workspace（项目）**：绑定到某个 Agent 的电脑本地目录工作区，作为会话分组与上下文边界。UI 与中文文档统一称“项目”，代码中对应 `Workspace`。<a id="workspace"></a>
- **Session（会话 / 对话）**：Agent 的单条持续交互记录。界面称“对话”或“会话”，禁用“线程”或“窗口”。<a id="session"></a>
- **个人 Dot 主对话**指当前 ChatGPT 账号选中的个人 Dot 私聊，不含共享 Dot、群聊或本机 Codex 对话。<a id="dot"></a>
- **侧边聊天（Side chat）**：Codex 或 Antigravity 桌面端中附属于某条主对话、继承创建时的上下文并独立续聊的对话。普通分支和子代理不属于侧边聊天。<a id="side-chat"></a>
- **原对话队列**：Codex 按对话保存的待处理输入，由持有写入权的客户端处理。入队回执仅确认接收。<a id="codex-queue"></a>
- **思考强度（Reasoning Effort）**：当前模型可选的推理档位，取值由 Agent 的模型目录决定。<a id="reasoning-effort"></a>
- **持续（Persistent）**：支持长时间任务的 Codex 模式。手机独立保留基础思考强度，关闭持续后恢复。<a id="persistent-mode"></a>
- **Fast**：Codex 可选的加速服务，可能增加用量，独立于思考强度与持续。<a id="fast-mode"></a>
- **权限预设（Permission Preset）**：限定单条对话文件访问、命令执行和审批策略的一组选项。工具审批只裁决单次请求。<a id="permission-preset"></a>
- **连接方式**：一台主机上某个 Agent 启用的桌面端或 CLI（命令行）入口。<a id="connection-mode"></a>
- **附件引用**：Hub 分配的临时下载标识，限原 Agent 和对话。<a id="attachment-reference"></a>

## 传输、安全与穿透

- **WebRTC 直连**：已配对的手机和 Hub 在加密 WebSocket 中交换连接信息，建立只承载 E2EE v2 请求与回执的数据通道。<a id="webrtc"></a>

- **主机能力清单**（`features`）为 Hub 快照中可选的接口标识列表。缺失时表示能力未知，空列表表示未声明可选能力。具体 Agent 与账号仍可限制操作。<a id="features"></a>

- **E2EE v2**：本项目第二代端到端加密协议（`crates/bridge-hub/src/e2ee.rs` 与 `apps/android/lib/services/e2ee_v2.dart`），采用 X25519 临时密钥协商 + HKDF + AEAD，保护 `/api/v1/e2ee/rpc` 与 `/ws/v1/stream`，并具备防重放与防明文降级保护。<a id="e2ee-v2"></a>
- **Named Tunnel（命名持久隧道）**：由用户自有域名与 `cloudflared` CLI 管理的持久化 Cloudflare 隧道（如 `host-a.example.com`），区别于每次重启变地址的临时隧道（Quick Tunnel / Serveo / Pinggy）。<a id="named-tunnel"></a>
- **Rendezvous（寻址通道）**：当公网地址变化时，Host 与手机通过加密 `ntfy.sh` 主题自动同步最新可达端点的机制（`crates/bridge-hub/src/rendezvous.rs`）。<a id="rendezvous"></a>
- **边缘终结 TLS（Edge TLS Termination）**：HTTPS 连接在穿透服务商边缘节点解密再转发至本机端口的机制；因此本项目的业务载荷必须额外使用 [E2EE v2](#e2ee-v2) 加密，避免边缘节点读取明文内容。<a id="edge-tls"></a>

## 语音识别管线

- **Two-Pass ASR（两段式语音识别）**：本项目语音架构的规范名称，由 [Pass 1](#pass-1) 实时流式上屏与 [Pass 2](#pass-2) 停录高精度精修组成。<a id="two-pass-asr"></a>
- **Pass 1（流式上屏阶段）**：录音过程中，手机每 200ms 经 WebSocket 发送增量 16kHz PCM，由 PC 端 `sherpa-onnx` 流式 Zipformer INT8 做 `O(1)` 增量解码并回推 `voice.partial`。<a id="pass-1"></a>
- **Pass 2（停录精修阶段）**：停止录音后发送 `voice.stop`，由 PC 端预热的 `SenseVoiceSmall` INT8 对完整音频重识别，并叠加项目/上下文纠错与可选 [LLM 润色](#llm-polish)，最终回推 `voice.final`。<a id="pass-2"></a>
- **LLM 润色（Voice Polish）**：停录后可选执行的第三步语义清洗（配置保存在 `~/.agent-bridge/voice_polish.json`，默认关闭），支持接入 OpenAI 兼容接口或本地 Ollama。<a id="llm-polish"></a>
- **PCM Delta（增量 PCM 切片）**：Android 原生录音通道通过 `peekPcmDelta(offset)` / `stopRecordingDelta(offset)` 仅读取自上次偏移量以来的新增裸音频字节，避免重复上传整段音频。<a id="pcm-delta"></a>

## 工程治理与文档

- **Agent Note**：位于 `.agents/notes/` 下、记录重大决策动机（`Problem` / `Decision` / `Alternatives considered` / `Consequences`）的规范文档；不要译作“智能体笔记”。<a id="agent-note"></a>
- **Postmortem（事故复盘）**：位于 `docs/postmortem/` 下、记录隐蔽或高代价故障根因与新增硬性护栏的复盘文档；不要混称为“Bug 列表”。<a id="postmortem"></a>
- **文档门禁（Docs Gate）**：[`scripts/verify_docs.py`](../scripts/verify_docs.py) 执行的自动化检查，覆盖字数预算、相对链接有效性、Agent Note 头部/目录/骨架一致性。<a id="docs-gate"></a>
