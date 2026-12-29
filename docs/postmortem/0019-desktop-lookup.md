# 事故复盘 0019　手机首发被旧 Codex 拒绝

## 30 秒摘要

[候选构建 52470649072](https://github.com/aik4o/RoamAgent/actions/runs/52470649072) 覆盖安装后，真机保留了配对，公网直连回执从 0 变为 2。电脑只创建一个测试对话，记录一条用户消息，随后返回模型不可用。手机仍显示空对话。该包停止发布。

## 根因

手机触发的实际写入端为 0.160，独立桌面端为 0.180。同一账号、同一模型下，前者返回 400，后者完成回复。网关原先只给 PowerShell 五秒查找桌面版，超时会选用 CLI。在这台电脑上同一查询单独测得 17.8 秒。未采集故障时该子进程的耗时。

手机只把回合错误写入连接错误字段，连接正常时聊天页看不到原因。用户事件未显示时，有限次数的回读也可能先于历史可见时间结束。没有采集该轮所有事件的精确到达顺序。

## 漏检原因

浏览器心跳、模拟模型和一次成功的提交回执均无法确认实际写入端能完成模型调用。单测里的延迟历史最终可读，未覆盖回执成功后长时间空白的界面。

## 修复与护栏

[桌面探测](../../crates/bridge-hub/src/codex_adapter.rs)优先使用 Windows [当前用户包查询](https://learn.microsoft.com/en-us/windows/win32/api/appmodel/nf-appmodel-getpackagesbypackagefamily)和[安装路径查询](https://learn.microsoft.com/en-us/windows/win32/api/appmodel/nf-appmodel-getpackagepathbyfullname)。有桌面版的机器可单独运行 `cargo test --locked --workspace resolves_registered_desktop_without_powershell -- --ignored --nocapture`。

[首条消息测试](../../apps/android/test/codex_queue_test.dart)检查确认后的本地显示、真实历史接替和离开对话。[事件测试](../../apps/android/test/reconnect_test.dart)检查相同对话标识在不同 Agent 之间的错误隔离。真机复测需对照电脑实际记录的客户端版本，并核对原对话文字与回复次数。
