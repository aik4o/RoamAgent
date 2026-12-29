# Agent Note: Antigravity 通过本机 Connect RPC 追问原对话

Status: implemented

## Problem

手机端追问需要保留桌面对话 ID、用户消息身份和完整上下文。项目维护者明确选择桌面端使用的本机 RPC，取代[仅使用公开接口的决策](../../archived/architecture/2026-12-26-antigravity-documented-api-boundary.md)和 [Sidecar 实现](../../archived/feature/2026-12-26-antigravity-sidecar-send.md)。

## Decision

普通追问使用 `exa.language_server_pb.LanguageServerService` 的以下两项未公开 RPC。连接来源遵循[本机服务自动发现决策](2026-12-26-antigravity-discovery.md)，工具提问另走[交互答复接口](../bug-fix/2026-12-26-antigravity-question-response.md)。

- `GetAvailableModels` 提供模型目录和 `response.defaultAgentModelId`。优先使用[对话设置](../feature/2026-12-27-session-controls.md)指定的模型，所选模型失效时终止本次发送。
- `SendUserCascadeMessage` 接收原对话的 `cascadeId`、原文 `items[].text` 和 `cascadeConfig.plannerConfig.planModel`。仅 HTTP 200 和空 JSON 对象确认接收。Hub 只返回 `{"ok":true}`，手机继续订阅原对话。

## Alternatives considered

- 携带最近消息调用 `CreateConversation` 会切换对话 ID、丢失上下文，仅适合显式新建对话。
- Sidecar 能原地发送，但需要独立的 Python 进程、命名管道及桌面自动化配置，消息长度还受 Windows 命令行限制。
- 最初采用固定配置限制凭证访问范围。反重力重启后的端口和令牌轮换由[自动发现决策](2026-12-26-antigravity-discovery.md)单独处理。

## Consequences

手机添加的目录在首次发消息前需要对应的桌面项目。沿用手机已有 UUID，保留草稿键。只有本地服务明确返回该编号不存在时才调用 `CreateProject` 并用 `ReadProjects` 核对唯一目录。只指定本地工作区，不写权限配置。仅修改手机显示会掩盖桌面实际归属，直接写桌面数据库则可能绕过其状态管理。代价是自定义项目新建对话时多一次本地查询，首次注册另有写入和回读。回执不明时不自动重发。

在桌面 2.43.1 本机测试项目上核对了本地注册、目录回读和创建对话返回的项目编号。使用原生接口的这次验证只确认归属，生成回复时报上游连接中断。手机端新候选仍需重测。见[复盘 0020](../../../../docs/postmortem/0020-antigravity-project.md)。

桌面端更新可能改变未公开接口。发送失败或回执异常时保留原对话，严禁自动改发新对话。实现与离线测试见 [Antigravity Adapter](../../../../crates/bridge-hub/src/antigravity_adapter.rs)。
