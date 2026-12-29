# 版本更新记录（CHANGELOG）

本文件记录 RoamAgent 对用户可感知的所有重要变更，遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 约定。每次有用户可见的新增、修改、修复或破坏性变更时，**在当次改动中同步更新 `[Unreleased]` 段落**；设计权衡与否决方案外链至 `.agents/notes/`，事故根因外链至 `docs/postmortem/`。

## [Unreleased]

### Added
- 手机通过公网连接后自动尝试 WebRTC 直连。直连验证期间可以照常发送。可在设置中查看直连回执数或关闭公网消息直连。
- 同机运行单独的测试网关时可用 `--host-name` 指定不同的配对名称，避免替换日常主机记录。

### Changed
- 手机在输入框上方显示发送和排队状态，可继续编辑下一条。临时隧道连接较慢时提前查找新地址。
- Android 更新说明可单独滚动。手机端和发布配置未变化时不再自动提示重装，仍可手动检查。
- 主对话和侧边聊天使用不同的分栏图标，侧边聊天显示文字标识。
- 手机端添加电脑时，配对提示不再显示具体设备名。
- Android 桌面图标改为蓝底白色字母 R。

### Fixed
- 手机在空白新对话中切换项目后，可以直接发送首条消息。各项目分别保留自己的草稿。
- Codex 排队时不再把上一轮相同开头的回复当成本轮完成。停录后切换对话不会把识别结果写入另一条草稿。

## [0.1.123] - 2026-12-28

### Fixed
- 更新电脑端后，使用 Codex 0.180 本地分页对话时，即使桌面仍在使用主对话，也可以在手机上直接新建侧边聊天。

## [0.1.121] - 2026-12-28

### Fixed
- 修复手机从通知冷启动后，再点其他通知偶尔只回到原页面的问题。

## [0.1.120] - 2026-12-28

### Added
- 当前电脑上的对话完成、需要回答或审批、发生中断时，手机可收到系统通知。点击通知打开对应对话。通知不展示对话标题或消息内容。
- 在「设置 → 对话通知」可开启后台持续连接。默认关闭，开启后显示常驻通知并增加耗电。退出应用或与电脑断开时无法实时提醒。

## [0.1.119] - 2026-12-28

### Changed
- 缩短手机恢复连接时的等待。手机与电脑均更新后，可压缩传输首份实时项目和对话列表。手机不在本地保存列表。

## [0.1.118] - 2026-12-28

### Changed
- 手机重连已配对电脑时，上次可用的无线线路可直接建立加密连接，省去一次健康检查，加快对话列表加载。其他已保存线路仍会并行探测。
- 聊天页右上角用右侧分栏图标打开侧边聊天，进入侧聊后图标高亮，标题不再添加“侧聊”前缀。顶栏移除新建对话按钮，仍可从左侧栏或用 `/new` 新建对话。点标题进入“对话详情”调整模型、思考强度和对话权限。

## [0.1.117] - 2026-12-28

### Fixed
- 补齐 Codex 项目和第 100 条之后的对话，保留空项目，避免不同 Agent 的同编号项目互相覆盖。侧栏和项目选择器按各项目最新对话排序，空项目排在后面，支持按项目名或目录搜索。

## [0.1.116] - 2026-12-28

### Fixed
- 修复手机启动或恢复前台时重复建连、列表刷新超时触发断线、旧连接阻塞重连的问题。实时连接失败后会尝试其他可用线路，HTTPS 握手失败会显示原因。已有加密配对可在无线不可用时使用已转发的 USB 端口 19528。

## [0.1.115] - 2026-12-28

### Added
- 反重力桌面端支持在手机查看、新建和继续当前主对话的[侧边聊天](.agents/notes/implemented/feature/2026-12-28-antigravity-side-chats.md)。

### Changed
- 左侧栏移除侧边聊天标签和列表左滑入口。聊天页仍可左滑或点顶部“侧聊”。
- “设置 → Agent 选择”集中管理默认 Agent 和当前电脑的连接方式。

## [0.1.114] - 2026-12-27

### Fixed
- 手机在 Codex 聊天页或对话列表中的相应条目上左滑，直接打开右侧的侧边聊天面板。也可点击顶部“侧聊”。右滑仍打开项目列表。

