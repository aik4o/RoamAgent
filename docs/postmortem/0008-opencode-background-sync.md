# 事故复盘 0008：OpenCode 连接成功后在后台掉线

## 30 秒摘要（Executive summary）

Windows 预览版启动 OpenCode 后一度在线，随后手机报告 `session/list` 超时。手动重连只能短暂恢复。

## 根因机制

[静默启动脚本](../../start-hub-silent.vbs) 将系统代理转换为子进程环境变量。在同一台电脑上用同一个 OpenCode 程序循环读取列表，加入自动设置的 `HTTPS_PROXY` 后可以复现超时，只设置 `HTTP_PROXY` 时连续六次读取成功。原来的 Hub 在一次后台读取超时后就结束整个适配器。OpenCode 内部阻塞的位置尚未确认。

## 为什么当时没拦住

测试终端没有启动脚本注入的变量，首次连接和读取列表都能成功。只延长初始化的等待时间无法覆盖后续轮询。

## 新增护栏

[CLI 启动](../../crates/bridge-hub/src/cli.rs) 只为 OpenCode 移除脚本标记的自动 HTTPS 代理，用户预设的值继续生效。[ACP 后台刷新](../../crates/bridge-hub/src/agy.rs) 保留上一次列表，连续两次超时才报告掉线，不重试发送、删除和审批。验证时按[防御性模式](../defensive-patterns.md)对照两种启动环境。
