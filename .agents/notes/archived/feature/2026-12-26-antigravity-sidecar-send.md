# Agent Note: Antigravity 通过 Sidecar 在原对话发送用户消息

Status: implemented
Archived: 2026-12-26

由 [Antigravity 本机 Connect RPC 决策](../../implemented/architecture/2026-12-26-antigravity-local-connect.md) 取代。

## Problem

用最近几条消息拼接提示词再创建「续:」对话会丢失完整上下文，改变对话 ID 和手机订阅目标。追问需要以用户身份写入选中的桌面对话。

## Decision

沿用[公开接口边界](../architecture/2026-12-26-antigravity-documented-api-boundary.md)，用 Antigravity 的[官方 Sidecar CLI](https://antigravity.google/docs/sidecars/#agentapi)。桌面端 2.43.1 的 `agentapi send-message --help` 明确提供仅限 Sidecar 的 `--as-user`。由桌面端选择默认模型，无需固定模型 ID。

仅在 CLI 成功且回执指向请求的对话时确认发送。Hub 回复 `{"ok":true}`，手机继续订阅原对话。超时或回执异常时提示核对记录，禁止自动重发或创建替代对话。

## Alternatives considered

- 携带摘录调用 `CreateConversation` 会分裂对话，仅保留显式新建时的首条消息功能。
- [CLI 导入](https://antigravity.google/docs/search/)创建副本，[ACP](https://antigravity.google/docs/ide/extensions/acp/) 无法恢复桌面端会话。
- 直接把用户文本交给 Windows 批处理入口会触发命令行展开。Sidecar 只接受原生可执行文件或已知的官方启动器格式，以独立参数传递原文。

## Consequences

每台 Windows 主机需要[安装并启用 Sidecar](../../../../README.md)。命名管道凭证在每次启动时更新，保存在当前用户的 `~/.agent-bridge/` 下。CLI 受 Windows 命令行长度限制，过长消息整体拒绝。
