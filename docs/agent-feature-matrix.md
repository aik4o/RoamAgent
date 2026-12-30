# Agent 功能与验收对照表

基线为 2026-12-28 的 `v0.1.123`（`36b782c`）。按手机里的 Agent 找行，按要做的操作找列。**✅ 已实现，❌ 不支持，⚠️ 已实现但有失败用例。** 星号表示有使用条件。勾只表示有实现，真机结果按版本另列。

**先查这三处**

| 操作 | 结果 | 排查位置 |
|---|---|---|
| Codex 在上一轮尚未完成时再发“继续” | ⚠️ 前一条也是“继续”或以它开头时，上一轮回复可使手机提前停止追踪。本轮是否已在电脑执行要另查 | [排队后的刷新](../apps/android/lib/services/bridge_controller.dart) |
| 在 A 停录，识别中通过通知打开 B | ⚠️ A 的识别文字追加到了 B 的草稿。停留在 A 的对照通过。未触发自动发送 | [聊天页回填](../apps/android/lib/screens/workspace_home_screen.dart) |
| 长按 Codex 对话，选“置顶会话” | ❌ 手机显示入口，[Codex Adapter](../crates/bridge-hub/src/codex_adapter.rs) 明确拒绝置顶 | [长按菜单](../apps/android/lib/screens/workspace_home_screen.dart) |

