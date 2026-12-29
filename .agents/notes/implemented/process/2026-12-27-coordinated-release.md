# Agent Note: 多台开发机共用 GitHub 联合发布

Status: implemented

## Problem

从任意开发机推送都要能发版，关机后也要能补发。手机需要原签名才能覆盖安装。不同主机不一定同时在线，不能把安装顺序当作协议条件。

## Decision

[发布工作流](../../../../.github/workflows/android-auto-release.yml)在 main 推送时构建候选包，每小时第 17 分钟检查缺少的候选包，也支持手动构建。以最新正式版的补丁号加一作为下一版和 Android 构建号。自动公开改为[真机验收后手动发布](../testing/2026-12-28-release-verification.md)，正式发布任务串行执行。

仅候选包签名步骤接收仓库的 Actions Secrets `ANDROID_KEYSTORE_BASE64` 与 `ANDROID_STORE_PASS`。APK 使用 v0.1.107 对应证书签名，核对指纹、应用 ID、版本号和 Windows 清单。两个已验收的安装包、SHA-256 清单和[更新清单](../bug-fix/2026-12-27-release-download.md)齐全才公开草稿。

[Windows 更新器](../../../../scripts/update-windows.ps1)按当前用户运行，按版本从固定仓库下载并校验大小和摘要，解压到独立目录。保留配对、原目录和无关插件配置。启动校验失败恢复旧 Hub、插件路径和登录入口。更新器不在开发机上编译或发布。

## Alternatives considered

- [本机签名和手动联发](../../archived/process/2026-12-27-manual-release.md)依赖特定开发机，临时证书也无法覆盖原安装。
- 按版本号强制断开会让一台离线旧主机阻塞基本对话。按[主机能力清单](../../../../docs/glossary.md#features)判断各操作，旧连接沿用已有接口。不能确认附件支持时保留草稿，禁止降级为纯文本发送。

## Consequences

能改动 main 工作流的人能影响正式发布。正式发布不再签名，日志和包内均不需要密钥。旧 Windows 安装没有更新器，需各自[安装一次](../../../../README.md)。持续忙碌、无法确认空闲或网络失败会推迟更新。运行中的 DSH 桌面插件随其宿主下次重启加载。

## Verification

[更新测试](../../../../scripts/test_windows_update.py)隔离进程、计划任务、注册表和下载，模拟跨版升级、拒绝降级、文件损坏、切换前转忙和健康检查失败。[手机测试](../../../../apps/android/test/hub_compatibility_test.dart)覆盖能力缺失、切换主机和加密约束。
