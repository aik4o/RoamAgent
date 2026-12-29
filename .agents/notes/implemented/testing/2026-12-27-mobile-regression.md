# Agent Note: 手机远程控制的需求与验收记录

Status: implemented

## Problem

同一类请求经过多次补充。仅记录最后一版功能容易遗漏保留项、实际测试环境和仍未验证的操作，尤其容易混淆列出模型、成功切换与模型真正回复。

## Decision

以用户最后确认的行为为准。实现和试验使用独立工作树、临时项目或专用测试对话。存档保留可重现的结论，不复制聊天记录、配对信息或主机路径。

## Verification

按 Agent 查阅[功能与验收对照表](../../../../docs/agent-feature-matrix.md)。表中分开标明实现、已复现问题和版本实测范围。发布条件见[自动回归与真机验收](2026-12-28-release-verification.md)。

| 需求与更正 | 实现与验证范围 |
| --- | --- |
| 同一手机切换多台电脑，新增主机不覆盖原配对 | 主机各自保存线路、能力和草稿。回归覆盖切换后清空旧能力。本次部署范围限已授权的当前主机和手机，其他电脑的在线状态单独核验。 |
| Codex、DSH、Antigravity 创建、续聊、删除，原对话切换模型与权限 | v0.1.106 加入[对话设置](../feature/2026-12-27-session-controls.md)。允许本机未公开接口，保留对话归属、加密和权限确认。读回设置和真实发送分别验收，删除只对测试会话执行。不同适配器的可用动作以实际接口为准。 |
| 图片预览和保存、文件下载、附件发送、输入斜杠弹出命令 | v0.1.107 加入[附件与命令](../feature/2026-12-27-chat-files.md)。系统选取、下载保存与消息传输分别检查。选择器打开不能证明文件已写入。 |
| 按电脑关闭 DSH 等连接，并加入桌面软件对应的 CLI | [连接策略](../feature/2026-12-27-agent-connections.md)区分 Codex 共库去重、DSH 共库单端写入、Antigravity 分库。禁用保留原对话。 |
| 接入 Claude Code、OpenCode、Cursor CLI、Pi，借 DSH 验证模型切换 | 四个 CLI 均已安装检查。Claude Code、OpenCode、Pi 使用临时适配服务转接 DSH 验证两轮模型切换，原生 DSH 另用隔离会话验证。临时适配服务不随软件安装。Cursor 的真实回复仍需账号登录。测试约束见[历史清理复盘](../../../../docs/postmortem/0007-cli-retention.md)与[后台同步复盘](../../../../docs/postmortem/0008-opencode-background-sync.md)。 |
| 输入后扩展编辑区、按钮下移、移除下方项目与软件、保留新建 | [交互测试](../../../../apps/android/test/conversation_controls_test.dart)检查默认单排、输入后换排、选区与键盘。顶部标题展开完整名称、主机、软件和项目。 |
| 原对话模型与权限报 HTTP 500、缺少 GPT-6.3、侧栏切换后发错 Agent | [写入冲突复盘](../../../../docs/postmortem/0006-session-options-writer.md)记录只读查询。使用桌面运行时提供的 GPT-6.3-Astra 目录。侧栏改选后按 Agent 恢复草稿，已有对话不迁移，见[测试](../../../../apps/android/test/drawer_agent_test.dart)。 |
| 模型和思考强度独立选择，同一个模型的 XHigh、Max 等档位不再分别占行 | v0.1.109 按[对话设置](../feature/2026-12-27-session-controls.md)分组。[手机测试](../../../../apps/android/test/model_groups_test.dart)覆盖原始 ID、取消、草稿、切换强度及回执。Codex 测试核对下一轮请求参数和并发更新，不据此推断实际推理消耗。 |
| 只显示中文强度，持续和 Fast 可分别开关 | v0.1.112 的[选择面板测试](../../../../apps/android/test/model_groups_test.dart)覆盖取消、回显、旧版和不同模型。隔离的手机客户端通过 E2EE v2 连接 Hub 和真实 Codex 运行时，连续发送高＋持续＋Fast、高、高＋Fast，三次回读与[选项约定](../feature/2026-12-27-session-controls.md)一致。测试服务收到的推理值分别为 `disabled`、`high`、`high`，加速参数依次是 `priority`、省略、`priority`。持续时 Codex 回读为 `persistent`。未验证线上速度或计费用量。 |
| 手机向桌面占用的 Codex 原对话发送时出现 HTTP 409 | v0.1.110 接入[原对话队列](../bug-fix/2026-12-27-codex-writer-queue.md)。双进程复现与[回归测试](../../../../apps/android/test/codex_queue_test.dart)分别覆盖队列消费、确认、取消和回复刷新。 |
| 在聊天页侧栏查看、新建和继续 Codex 侧边聊天 | [侧边聊天](../feature/2026-12-27-codex-side-chats.md)记录主对话归属、写入限制与实测。[窄屏测试](../../../../apps/android/test/drawer_agent_test.dart)覆盖旧主机、切换、返回和独立草稿。 |
| 按后续要求撤销专用启动入口，Codex 独立工作，左滑直达侧边聊天 | [历史验证](../../archived/feature/2026-12-27-codex-linked-launch.md)保留原方案代价。[当前方案](../feature/2026-12-27-codex-side-chats.md)覆盖聊天页、顶部按钮和普通启动下的边界。 |
| 左侧栏移除侧聊，反重力支持侧聊，Agent 选择进入二级页面 | [侧聊与设置调整](../feature/2026-12-28-antigravity-side-chats.md)记录两种桌面 Agent 共用入口、反重力原生归属、主机范围与验证结果。 |
| 手机改设置后电脑原对话也要生效 | [写入端同步验证](../bug-fix/2026-12-27-codex-owner-settings.md)区分独立进程和共享服务，核对原客户端下一轮实际发出的参数。 |
| 推送后自动发版、Windows 跟进，跨多版仍可用 | v0.1.108 起使用[GitHub 联合发布](../process/2026-12-27-coordinated-release.md)。旧设备仍可用已有功能，缺少的接口按功能提示。模拟升级与真实安装分开验收。 |
| GitHub 匿名 API 限流时仍可查更新和下载 | v0.1.111 按[固定地址下载](../bug-fix/2026-12-27-release-download.md)。手机测试覆盖指定版本链接、摘要不符、下载截断和检查失败提示。 |

## Alternatives considered

只在更新日志列出功能，无法说明保留新建按钮、临时转接服务、登录要求和未验证边界。保存原始聊天又会暴露私人内容。

## Consequences

后续更正与回归结果按主题更新。没有真实回执的操作不计为端到端通过。版本摘要保留在[更新记录](../../../../CHANGELOG.md)。
