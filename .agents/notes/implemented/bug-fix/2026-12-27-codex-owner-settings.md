# Agent Note: 根据原对话的实际设置确认手机切换

Status: implemented

## Problem

手机选择 Codex 模型后只更新 Hub 暂存值。桌面即使没有生成回复，仍可能持有原对话的写入权。[原对话队列](2026-12-27-codex-writer-queue.md)按写入端当前设置运行，手机自己的选模回执不能证明桌面收到了它。

## Decision

[Codex 适配器](../../../../crates/bridge-hub/src/codex_adapter/options.rs)先用 `thread/read` 判断目标 ID 和状态。对同一服务中已有历史的空闲对话，按用户操作只提交模型组合或已确认的权限预设。写入成功后才在同一连接经 `thread/resume` 回读设置，排除历史消息并比对对话 ID、模型、推理值、加速服务或完整的沙箱与审批策略。回读不符不能回报成功，不重试写入。

[手机](../../../../apps/android/lib/services/bridge_client.dart)验证所选值和同步回执。[设置面板](../../../../apps/android/lib/screens/session_options_sheet.dart)将已同步与暂存分开显示。打开面板不申请写入权。权限回显只取目标服务的读回值和设置通知，关闭对话或断开运行时后清除，不能用回显值自动授权。空白对话由首条消息带入设置。

## Alternatives considered

**把设置拼进排队消息。** 队列支持文字和附件，没有逐条指定模型、加速与权限的字段。提示词无法改变实际的运行权限。

**另开一个 Codex 服务写入。** 共享历史的两个进程分别管理加载状态。第二个进程报告对话未加载，恢复同一 ID 又会遇到写入冲突。强制释放可能中断其他任务。

## Consequences

已连接到原写入端的手机不必先发一条消息。分属不同服务时，手机仍会暂存并在入队前请求确认。Windows 原版桌面默认用独立的标准输入输出连接。普通启动的桌面和 Hub 不共享服务，安装新 Hub 本身不能改变已经打开的进程。需要共享时使用[联动启动](../feature/2026-12-27-codex-linked-launch.md)。

## Verification

用隔离的本地模型服务和真实 Codex 运行时测试。两个独立进程复现设置失败和写入冲突。改用同一服务的两个客户端，用临时测试连接将 E2EE 手机请求送到 Hub，手机将原对话从 GPT-6.3-Astra 低切换到 GPT-6.2-Sol 高、Fast 和项目内写入。原客户端回读一致，切换未发送消息。原客户端下一次请求携带新模型、`high` 和 `priority`。未操作用户的桌面窗口或真实项目。

[面板测试](../../../../apps/android/test/session_options_test.dart)覆盖回执显示。Rust 测试拒绝错误对话、错误模型、错误推理值、加速状态缺失以及权限不符。
