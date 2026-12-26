# 事故复盘 0001：Windows 终端 Job Object 连带杀掉后台 Rust Hub 与隧道进程

## 30 秒摘要（Executive summary）

在自动化命令会话中直接启动 `agent-bridge-hub.exe` 或 `cloudflared.exe` 后，命令内健康检查显示成功，但命令一结束手机立刻完全断连。根因是 Windows 终端/工具宿主为每次命令创建了带 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` 的 Job Object，命令退出时内核连带终止了整棵子进程树。现已统一改为通过 WMI `Win32_Process.Create` 拉起 [`start-hub-silent.vbs`](../../start-hub-silent.vbs) 脱离 Job Object，并写入 [防御性模式 #1](../defensive-patterns.md)。

## 根因机制

- 即使在 PowerShell 中使用 `Start-Process -WindowStyle Hidden`，新进程默认仍继承父进程的 Windows Job Object。
- 当短期命令进程结束时，宿主关闭 Job 句柄，系统立即强杀所有归属该 Job 的常驻进程（包括 Hub 与隧道）。

## 为什么当时没拦住

- 部署脚本只在**同一条命令结束前**检测了 `/api/v1/health`，此时 Job 尚未关闭，因而返回了“假成功”。
- 当时没有约定“常驻进程脱离会话拉起”的标准模板。

## 新增护栏

- **标准启动方式**：所有常驻服务统一通过 WMI `Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = 'wscript.exe "E:\远程agent控制软件\start-hub-silent.vbs"' }` 脱离当前 Job Object 启动。
- **文档硬规矩**：已固化至根级 [`AGENTS.md`](../../AGENTS.md) 不可逾越红线与 [防御性模式清单 #1](../defensive-patterns.md)。