前两项在隔离的 Flutter 测试中复现，第三项由代码核对确认。前两项的修复已通过[本地回归](#checks)，正式版的警告保留至[候选包真机验收](release-verification.md)通过并发布。

## 选择 Agent 和项目

Dot 行对应 [个人 Dot 主对话](glossary.md#dot)的本地实现，未计入上述正式版。选中 Dot 打开原对话，验证范围见[接入记录](../.agents/notes/implemented/feature/2026-12-30-dot.md)。

| Agent | 设为默认 | 侧栏切换 | 按主机开关 | 启动或重连 | 添加项目目录 | 项目搜索 | 最近更新排序 |
|---|---|---|---|---|---|---|---|
| Codex | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Dot | ✅ | ✅ | ✅ | ✅ 重连 | ❌ | ❌ | ✅ |
| DeepSeek Harness | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Antigravity 桌面 | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Antigravity CLI | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Claude Code | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| OpenCode | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Cursor CLI | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Pi | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |

- [设置 → Agent 选择](../apps/android/lib/screens/settings_screen.dart)只从已连接的 Agent 中选手机默认值。[侧栏改选](../apps/android/test/drawer_agent_test.dart)进入目标 Agent 的新对话，保留旧草稿。“全部”只取消筛选。
- [连接开关](../crates/bridge-hub/src/connections.rs)影响同一主机的所有配对手机。Codex 可选桌面、CLI 或双端去重。DeepSeek Harness 共库，桌面与 CLI 二选一。Antigravity 两端分库，可同时启用。[启动](../crates/bridge-hub/src/launcher.rs)针对已安装的桌面程序，CLI 对应重连。
- [项目列表](../apps/android/lib/models/project_list.dart)按普通对话的最近更新时间排序，空项目在末尾，同名项目显示目录。搜索和排序只覆盖 Hub 返回的范围。Antigravity 桌面在线请求一页 100 条，未继续取下一页，超过 100 条时需核对完整性。

## 对话管理与收发

| Agent | 新建 | 历史分页 | 原对话续聊 | 逐段输出 | 停止生成 | 改名 | 置顶 | 移出列表 |
|---|---|---|---|---|---|---|---|---|
| Codex | ✅ | ✅ | ⚠️ | ✅* | ✅* | ✅ | ❌ | ✅ 归档 |
| Dot | ❌ | ✅ | ✅ 文字 | ❌ | ❌ | ❌ | ❌ | ❌ |
| DeepSeek Harness | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ 归档 |
| Antigravity 桌面 | ✅ | ✅ | ✅ | ❌ | ❌ | ✅ | ✅ | ✅ 归档 |
| Antigravity CLI | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ | ✅ 删除 |
| Claude Code | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ | ✅ 回收 |
| OpenCode | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ | ✅ 删除 |
| Cursor CLI | ✅ | ✅ | ✅* | ✅ | ✅ | ❌ | ❌ | ❌ |
| Pi | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ | ✅ 回收 |

历史分页指在一条对话里加载更早消息。逐段输出和停止生成按当前 Adapter 控制的回合计算。[Codex 原对话队列](../.agents/notes/implemented/bug-fix/2026-12-27-codex-writer-queue.md)由原客户端消费，手机靠刷新获取回复，入队回执只能证明已接收。独立桌面持有的回合不能据此认定可中断。Antigravity 桌面轮询已提交的消息，写操作要求本机服务在线。Cursor 只能访问已登录 CLI 提供的历史。

实现可按 [Codex](../crates/bridge-hub/src/codex_adapter.rs)、[DeepSeek Harness](../packages/dsh-bridge-plugin/src/dsh-adapter.ts)、[Antigravity 桌面](../crates/bridge-hub/src/antigravity_adapter.rs)、[Antigravity CLI、OpenCode、Cursor CLI](../crates/bridge-hub/src/agy.rs) 和 [Claude Code、Pi](../crates/bridge-hub/src/local_cli.rs) 核对。

## 模型、权限与交互

| Agent | 切模型 | 原生强度参数 | 持续 | Fast | 权限预设或模式 | 单次工具审批 | 原生提问答复 |
|---|---|---|---|---|---|---|---|
| Codex | ✅* | ✅* | ✅* | ✅* | ✅* | ❌ | ❌ |
| Dot | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| DeepSeek Harness | ✅ | ❌ | ❌ | ❌ | ✅ | ✅ | ❌ |
| Antigravity 桌面 | ✅* | ❌ | ❌ | ❌ | ✅ | ❌ | ✅ |
| Antigravity CLI | ✅* | ❌ | ❌ | ❌ | ✅* | ✅ | ❌ |
| Claude Code | ✅* | ❌ | ❌ | ❌ | ✅* | ❌ | ❌ |
| OpenCode | ✅* | ❌ | ❌ | ❌ | ✅* | ✅ | ❌ |
| Cursor CLI | ✅* | ❌ | ❌ | ❌ | ✅* | ✅ | ❌ |
| Pi | ✅* | ❌ | ❌ | ❌ | ✅* | ❌ | ❌ |

- 点标题进入[对话详情](../.agents/notes/implemented/feature/2026-12-27-session-controls.md)。Codex 的强度、持续和 Fast 按模型能力显示，关闭持续后恢复基础强度。**Antigravity 等也可在手机选强度**，前提是目录提供能[合并为中文档位](../apps/android/lib/models/model_groups.dart)的不同模型 ID，提交的是对应 ID。
- [Codex 设置同步](../.agents/notes/implemented/bug-fix/2026-12-27-codex-owner-settings.md)要区分写入端回读成功与仅暂存。独立桌面持有原对话时，排队沿用原客户端设置。Antigravity 桌面选模在发送时使用。Claude Code 和 Pi 在下次调用时带入选项。其余 CLI 按实际返回的目录和模式开放。
- [原生提问答复](../.agents/notes/implemented/bug-fix/2026-12-26-antigravity-question-response.md)要能解除工具等待。点击普通 A/B/C/D 文字选项会发送文本。Codex 有提问和审批提醒，手机尚不能据此代答或批准。

## 侧边聊天、输入和附件

| Agent | 查看侧聊 | 新建侧聊 | 继续侧聊 | 独立文字草稿 | 语音输入 | 发图 | 发文件 | 预览图与下载 |
|---|---|---|---|---|---|---|---|---|
| Codex | ✅* | ✅* | ✅* | ✅ | ⚠️ | ✅ | ✅ | ✅ |
| Dot | ❌ | ❌ | ❌ | ✅ | ✅ | ❌ | ❌ | ❌ |
| DeepSeek Harness | ❌ | ❌ | ❌ | ✅ | ⚠️ | ✅ | ✅ | ✅ |
| Antigravity 桌面 | ✅ | ✅ | ✅ | ✅ | ⚠️ | ✅ | ✅ | ✅ |
| Antigravity CLI | ❌ | ❌ | ❌ | ✅ | ⚠️ | ✅ | ✅ | ✅ |
| Claude Code | ❌ | ❌ | ❌ | ✅ | ⚠️ | ✅ | ✅ | ✅ |
| OpenCode | ❌ | ❌ | ❌ | ✅ | ⚠️ | ✅ | ✅ | ✅ |
| Cursor CLI | ❌ | ❌ | ❌ | ✅ | ⚠️ | ✅ | ✅ | ✅ |
| Pi | ❌ | ❌ | ❌ | ✅ | ⚠️ | ✅ | ✅ | ✅ |

- 从聊天内容左滑或点右上分栏图标进入侧聊，返回主对话后各自保留草稿。[Codex](../.agents/notes/implemented/feature/2026-12-27-codex-side-chats.md)需支持持久化侧聊并匹配对话来源。桌面占用时的[新建兼容路径](../.agents/notes/implemented/bug-fix/2026-12-28-codex-side-writer.md)限 0.180 系列和匹配的本地分页存储。[Antigravity](../.agents/notes/implemented/feature/2026-12-28-antigravity-side-chats.md)按原生主对话关联。
- 八行语音共用[同一输入框](../apps/android/lib/screens/workspace_home_screen.dart)。⚠️ 标记同一处风险，本次只在两个模拟 Codex 对话间切换。录音、识别服务、文字回填和最终发送应分别验收。
- [附件](../.agents/notes/implemented/feature/2026-12-27-chat-files.md)要求 E2EE v2。发文件包括把电脑上的文件链接交给 Agent，能否读取取决于权限。预览和下载限 [Hub 能核验的引用](../crates/bridge-hub/src/files.rs)。选择文件、写入手机、模型实际读到内容是三个检查点。

## 共用功能

| 功能 | 实现 | 验收时核对 |
|---|---|---|
| [扫码配对、多主机切换、多端同步](architecture.md) | ✅ | 换主机后列表、能力和草稿均属于目标电脑 |
| [无线重连、首份列表压缩、USB 回退](../.agents/notes/implemented/bug-fix/2026-12-28-mobile-reconnect.md) | ⚠️ | 历史真机记录中移动数据无 VPN 直连曾在 TLS 握手时被重置。分别记录实际线路、主机和冷启动耗时 |
| [侧栏、分页和输入框](../apps/android/lib/screens/workspace_home_screen.dart) | ✅ | 项目与最近对话切换、运行与未读标记、上翻不跳底、思考和工具折叠、输入后换排、一键清空 |
| [快捷命令](../apps/android/lib/screens/slash_commands.dart) | ✅ | 侧栏或 `/new` 新建。试选项目、Agent、模型、权限及附件。生成时 `/stop` 受上表限制 |
| [语音服务选择](../apps/android/lib/screens/voice_asr_settings_screen.dart) | ✅ | 硅基流动、Groq、自定义接口和本地 SenseVoiceSmall 分开验。当前聊天页停录后整段识别，不提供边说边出字或大模型润色 |
| [完成、提问、审批、中断通知及点击跳转](../.agents/notes/implemented/feature/2026-12-28-conversation-alerts.md) | ✅* | 限当前主机可观察到的事件。后台持续连接默认关闭。冷启动点第一条，回到后台再点第二条，两次都核对目标消息 |
| [Android 检查更新、Windows 空闲升级与失败回退、跨版本连接](../.agents/notes/implemented/process/2026-12-27-coordinated-release.md) | ✅ | 校验安装包、运行版本和旧配对，旧端缺能力时核对提示与基本收发 |

<a id="checks"></a>

## 验证记录

| 范围 | 已有证据 | 尚未证明 |
|---|---|---|
| 未发布的[公网消息直连](../.agents/notes/implemented/architecture/2026-12-29-direct-rpc.md) | 手机 4 项测试覆盖选路和中断，Hub 3 项测试覆盖候选地址绑定和密文校验 | 签名 APK 上的首次收发、切网与断线回退 |
| [手机先发时桌面控制](postmortem/0021-codex-desktop-writer.md) | 本机 Hub 向真实桌面首发、续聊，生成期间核对桌面原对话状态。隔离双进程核对结束和停止后释放 | 手机触屏、桌面按钮和附件 |
| 未发布的[手机发送、局部刷新与寻址](../.agents/notes/implemented/feature/2026-12-29-mobile-send.md) | Flutter 102 项、Hub 的 Codex 测试 16 项通过，隔离 Codex 用 100 轮合成历史核对恢复响应大小 | 真机网络下的输入流畅度、收发耗时与穿透成功率 |
| 未发布的手机端修复 | [排队](../apps/android/test/codex_queue_test.dart)与[语音回填](../apps/android/test/drawer_agent_test.dart)新增 9 项。旧代码复现 4 项失败，修复后对应测试通过 | 真实 Codex 队列、麦克风、在线识别质量及长时间稳定性 |
| 未发布的更新弹窗与侧聊标识 | Flutter 全套 89 项通过。Android 10 真机独立包用示例数据核对[主侧聊切换及原图标比例](../.agents/notes/implemented/feature/2026-12-28-antigravity-side-chats.md)，用 USB 本地更新源验证[长说明、进度、安装权限与扫描提示](../.agents/notes/implemented/bug-fix/2026-12-27-release-download.md) | 正式签名包的覆盖安装及扫描频率、连接真实桌面账号后的表现 |
| v0.1.123 手机代码 | 隔离副本中，原有 [13 个 Flutter 测试文件](../apps/android/test)的 75 项全部通过。另做 5 个场景，2 项对照通过、3 项失败 | 当前正式包配真实手机、真实 Agent 和识别服务的端到端表现 |
| [Codex 项目与排序](../.agents/notes/implemented/bug-fix/2026-12-28-project-recency.md) | v0.1.117 电脑只读核对 18 个项目、276 条普通对话，真机核对项目顺序 | 全部历史对话逐条续聊、其他 Agent 同规模完整性 |
| [Codex 桌面占用时新建侧聊](../.agents/notes/implemented/bug-fix/2026-12-28-codex-side-writer.md) | v0.1.123 隔离双进程、模拟模型验证归属、上下文与两轮回复 | 正式包在日常桌面环境下的同一流程 |
| [Antigravity 侧聊](../.agents/notes/implemented/feature/2026-12-28-antigravity-side-chats.md) | 本机读过 6 条主对话和 7 条侧聊，临时对话核验新建归属 | 在线模型实际续聊和真机回显 |
| [DeepSeek Harness 和其他 CLI](../.agents/notes/implemented/testing/2026-12-27-mobile-regression.md) | DeepSeek Harness 有隔离验证。Claude Code、OpenCode、Pi 的部分选模验证使用临时转接 | 各自正式账号回复，尤其是 Cursor 登录后的收发 |
| [通知](../.agents/notes/implemented/feature/2026-12-28-conversation-alerts.md) | v0.1.121 正式 APK、Android 10 模拟器和模拟 Adapter，验证连续点击 | 实体手机的权限弹窗、后台限制和每个 Agent 的事件来源 |

**更新一格时**，注明版本、连接方式、实际动作、可观察结果和证据链接。原始复现见[事故复盘](postmortem/0015-late-results.md)。仅打开入口、收到入队回执或一次重试成功，都不足以清除对应警告。
