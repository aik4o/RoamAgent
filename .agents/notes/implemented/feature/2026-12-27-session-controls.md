# Agent Note: 对话模型与权限预设

Status: implemented

## Problem

主机默认模型可能不在当前账号目录中。手机需要为单条对话纠正选模，并区分权限预设与一次性工具审批。GPT-6.3 的目录把持续列在推理值中。直接平铺导致选择持续后无法保留高强度，也缺少独立的 Fast 入口。

## Decision

点聊天页标题，在[对话详情](../../../../apps/android/lib/screens/conversation_controls.dart)中选择“模型与思考强度”或“对话权限”。新对话在对应行显示首条消息待用的选项。打开详情只读本地信息，点选设置后才向主机查询。`/model` 与 `/permissions` 仍可直达相应选项。

[手机设置面板](../../../../apps/android/lib/screens/session_options_sheet.dart)以主机、Agent 和对话为边界，读取[主机选项](../../../../docs/architecture.md)，改权限前展示目标和范围。新对话先取得真实 ID，再应用选项。任一步失败均中止首次发送，用户可核对并重试。

- [Codex](../../../../crates/bridge-hub/src/codex_adapter/options.rs) 从 `model/list` 读取每个模型的强度和默认档，按最新目录核验请求。通过 `thread/read` 读取对话设置。已加载的空闲对话优先[向写入端同步](../bug-fix/2026-12-27-codex-owner-settings.md)。暂存选项在 `turn/start` 确认后消费，保留并发选择的新值。受限预设拒绝沙箱外操作。
- 强度只显示中文名称，不显示数量。[持续](../../../../docs/glossary.md#persistent-mode)和 [Fast](../../../../docs/glossary.md#fast-mode) 按模型能力单独显示，点应用后一起提交。Codex 只有一个 `effort` 字段。开启持续时发送 `persistent`，Hub 为同一对话和模型保留普通强度供关闭时恢复。Fast 使用 `serviceTier: "priority"`，关闭时传 `null`，未选择时不覆盖。原对话排队仍遵守[原客户端设置](../bug-fix/2026-12-27-codex-writer-queue.md)。
- [模型分组](../../../../apps/android/lib/models/model_groups.dart)把反重力等服务同一路由下同名模型的不同强度合为一行。选择档位后才提交对应的原始 ID。取消不改动先前选择。孤立的 Max、其他括号内容及含歧义的同名选项保留原名。
- [DeepSeek Harness](../../../../packages/dsh-bridge-plugin/src/dsh-adapter.ts) 通过 Cordis 的 `ctx.get` 查询可选服务，直接访问未注入的属性会抛错。按能力使用 `modelController.catalog` 或 `sessionController.modelCatalog`，对目标 Agent 选模。权限切换使用 `setPreset` 或旧版 `set`，回读原对话核验。
- [反重力](../../../../crates/bridge-hub/src/antigravity_adapter/options.rs) 沿用[原对话发送](../architecture/2026-12-26-antigravity-local-connect.md)的模型目录和发送接口。模型失效时拒绝发送。通过 `GetAllCascadeTrajectories` 只提取目标 ID 的状态和权限。仅对空闲对话调用 `UpdateConversationAnnotations`，指定单个 `cascadeIds`、`mergeAnnotations: true` 和 `permissionPreset`。恢复默认时清除覆盖值。回读不符或连接变化时报告未核验，不重试。

## Alternatives considered

- 让设置按钮常驻顶栏会挤占对话标题。直接在详情展开完整模型目录又会增加查看主机和项目时的请求。
- 把持续当成互斥的强度会丢失用户原选的高。给 Codex 额外拼一个持续字段没有运行时支持，无法让两个推理值同时生效。
- 每档强度平铺一行会淹没其他模型。仅删除名称后缀则无法正确路由。不同模型支持的档位不同，手机不生成目录之外的选项。

- DeepSeek Harness 的 `sessionController.selectModel` 同时更新主机默认值，会影响新对话。
- 将 CLI 的权限标志用于桌面对话不能保证命中同一对话。项目维护者在[项目规则](../../../../AGENTS.md)中允许使用未公开接口，不再逐项限制用途。对话设置仍需通过身份验证和权限确认。

## Consequences

顶栏少一个按钮。点按选模多一步，对话权限可从详情直接进入对应选项卡。

手机可同时选择高、持续和 Fast。持续开启期间由 Codex 决定实际推理行为，关闭后才恢复高。当前 `thread/read` 不返回服务等级，Fast 回显依赖 Hub 记录的最近一次成功提交。Hub 重启会清除这些记忆、尚未交给 Codex 的选项和反重力的选模记录。旧 Hub 只支持将持续作为唯一推理值发送，不能回读基础强度或选择 Fast。反重力未指定选项时仍可在创建时附带首条消息。桌面端更新可能改变未公开接口，模型和权限读取独立报告错误。对话设置需要配套的手机、Hub 与 DeepSeek Harness 插件。

## Verification

入口迁移后，Flutter 3.38.5 静态检查和 20 项相关测试通过。[交互测试](../../../../apps/android/test/drawer_agent_test.dart)核对详情按需加载、权限直达和跨 Agent 草稿隔离，[详情测试](../../../../apps/android/test/conversation_controls_test.dart)覆盖窄屏长标题和设置禁用状态。[v0.1.118 真机验证](../bug-fix/2026-12-28-mobile-reconnect.md)中，点 Codex 新对话标题后，“模型与思考强度”和“对话权限”均能打开设置面板。未应用选项或发送消息。
