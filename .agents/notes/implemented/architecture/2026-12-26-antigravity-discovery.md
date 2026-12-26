# Agent Note: Windows 自动发现 Antigravity 本机服务

Status: implemented

## Problem

反重力重启会更换监听端口或认证令牌。同一版本可残留多份旧记录，启动时固定的连接信息会失效。项目维护者要求在运行时识别当前实例，取代[固定配置方案](2026-12-26-antigravity-local-connect.md)。

## Decision

[发现模块](../../../../crates/bridge-hub/src/antigravity_adapter/discovery.rs) 仅读取当前用户 Antigravity 数据目录下的 `daemon/hub_<端口>.json`。仅对 Windows 已确认正在监听 `127.0.0.1` 且进程路径属于所选 Antigravity 安装的端口读取记录。文件名、`httpPort`、监听 PID、`lsVersion` 与桌面程序文件版本须匹配。多条有效记录先按版本、再按修改时间择新。

每次请求重新匹配，以同一条记录的端口和令牌连接。令牌只在本机内存中使用，不记录、不写回配置、不发往手机。模型查询后若连接变化，取消本次发送。自动发现无匹配时允许读取本机历史，写操作返回错误。手动连接优先级见 [README](../../../../README.md)。

## Alternatives considered

- 只按修改时间或 PID 选择无法排除端口复用、PID 复用和同版本残留文件。
- 校验失败后使用启动时的旧配置可能把令牌交给错误进程。
- 只在 Hub 启动时扫描无法应对桌面端单独重启。

## Consequences

Hub 通过系统 API 获取本机监听和版本信息，阻塞操作放在工作线程。发现规则依赖 Windows 版安装布局与记录格式，版本或路径不匹配时会拒绝连接。