### Removed
- 移除 Windows 的 Codex 联动启动入口和专用转接程序。Codex 照常独立启动，使用侧边聊天无需重启桌面。

## [0.1.113] - 2026-12-27

### Added
- Windows 版提供可选的“Codex 联动启动”。联动成功后，手机和桌面共用同一服务，可从手机修改空闲原对话的设置并新建侧边聊天。普通启动不变。
- 打开 Codex 主对话后，在手机左侧栏点“侧边聊天”，可以查看、新建、续聊和返回主对话。各条对话的输入草稿独立保存。若另一个 Codex 进程持有主对话，需先在该客户端新建，再回手机刷新。

### Changed
- 对已在同一 Codex 服务中加载且空闲的原对话，手机切换模型、思考强度、持续、Fast 或权限后立即核对生效值。手机区分已同步和仅暂存。独立进程持有的对话仍按原客户端设置排队。

## [0.1.112] - 2026-12-27

### Changed
- 思考强度只显示中文名称。支持的 Codex 模型可以单独开关持续和 Fast。开启持续会保留普通强度，关闭后恢复。Fast 可能增加额度消耗。

## [0.1.111] - 2026-12-27

### Fixed
- 手机和 Windows 通过固定地址查更新，按版本直接下载安装包并校验大小与 SHA-256。GitHub 匿名 API 额度耗尽时仍可通过发布页更新。手机手动检查失败时会提示重试。

## [0.1.110] - 2026-12-27

### Fixed
- 手机向其他 Codex 客户端占用的原对话发送消息时，支持排队的版本会把消息加入原对话，手机显示排队回执并刷新回复。无需关闭桌面端，不创建副本。
- 排队消息沿用原客户端设置。手机暂存过模型、思考强度或权限时，发送前单独确认。取消会保留草稿。

## [0.1.109] - 2026-12-27

### Changed
- 模型和思考强度分开选择。反重力等服务的同一模型只列一行，选中后再选强度。已选模型可直接调整思考强度，无需重新选择模型。
- Codex 从电脑读取每个模型支持的强度和默认档位，连同模型一起应用到下一条消息。旧版 Hub 未提供独立档位时仍可选模型。

## [0.1.108] - 2026-12-27

### Added
- 同一版本同时提供 Android 安装包、Windows 压缩包和 SHA-256 校验文件。Windows 一键安装后自动检查更新，使用中暂缓，启动失败恢复原版本。
- 手机设置显示所连 Hub 的版本。手机和电脑可分开升级，缺少接口时仅提示对应功能需要更新。
- **Agent 连接**：在手机设置中为每台电脑选择连接的 Agent，也可以全部关闭。已关闭的连接不会同步对话，原有记录保留。
- **命令行支持**：Codex 可选择桌面端、CLI 或合并去重。DeepSeek Harness 共用会话库，可切换桌面端或 CLI。Antigravity CLI 可和桌面端同时使用，两个对话列表独立。需同步更新 Hub、插件与手机端，并在电脑上安装所选命令行工具。
- **更多 Agent**：在设置中按需启用 Claude Code、OpenCode、Cursor CLI 和 Pi。Cursor 只显示命令行能访问的对话，需要先在电脑上登录。
- **对话详情**：点顶部标题查看完整标题、主机、软件、项目与目录，也可从这里切换 Agent 或项目。

### Changed
- 输入文字后，输入框占满上排，附件、语音与发送按钮移到下排。清空后恢复单排。移除底部项目和软件栏，保留新对话按钮。

### Fixed
- 修复桌面正在使用 Codex 对话时，手机打开模型和权限选项报 HTTP 500 的问题。设置读取不再占用对话写入权。
- Windows 版优先使用已安装的 Codex 桌面运行时，手机模型列表随桌面更新，解决旧版 CLI 缺少 GPT-6.3-Astra 等选项的问题。
- 侧栏选择另一款 Agent 后，输入框自动切到该软件的新对话。项目、草稿、待选模型和权限按目标分开，点击“全部”仅取消筛选。
- 减少 Windows 上 OpenCode 读取对话列表超时导致的掉线。Hub 不再向 OpenCode 传递启动脚本自动添加的 HTTPS 代理，显式配置的 HTTPS 代理保留。

