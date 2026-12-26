# Agent Note: Antigravity 适配器仅使用公开文档化接口

Status: implemented
Archived: 2026-12-26

由 [Antigravity 本机 Connect RPC 决策](../../implemented/architecture/2026-12-26-antigravity-local-connect.md) 取代。

## Problem

在手机端对已有 Antigravity 会话继续追问时，早期实现无法直接发送消息；公开文档化的 `product.v1.ConversationService` 仅暴露 `ListConversations`、`CreateConversation`（支持携带首条消息）等标准接口，而桌面 UI 内部则存在未公开的本地语言服务 RPC 与私有 daemon 状态文件。需要明确适配层的技术与安全边界。

## Decision

[`crates/bridge-hub/src/antigravity_adapter.rs`](../../../../crates/bridge-hub/src/antigravity_adapter.rs) 仅使用公开、文档化的接口。`product.v1.ConversationService` 使用标准本地认证配置（由 `~/.agent-bridge/antigravity-live.env` 提供，被 [`start-hub-silent.vbs`](../../../../start-hub-silent.vbs) 加载）。

- 已有会话的追问遵循 [Sidecar 原对话发送决策](../feature/2026-12-26-antigravity-sidecar-send.md)，该决策取代携带上下文调用 `CreateConversation` 的续接方案。
- **严禁**读取 Antigravity 私有 `daemon/hub_*.json` 状态文件或调用未公开的内部 `LanguageServerService/SendUserCascadeMessage` RPC。

## Alternatives considered

- **读取 `daemon/hub_*.json` 并调用未公开内部 RPC `SendUserCascadeMessage`**：虽然能在同一 `cascadeId` 原地追加消息，但依赖读取内部私有进程状态与 CSRF 令牌并调用未公开内部接口，既突破宿主权限与接口边界，也会随内部版本升级无预警失效，已明确否决。
- **完全禁止在手机端追问 Antigravity 会话**：会导致已有会话彻底只读，破坏移动端远程操控的核心闭环，不可接受。

## Consequences

- Hub 不依赖内部进程状态。对话管理和原对话发送分别受本机服务配置与 Sidecar 可用性约束。
