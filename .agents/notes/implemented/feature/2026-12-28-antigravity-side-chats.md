# Agent Note: 反重力原生侧聊、聊天页入口与 Agent 选择

Status: implemented

## Problem

项目列表既有侧聊标签又能左滑对话行，收起左栏时容易打开另一条对话的侧聊。用户希望从左栏移除侧聊，聊天页保留现有入口。反重力桌面端已有侧聊，但手机此前只支持 Codex。设置首页直接展开每个软件的连接控件，主机上安装的软件越多，其他设置就越难找。

## Decision

[聊天页](../../../../apps/android/lib/screens/workspace_home_screen.dart)和[独立聊天页](../../../../apps/android/lib/screens/chat_screen.dart)在对话运行时保留输入框旁的停止按钮。顶栏重复放置同一操作会挤占标题空间，因此移除顶栏的停止按钮，保留侧聊入口。

[聊天页](../../../../apps/android/lib/screens/workspace_home_screen.dart)在聊天内容左滑或点击顶部分栏图标时打开[右侧面板](../../../../apps/android/lib/screens/side_chats.dart)。图标右侧填实，标明面板位置。进入侧聊后图标高亮，长按可查看名称。新建普通对话保留左侧栏按钮和 `/new` 命令。左右两栏各自处理滑动。按主机、Agent 和主对话区分列表。主对话与侧聊分别保留草稿，侧聊内也可直接返回主对话。手机根据当前主机是否声明相应能力启用操作。

[反重力适配器](../../../../crates/bridge-hub/src/antigravity_adapter/side_chats.rs)核对当前主对话可见性，通过本机 `GetAllCascadeTrajectories` 读取主对话的 `sideQuestionCascadeIds` 和标题，逐条核实侧聊类型并排除归档项。该接口只包含已加载的摘要。首次联调时，普通列表的 100 条对话只有 3 条在摘要中，直接查询其余对话会报 HTTP 500。缺失时只为目标主对话及其引用的侧聊调用 `GetConversationMetadata`，随后回读摘要。

新建通过 `StartCascade` 指定主对话和 `CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION`，回执 ID 与主对话关联均正确后才打开。回读可以重试，创建只发一次。用户发送第一条消息时才调用原对话发送接口。侧聊的设置写入也要核对归属和空闲状态。

[设置首页](../../../../apps/android/lib/screens/settings_screen.dart)保留“Agent 选择”和默认值。进入二级页可选手机默认 Agent，也可调整当前电脑的连接方式，沿用旧主机的状态提示和启动入口。

## Alternatives considered

- 保留左栏手势但去掉标签，用户收起列表时仍可能打开侧聊。
- 按钮和标题都写“侧聊”会挤占窄屏标题空间。双气泡能表示聊天，但看不出面板从哪侧打开。顶栏再放新建按钮也会重复左侧栏已有的操作。
- 依据项目、标题或父 ID 推断侧聊会混入普通分支和子代理。复制历史到新对话也无法让桌面端识别原生关联。
- 在后台逐条载入所有历史会增加电脑负担。只在选中主对话后查询，缺少的侧聊元数据按 ID 去重。

## Consequences

左栏保留按项目和最近对话两种视图。Codex 和反重力桌面端共用聊天页入口，反重力 CLI 的对话库仍独立。标题可用空间增大，点按新建普通对话需先打开左侧栏。旧 Hub 不具备能力时显示更新提示。设置多一次点击，默认 Agent 仅作用于手机，当前电脑的连接方式仍由其配对设备共享。桌面软件保持普通启动。

## Verification

[运行中对话测试](../../../../apps/android/test/drawer_agent_test.dart)通过。两个页面均未显示顶栏停止图标，点击输入栏停止按钮后，模拟控制器各收到一次当前对话的取消请求。未在真机验证本次调整。

分栏图标调整后，[窄屏测试](../../../../apps/android/test/drawer_agent_test.dart)通过，覆盖顶栏移除新建按钮、左侧栏新建对话和不支持侧聊时隐藏右侧入口。360 逻辑像素宽的 Flutter 预览中，浅色和深色主题下均能看清右侧实心栏，进入侧聊后图标高亮。[v0.1.118 真机验证](../bug-fix/2026-12-28-mobile-reconnect.md)中，Codex 新对话页右上角仅显示右侧填实的分栏图标，点按可打开和关闭侧聊面板。未新建侧聊或在真机切换反重力主对话。

[手机测试](../../../../apps/android/test/drawer_agent_test.dart)覆盖左栏收起、顶部入口、左滑聊天页、切换主对话与侧聊、独立草稿、旧 Hub 及二级页返回。[适配器测试](../../../../crates/bridge-hub/src/antigravity_adapter.rs)覆盖未加载的历史、无效关联、重复 ID、归档、禁止嵌套、创建回读与消息目标。

本机反重力在临时空主对话上完成新建、原生归属核验、清理测试侧聊和归档测试主对话。通过进程内 Hub 与 Flutter 加密客户端只读抽查 6 条主对话，包含此前未加载的旧对话。3 条主对话下共返回 7 条不同侧聊，均能读到自身的历史，普通快照未出现这些侧聊。发送路径用模拟服务核对目标，未向用户会话或在线模型发消息，未覆盖安装手机。

本次 `cargo test --workspace --locked --offline` 与 `flutter test --no-pub` 分别通过 45 项测试。`flutter analyze --no-pub` 通过，Windows Hub 和 Android 调试包构建成功。
