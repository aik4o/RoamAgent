# Agent Note: Antigravity 原对话交互提问答复

Status: implemented

## Problem

反重力在 `ask_question` 处等待工具结果。普通追问只能进入消息队列，无法完成这一步。影响见[事故复盘 0004](../../../../docs/postmortem/0004-antigravity-question-ack.md)。

## Decision

项目维护者允许 Antigravity Adapter 使用本机接口读取、回答和核验原对话的交互提问，涵盖单选、多选、多题和自填。连接沿用[本机服务自动发现](../architecture/2026-12-26-antigravity-discovery.md)。[答复实现](../../../../crates/bridge-hub/src/antigravity_adapter/questions.rs)使用 `exa.language_server_pb.LanguageServerService` 的两项 RPC。

- `GetCascadeTrajectorySteps` 从卡片对应步骤读取提问。提交前核对对话、步骤、等待状态、题目和选项顺序，提交后核对同一轨迹的完成记录及答案。
- `HandleCascadeUserInteraction` 仅提交 `interaction.askQuestion.responses`。Hub 从当前提问取得轨迹 ID 与选项 ID，手机只能给出所选位置和自填答案。禁止透传任意交互对象或代答权限审批。

## Alternatives considered

- [普通追问](../architecture/2026-12-26-antigravity-local-connect.md)适用于文字列出的选项，无法解除工具等待。
- 只按最新待答题匹配会把过期卡片的选择交给另一题。直接把字母或序号充当选项 ID 也依赖桌面端的编号方式。

## Consequences

答题需要两端配套更新。未确认时保留选择，只允许查询结果，不自动重发。桌面端接口变更时可能需要更新字段映射。此授权不扩大本机认证文件的读取范围。
