# Agent Note: 按主机选择桌面端与 CLI

Status: implemented

## Problem

只在手机上过滤列表会让主机继续读取用户已关闭的 Agent。桌面端与 CLI 的会话归属也不统一，直接再连三份适配器会让同一对话被重复订阅，甚至把回复送到另一端。

## Decision

[主机连接管理](../../../../crates/bridge-hub/src/connections.rs) 接收配对手机提交的原值和目标值。原值过期或检测到该 Agent 仍在生成时拒绝切换。保存后停止原连接并更新所有手机，不关闭用户自己打开的应用。初次启动保留桌面连接，独立 CLI 默认关闭。

- 侧栏改选另一款 Agent 时打开该软件的新对话，已有对话仍绑定原 Agent。输入框按主机、软件和项目恢复草稿与未发送的选项。选择“全部”只取消过滤。
- Codex 共用线程库。Windows 同机的独立 CLI 和桌面端可能返回不同的模型目录，优先选用当前用户注册的桌面包内的运行时。保留显式路径覆盖，不在手机端硬编码模型名。桌面列表与 CLI 的 `cli`、`exec` 来源分开查询，避免某端占满首页。合并时同一线程只交给一个 app-server 处理。
- DSH 的原生桌面端和命令行共享会话。Hub 在 CLI 模式用 `dsh web --no-open` 启动回环服务，以独立配置补丁加载同一个插件。总线只接纳选中的一端。
- [Antigravity CLI](../../../../crates/bridge-hub/src/agy.rs) 的 ACP 列表和历史独立于桌面。独立标识可隔离手机草稿、订阅与附件索引。
- [OpenCode 与 Cursor CLI](../../../../crates/bridge-hub/src/agy.rs) 各自通过 ACP 列出、加载和发送对话。只采用当前进程提供的 ID。Cursor 的本地桌面历史不能据此直接续写，界面不提供未支持的删除操作。OpenCode 的模型和模式通过配置选项回执确认。冷启动曾导致首次列出会话超时。Hub 托管的 OpenCode 进程关闭自动更新和在线模型目录抓取，初始化及首次列出会话最多各等 45 秒。交互请求的时限不变，不自动重发消息。进程从独立目录启动，真正的对话仍传入用户选择的项目。后台列举允许漏过一次，参见[复盘 0008](../../../../docs/postmortem/0008-opencode-background-sync.md)。
- [Claude Code 与 Pi](../../../../crates/bridge-hub/src/local_cli.rs) 读取本机 JSONL。Claude 按完整 UUID 恢复，Pi 按原始文件和当前分支读取。手机删除时只移动已核对过的会话文件到主机回收目录。Pi 默认禁用工具，扩大权限须由手机确认。

## Alternatives considered

DSH 的 ACP 接口能恢复对话，但本机版本无法回放完整消息历史。保留插件可复用消息、附件和审批处理。未同时注册两个 DSH 写入端，以避免同一会话并行写入。避免把 Cursor 桌面聊天内容转发到新 CLI 对话，防止上下文外泄和重复计费。

## Consequences

切换作用于同一台电脑的所有配对设备，启动参数的禁用限制仍然有效。CLI 使用电脑现有登录环境。关闭连接只停止 Hub 托管的任务。`agy` 的 `session/close` 只释放会话。Windows 上它仍会占用已加载的数据库文件。手机确认删除时，Hub 等待所有 CLI 对话空闲，仅重建自己托管的 ACP 连接，然后用 `agy conversations clean` 传入已登记的单个完整 UUID，不按前缀、日期或大小批量清理。
