# Agent Note: 桌面持有主对话时从手机创建 Codex 侧边聊天

Status: implemented

## Problem

[侧边聊天](../feature/2026-12-27-codex-side-chats.md)可在手机查看和续聊，但用户最常使用的主对话通常由独立的桌面进程持有，空闲时也会拒绝新建。要求用户回到电脑操作使远程入口失去作用。触发条件见[复盘](../../../../docs/postmortem/0014-codex-side-writer.md)。

## Decision

[创建入口](../../../../crates/bridge-hub/src/codex_adapter/side_chats.rs)优先调用原生附属分支接口。仅在明确收到同一主对话的写入冲突、运行时为 0.180 系列且本地分页存储结构匹配时，使用[本地兼容路径](../../../../crates/bridge-hub/src/codex_adapter/side_chats/local_fork.rs)。Hub 请求 Codex 创建继承上下文的分支，推迟目标自动续跑，释放该分支后核对回执、文件、时间、账号和空记录。主对话正在生成时，允许 Codex 自动追加的中断标记对。期间普通快照等候关联结束。

Hub 只给本次新分支的首行增加 `attached_thread`，并在 SQLite 事务中设置同一分支的 `attached_thread_parent_id`。原子替换文件后提交事务。提交失败且文件仍匹配、没有其他写入端时恢复原字节。成功后从 Codex 读回归属再返回手机，首次发送时按原流程恢复对话。

## Alternatives considered

- 单改索引时原生列表能列出，但单独读取和恢复时缺少归属。单改首行时列表找不到。
- 用普通分支代替侧聊会混进主列表。按标题推测归属或复制消息，无法保证不同客户端看到同一关系。
- 启动共享服务需要改变用户的桌面启动方式。保留独立进程，主对话的写入权始终归原客户端。

## Consequences

兼容路径依赖 Codex 本地存储格式。未核实的运行时仍走原生接口。回执不明时停止创建，避免重复。核验失败可能留下普通空分支，不自动删除。文件和 SQLite 无法跨介质原子提交，进程在两次提交间被强杀仍可能留下未完成的关联。

## Verification

Windows 使用两个独立的 Codex 0.180.0-alpha.5.1 进程、隔离目录、模拟模型、临时 Hub 和 Android 加密客户端测试。旧版返回 500。修复后主对话空闲和生成中各创建一条，刷新和两轮发送均通过，模型收到继承的上下文。桌面读回两条侧聊，普通列表仅含主对话，主回复正常完成。原生存储实验另用新进程验证重新读取与续聊。[单元测试](../../../../crates/bridge-hub/src/codex_adapter/side_chats/local_fork/tests.rs)覆盖错误分类、内容与归属、写入冲突及提交失败恢复。未在用户真实对话上创建或发送，未模拟断电。