## [0.1.107] - 2026-12-27

### Added
- **图片和文件**：在手机上查看对话中的本地文件链接，点图片放大，点下载按钮选择保存位置。单个文件最多 16 MB。
- **发送附件**：点输入框旁的 `+` 多选图片或文件，可单独发送或附上文字。每次最多 6 个，合计不超过 8 MB。附件传输需要同步更新电脑端并使用 E2EE v2 配对。
- **快捷命令**：在输入框开头键入 `/`，可筛选并选择模型、权限、图片、文件、新建对话、切换项目或 Agent。生成期间可选 `/stop`。

### Fixed
- 反重力新对话在桌面列表更新前短暂消失，导致首条消息的附件无法下载。详见[复盘 0005](docs/postmortem/0005-antigravity-first-attachment.md)。

## [0.1.106] - 2026-12-27

### Added
- **对话设置**：手机聊天页右上角可为 Codex、DeepSeek Harness 和反重力的单条对话选择模型、确认切换权限预设。新对话也可在首条消息发出前设置。

### Fixed
- Windows 安装程序支持 DeepSeek Harness 0.2 和 0.3 的插件配置格式，后台启动 Hub 后可关闭安装窗口。

## [0.1.105] - 2026-12-26

### Added
- **Antigravity 本机服务自动发现**：Windows 上反重力重启后，Hub 自动识别新端口和认证令牌，无需修改配置或重启 Hub。详见[连接说明](README.md)。
- **项目文档与 AI 治理体系**：参考 DeepSeek Harness 开源仓库规范，建立 `AGENTS.md`、[`docs/architecture.md`](docs/architecture.md)、[`docs/glossary.md`](docs/glossary.md)、[`docs/defensive-patterns.md`](docs/defensive-patterns.md)、`docs/postmortem/`、`.agents/notes/` 与自动门禁 [`scripts/verify_docs.py`](scripts/verify_docs.py)。
- **Two-Pass 真流式语音识别与可选 LLM 润色**：PC 端采用 `sherpa-onnx` 流式 Zipformer INT8（Pass 1，200ms 增量上屏）+ 预热 `SenseVoiceSmall` INT8（Pass 2，停录二段精修）架构，复用现有 E2EE v2 WebSocket 传输 `voice.start/chunk/stop/cancel` 帧；支持在手机端设置中可选开启 OpenAI 兼容 / 本地 Ollama 说完后语义润色（默认关闭），详见 [Two-Pass 语音架构决策](.agents/notes/implemented/architecture/2026-12-26-two-pass-streaming-voice-asr.md)。
- **Cloudflare Named Tunnel 外网穿透**：支持基于自有域名的 CLI 托管持久化隧道，替代不稳定且存在代理安全顾虑的临时免费隧道，详见 [Cloudflare Named Tunnel 选型决策](.agents/notes/implemented/architecture/2026-12-26-cloudflare-named-tunnel.md)。
- **聊天侧边栏排序与状态增强**：支持按“项目分组”或“最近对话”持久化切换排序；侧边栏精简对话气泡图标与单 Agent 冗余标签；新增运行中动画与未读完成标记。
- **多会话独立输入框草稿与持久化恢复**：每个对话（含新建对话页）维护独立的输入框草稿，切换对话自动清空并按会话恢复；草稿通过本地持久化存储，后台杀进程或重启应用后仍自动保留，发送成功或删除会话时自动清理。
- **可自定义语音识别服务商（免费云端 + 本地离线 + 自定义接口）**：设置页新增「语音识别服务」，支持硅基流动（免费 `SenseVoiceSmall` / `TeleSpeechASR`）、Groq（高免费额度 `Whisper Large v3 Turbo` / `v3`）、本地离线 `SenseVoiceSmall` 及自定义 OpenAI 兼容 `/audio/transcriptions` 接口；移除 DeepSeek 润色入口，全程不保存语音文本日志。
- **GitHub Actions 自动发布与 Android 应用内自动更新**：新增 `.github/workflows/android-auto-release.yml`，推送到 `main` 自动构建并发布 GitHub Release APK；Android 启动时自动检测新版本并弹窗下载调起系统安装器，设置页同步提供手动检查更新入口。
- **Agent 互动提问卡片（A/B/C/D 选择题 + 自定义输入）**：协议新增 `user_question` 消息块，`antigravity_adapter` 自动解析 `ask_question` 工具调用并同步已答/待答状态；手机端直接渲染带 A/B/C/D 字母标识与「其他/自定义输入」的可交互卡片，同时兼容纯文本 A/B/C/D 选项快捷点选。

