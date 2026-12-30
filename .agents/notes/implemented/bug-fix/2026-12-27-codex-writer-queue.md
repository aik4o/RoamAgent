# Agent Note: 由持有写入权的 Codex 客户端处理手机消息

Status: implemented

## Problem

手机可以读取原对话，但第二个 app-server 无法取得已有写入权。重新建立一条带历史摘要的对话会改变身份，无法满足继续在同一条对话发送的要求。

## Decision

[适配器](../../../../crates/bridge-hub/src/codex_adapter.rs)声明实验接口能力。恢复时只有 `thread/resume` 明确报告同一 UUID 已有写入端才转入[原对话队列](../../../../docs/glossary.md#codex-queue)。手机先发时另按[桌面接收条件](2026-12-30-codex-desktop-writer.md)主动入队。把文字与原生图片输入一起交给 Codex，核对客户端消息 ID 和队列回执。原客户端自行消费，手机只为当前打开的对话刷新消息。

队列沿用原客户端设置。[原对话设置同步](2026-12-27-codex-owner-settings.md)已确认的选项不再暂存。仍有暂存选项时，Hub 在提交之前返回 412，手机显示[单次确认](../../../../apps/android/lib/screens/codex_queue.dart)。只有主机、连接、对话仍匹配且用户同意才沿用原客户端设置发送。手机覆盖值保留。

## Alternatives considered

- 强制释放另一个客户端的写入权可能中断正在运行的任务。分叉会改变对话 ID。
- 第二个进程调用 `thread/queue/start` 仍需先恢复原对话。由原客户端主动消费可保持单一写入端。
- 按列表时间戳决定何时刷新会漏掉已提交的回复，见[复盘](../../../../docs/postmortem/0009-codex-active-writer.md)。

## Consequences

排队可能需要数秒或等待上一轮结束。暂时离线的原客户端可能延后处理。旧版 Codex 缺少排队接口时保留错误提示。客户端不会自动重发之前被拒绝的草稿。
