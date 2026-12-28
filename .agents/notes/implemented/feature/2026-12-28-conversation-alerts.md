# Agent Note: 手机对话通知与点击跳转

Status: implemented

## Problem

手机用户切到其他对话或应用后，难以及时发现电脑已完成任务、等待回答或停止运行。只看当前订阅的消息流会漏掉桌面发起的任务。不同电脑或 Agent 还可能存在同编号的对话。

## Decision

[Hub](../../../../crates/bridge-hub/src/conversation_alerts.rs)复用桌面适配器轮询。对已列出的 Codex 和反重力对话记录文件偏移，首次观察从文件尾开始。后续在有手机连接时解析新增完整行，每次每个文件最多读取末尾 512 KiB。只通过现有连接补充 `session.question`、`session.result` 及运行中断标志，不发送日志正文。Codex 直接上报的提问、审批请求和回合状态也可触发提醒。

[手机](../../../../apps/android/lib/services/conversation_alerts.dart)按主机、Agent、对话和侧聊父对话区分目标。既有空闲记录不触发完成提醒。运行转空闲后等待 650 毫秒，给中断、提问和审批事件留出时间。重复状态、相同回合结果和同一请求合并。手动切换主机清空内存中的检测状态。

[Android 通知](../../../../apps/android/android/app/src/main/kotlin/com/agentbridge/agent_bridge_android/ConversationAlerts.kt)只显示类别和 Agent。点击不可变的 PendingIntent 打开私有入口，[应用](../../../../apps/android/lib/main.dart)核对已配对主机和实时列表，再通过现有聊天页切换。侧聊需重新核对父对话。后台持续连接默认关闭，开启时用前台服务维持现有连接并显示常驻通知。

## Alternatives considered

按更新时间猜测完成会把改名、置顶和同步历史当作新回复。只按消息末尾的问号判断会误报普通说明。云推送需要额外中继和设备注册，常开前台服务会长期占用通知栏和电量，故使用本机通知并允许按需开启持续连接。

## Consequences

手机不缓存列表，不上传通知内容。只能提醒当前连接主机上能被适配器识别的事件。首次观察之前、日志被截断、系统终止进程或网络中断期间的事件可能遗漏。未提供结构化提问或中断状态的 Agent 只能按已有事件提醒。系统通知权限和横幅策略决定是否弹出。后台服务不保证进程永远存活。

## Verification

`cargo test --locked --workspace` 通过 51 项，`flutter analyze --no-pub` 通过，`flutter test --no-pub --reporter expanded` 通过 75 项。覆盖历史及半行过滤、事件内容最小化、中断优先、重复事件、跨主机和同编号 Agent 路由、失效目标及切换草稿。原生通知和前台服务通过本地 Kotlin 编译。

Android 10 模拟器用 v0.1.120 正式包及独立 Hub 加密配对。完成、中断、进程回收后点击提问通知都打开对应对话和消息。连续操作时审批通知曾只回到设置页，见[复盘 0013](../../../../docs/postmortem/0013-notification-task.md)。因此私有入口使用独立临时任务，按启动器路径复用主页面。修正后用相同原生代码在模拟器上验证三次连续点击，回收进程后再连续点击两次，目标正确且只有一个主页面。未覆盖 Android 13 以上的权限弹窗和厂商后台策略。

[v0.1.121 正式包](https://github.com/aik4o/RoamAgent/actions/runs/52263461782)通过签名和摘要检查。在模拟器上覆盖升级，保留原测试配对。隔离的 v0.1.120 Hub 经模拟适配器发出审批和提问，回收应用进程后点提问通知，再从设置开启后台连接并回到桌面，点击审批通知。两次均命中对应标题和消息，主页面始终只有一个。完成和中断通知也分别命中各自对话。测试后已撤销临时配对并关闭测试服务。实际电脑已升级至 v0.1.121，Codex 和反重力均在线。实体手机断开，未在该手机覆盖安装或测试横幅。