### Changed
- **思考与工具调用折叠卡片**：聊天区内将思考过程与工具调用统一收纳到可展开的下拉卡片，并附带摘要说明，突出正文 Markdown 回答。
- **分页条数与加载状态可视化**：设置页分页选项扩展为 `10 / 15 / 25 / 50 / 100` 条并显示当前值，聊天顶部清晰展示已加载数量与加载状态；移除误触率高的下拉刷新箭头。
- **穿透线路设置页标签排版**：提供商名称下方的免费/额度/注册标签改为独立换行排布，修复窄屏文字竖排挤压问题。
- **Antigravity 原对话追问**：手机消息以用户身份直接发到选中的桌面对话，使用当前默认模型，保留原对话 ID 和上下文，不再新建「续:」对话。详见[本机连接配置](README.md)与[接口说明](.agents/notes/implemented/architecture/2026-12-26-antigravity-local-connect.md)。

### Fixed
- **反重力提问卡片**：手机提交单选、多选或自填答案后，反重力可在原对话继续执行，无需再到电脑上选择。普通聊天消息不会把卡片标为已回答。请同时更新 Hub 和 Android 客户端。详见[事故复盘 0004](docs/postmortem/0004-antigravity-question-ack.md)。
- **历史消息分页跳动与连续触发**：消息列表切换为反向列表并增加防抖冷却，修复上拉加载更多时位置跳底与多次级联触发，详见 [反向分页列表决策](.agents/notes/implemented/bug-fix/2026-12-26-reverse-message-list-pagination.md)。
- **语音识别严重重复乱码与输入框删除被覆盖**：移除导致字词反复卡顿且无标点的流式 Zipformer 阶段，改为停录整段识别与 ≤14 秒静音切片防重；输入框新增一键清空按钮，录音期间不再覆盖正在编辑或删除的内容，且禁用发送按钮防误发。
- **长文本输入框一键清空点击冲突与中文输入法残留**：将清空按钮从 `TextField.suffixIcon` 移至独立无重叠区域并增大点击热区，清空时重置完整 `TextEditingValue.empty` 清除输入法组合态，确保多行长文本一次点清。
- **语音识别首次超时死循环**：Hub 启动时后台异步预热双模型并立即回报进程就绪，消除旧版 20 秒启动超时反复杀进程的问题，详见 [事故复盘 0003](docs/postmortem/0003-voice-worker-startup-timeout-loop.md)。
- **Windows 系统代理未透传致 `ntfy.sh` 寻址失败**：`start-hub-silent.vbs` 自动读取系统代理并设置 `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY`，详见 [事故复盘 0002](docs/postmortem/0002-proxy-not-propagated-breaks-rendezvous.md)。
- **无窗后台 Hub 被终端 Job Object 杀掉**：改用 WMI `Win32_Process.Create` 脱离会话启动，详见 [事故复盘 0001](docs/postmortem/0001-windows-job-object-kills-background-hub.md)。

## [0.1.0] - 2026-12-25

### Added
- **RoamAgent 首个开源版本（GPL-3.0）**：发布 Rust Hub（`crates/bridge-hub`）、共享协议（`crates/bridge-protocol`）、DeepSeek Harness Cordis 插件（`packages/dsh-bridge-plugin`）、Flutter Android 客户端（`apps/android`）与 Windows 一键安装脚本。
- **多 Agent 实时双向同步**：支持 DeepSeek Harness、OpenAI Codex Desktop 与 Antigravity 的项目/会话同步、流式输出、远程唤醒启动与工具审批。
- **E2EE v2 端到端加密与多主机管理**：扫码一次持久化多台电脑主机，自动探测 LAN / Tailscale / 公网线路并断线重连。
