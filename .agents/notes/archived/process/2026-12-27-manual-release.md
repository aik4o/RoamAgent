# Agent Note: 本地签名与多端联合发布

Status: implemented
Archived: 2026-12-27

现行发布流程见[联合发布决策](../../implemented/process/2026-12-27-coordinated-release.md)。

## Problem

缺少固定签名配置时，GitHub 托管构建使用临时调试证书。Android 拒绝用不同签名覆盖已安装应用。手机与 Hub 需要一起更新时，也需要同一版本的下载入口。

## Decision

主分支最新提交带 `[manual-release]` 时，[Android 工作流](../../../../.github/workflows/android-auto-release.yml)仍执行检查、测试和构建，仅跳过自动创建 Release。发布者沿用工作流的版本号和提交号，用已核对的本机签名打包，核验后将 APK 和 Windows 包放入同一个 Release。普通推送的行为不变。

## Alternatives considered

- 先发布临时签名 APK 再替换，手机可能下载到无法覆盖的包。
- 跳过整个工作流会丢失独立构建验证。

## Consequences

手动发布需核对标签指向、构建号、APK 签名和附件校验值。与旧版证书不同的设备无法直接覆盖安装。
