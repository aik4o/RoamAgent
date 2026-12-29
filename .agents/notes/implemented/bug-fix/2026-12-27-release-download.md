# Agent Note: 从固定的 GitHub Releases 地址检查和下载更新

Status: implemented

## Problem

[匿名 API 限流](../../../../docs/postmortem/0010-release-rate-limit.md)使 Windows 在发布包可下载时仍查不到新版。手机还把请求失败显示为已是最新版。用户需要两端在匿名额度耗尽时仍能发现和下载更新，且无需配置个人令牌。

## Decision

[联合发布](../process/2026-12-27-coordinated-release.md)从已签名的 APK 和 Windows ZIP 生成 `update.json`，包含版本标签、更新说明、文件大小和 SHA-256。[手机](../../../../apps/android/lib/services/app_updater.dart)和 [Windows](../../../../scripts/update-windows.ps1) 从[固定地址](https://github.com/aik4o/RoamAgent/releases/latest/download/update.json)读取清单。

只接受正式版标签。客户端用固定仓库、`releases/download/<标签>/` 和各自的文件名拼接链接，忽略外部提供的下载地址。下载后核对大小与摘要，失败时保留旧版。手机手动检查失败时提示重试。

### 手机端更新提示

联合版本号也会因电脑端或文档改动递增。手机自动检查额外比较工作流写入 APK 的 `ANDROID_REVISION` 和清单中 APK 的 `revision`。两者由目标提交的 `apps/android` 目录和[发布工作流](../../../../.github/workflows/android-auto-release.yml)的 Git 对象编号共同计算。两端标识有效且相同才跳过自动提示。手动检查仍可安装，并提示手机端代码未变。标识缺失、无效或不同时仍按版本检查，安装包大小及 SHA-256 校验独立执行。

说明在弹窗内滚动，进度、校验状态及错误固定在操作区上方。自动和手动检查共用一个弹窗，下载期间忽略重复点击。安装器接手后关闭弹窗。需要安装来源权限时，用户授权后主动重试并复用已校验文件。

## Alternatives considered

**只替换安装包地址。** Windows 原本就会拼接 ZIP 链接，查询版本的匿名请求仍会被限流。

**始终下载 latest 下的安装包。** 若检查后恰好发布新版，安装包可能与已展示的版本及摘要不一致。固定标签让一次更新始终指向同一版。

**只比较相邻两次发布。** 跳过若干版本的手机可能漏掉中途的 Android 改动。比较本机实际携带的标识可保留跨版更新。APK 摘要还会受版本号变化影响，不适合判断手机代码是否变化。

## Consequences

每次查更新对匿名 REST 接口的请求由一次降为零。GitHub 发布页和文件分发服务仍须可达。旧客户端升级前仍沿用旧方式，遇到限流时可从[发布页](https://github.com/aik4o/RoamAgent/releases/latest)手动安装。摘要能发现损坏，发布仓库本身仍须可信。

标识代表仓库输入，不保证构建产物逐字节相同。仅改手机测试或工作流也可能触发提醒。外部工具链修复需要强制推送手机更新提示时，应同步更新仓库内的构建配置。首次升级到支持此标识的版本仍需正常安装。GitHub 下载的 APK 由系统安装器处理，[Google Play 保护机制](https://developers.google.com/android/play-protect/warning-dev-guidance)可能建议扫描未识别的应用。当前没有证据能将设备上每次提示归因于签名或某个权限，应用不干预扫描。

## Verification

[弹窗回归](../../../../apps/android/test/app_updater_test.dart)在 360×640 和 640×320 屏幕上用 120 行说明复现进度不可见，修复后检查滚动前后进度坐标、错误位置、重复点击和安装授权重试。按新规则回放 Git 历史，v0.1.120 到 v0.1.121 标识变化，v0.1.121 至 v0.1.123 相同。该回放不代表历史包中已有标识。

Android 10 实体手机用独立包名、测试签名和 USB 本地更新源测试。模拟相同步骤中的两种清单，标识相同仅手动检查弹窗，标识不同自动提示。下载 33.5 MB 测试 APK，滚动 60 条说明时，三次截图的进度条均位于纵坐标 1898 至 1917 像素。授予安装来源权限后再次点击，全程只有一次 APK 下载。系统安装器显示未发现风险，随后 Google Play 提示未检测过该测试应用并建议扫描。该结果不能推断正式包每次触发的原因。

[Windows 测试](../../../../scripts/test_windows_update.py)和[手机测试](../../../../apps/android/test/app_updater_test.dart)验证固定地址、跨版本判断和损坏拒绝。手机模拟 HTTP 403 后显示检查失败。用 v0.1.110 的两个正式包执行工作流中的清单生成代码，大小和摘要均与文件一致。PowerShell 5.1 实际从 latest 下载校验文件并核对指定版本的 ZIP。未主动耗尽 GitHub 额度。
