# 防御性模式清单（Defensive Patterns）

本清单汇总本项目踩坑沉淀下来的 Review 硬性检查项。改动以下任一领域前，先按表核对对应条目；每条规则尽量绑定真实事故复盘或自动化门禁。

## 一、Windows 进程生命周期与代理环境

1. **禁止在短期 Shell 会话中直接拉起常驻守护进程**
   - **要求**：部署或重启 `agent-bridge-hub.exe`、`cloudflared.exe` 必须通过 WMI `Win32_Process.Create` 调用 `wscript.exe "E:\远程agent控制软件\start-hub-silent.vbs"` 脱离当前终端 Job Object。
   - **防什么坑**：终端退出时 Windows 会自动杀死其 Job Object 下全部子进程，导致 Hub 或隧道假启动。详见 [事故复盘 0001](postmortem/0001-windows-job-object-kills-background-hub.md)。
2. **后台原生进程必须显式透传系统代理且排除回环地址**
   - **要求**：Rust `reqwest` 与 Python 网络调用不会自动继承 Windows IE/系统注册表代理；`start-hub-silent.vbs` 必须读取代理并设置 `HTTP_PROXY`、`HTTPS_PROXY`，同时设置 `NO_PROXY=127.0.0.1,localhost`。
   - **防什么坑**：外网寻址（`ntfy.sh`）静默失败，或本机回环请求被错误绕道代理。详见 [事故复盘 0002](postmortem/0002-proxy-not-propagated-breaks-rendezvous.md)。
3. **PowerShell 清理进程时必须过滤进程名并排除自身 `$PID`**
   - **要求**：按命令行匹配杀进程（如清理 `voice_asr_worker.py`）时必须先限定 `Name LIKE 'python%'`，绝不能全量扫描命令行字符串。
   - **防什么坑**：脚本自身命令行也包含目标关键字，导致脚本把自己杀掉并返回 `-1`。

- [更新器](../scripts/update-windows.ps1)下载前和切换前均核对本机 Hub。请求超时、仍在生成、有待审批项或进程归属变化时保留旧进程。校验失败不启动新包，启动失败恢复旧入口。用[隔离测试](../scripts/test_windows_update.py)覆盖这些分支。

## 二、WebSocket 协议、E2EE v2 与并发顺序

4. **有序流式帧严禁按帧 `tokio::spawn` 竞态抢锁**
   - **要求**：像 `voice.start` → `voice.chunk` → `voice.stop` 这样强依赖到达顺序的帧，必须通过单连接 `mpsc::unbounded_channel` 交给单一消费者任务按 FIFO 顺序处理，而不是每帧各自 `tokio::spawn`。
   - **防什么坑**：尾帧 `voice.stop` 抢在最后一个 `voice.chunk` 之前拿到 Worker 锁，导致句尾吞字。
5. **E2EE v2 连接严禁静默降级明文**
   - **要求**：握手失败、解密失败或序号回退必须丢弃帧或直接断开重连，不得回退解析明文。
6. **高开销初始化不得阻塞启动握手或事件循环**
   - **要求**：耗时超过 1 秒的模型加载或全量快照构建必须放入后台任务，先回报进程/连接就绪并在未就绪时返回明确软错误（如“模型预热中”），绝不能让上游把慢加载误判为进程假死并反复重启。详见 [事故复盘 0003](postmortem/0003-voice-worker-startup-timeout-loop.md)。

## 三、Android 移动端 UI 与列表状态

7. **聊天历史分页必须使用反向列表 + 冷却防抖**
   - **要求**：长会话列表使用 `ListView.builder(reverse: true)`，加载更早历史时需配合 `_olderLoadArmed` 复位阈值与冷却窗口，绝不能在顶部插入新数据后触发滚动位置跳底或连续多页雪崩拉取。详见 [反向分页列表决策](../.agents/notes/implemented/bug-fix/2026-12-26-reverse-message-list-pagination.md)。
8. **窄屏标签与名称禁止横向硬挤**
   - **要求**：徽章/标签（如“免费”“免注册”）较多时置于主标题下方独立换行，避免标题在手机竖屏被压成单字竖排。
9. **不依赖 Google GMS 服务做核心能力**
   - **要求**：核心语音识别、扫码与推送不强依赖 Android `SpeechRecognizer` / Google Play Services，确保华为/鸿蒙等无 GMS 设备完整可用。
   - **通知回归**：保留两条通知，回收后台进程后点第一条，在设置页切到后台，再点第二条。核对两次的对话和消息，检查主页面没有重复实例。见[复盘 0013](postmortem/0013-notification-task.md)。

## 四、第三方 Agent 集成与代码改动规范

10. **限制第三方 Agent 的调用范围**
    - **要求**：遵守[接口边界](../AGENTS.md)。[Antigravity 本机 RPC](../.agents/notes/implemented/architecture/2026-12-26-antigravity-local-connect.md) 必须限定回环地址，禁用代理和重定向。发送结果不明时禁止自动重试或另建对话。
    - **自动发现**：按[进程与版本校验规则](../.agents/notes/implemented/architecture/2026-12-26-antigravity-discovery.md)匹配同一实例的端口和令牌。校验失败时不得沿用旧令牌。
    - **验证后台环境**：通过 Windows 静默启动入口和测试终端分别验证 OpenCode，持续观察至少一分钟，检查后续列表刷新及手机状态。勿对写入操作做盲重试。见[复盘 0008](postmortem/0008-opencode-background-sync.md)。
    - **只读与隔离**：读取 Codex 选项用 `thread/read`，不要在查询时申请写入权。入队须核实[同一对话写入冲突](postmortem/0009-codex-active-writer.md)或[桌面接收条件](postmortem/0021-codex-desktop-writer.md)。Hub 主动交还写入权时核对实际卸载状态。提交结果不明时禁止自动重发。验证第三方 CLI 时先用隔离配置和过期的模拟记录检查启动副作用。Claude Code 子进程须覆盖本次启动的历史保留期。见复盘 [0006](postmortem/0006-session-options-writer.md) 和 [0007](postmortem/0007-cli-retention.md)。
11. **严禁顺手格式化无关代码**
    - **要求**：遵守用户全局铁律，提交的 Diff 只包含完成当前任务所需的最小行集合，禁止执行全局 `dart format` / `cargo fmt` 改动无关代码。
12. **公开示例使用虚构的主机名和域名**
    - 配对提示、文档和测试使用通用设备名与 `example.com` 下的示例地址。发布前分别检查源码、发布说明和解包后的文件，核对是否含真实主机名、域名或本机凭证。检查结果只记录命中文件和数量。见[复盘 0016](postmortem/0016-public-examples.md)。
