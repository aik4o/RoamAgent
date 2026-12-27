# Agent Note: 从固定的 GitHub Releases 地址检查和下载更新

Status: implemented

## Problem

[匿名 API 限流](../../../../docs/postmortem/0010-release-rate-limit.md)使 Windows 在发布包可下载时仍查不到新版。手机还把请求失败显示为已是最新版。用户需要两端在匿名额度耗尽时仍能发现和下载更新，且无需配置个人令牌。

## Decision

[联合发布](../process/2026-12-27-coordinated-release.md)从已签名的 APK 和 Windows ZIP 生成 `update.json`，包含版本标签、更新说明、文件大小和 SHA-256。[手机](../../../../apps/android/lib/services/app_updater.dart)和 [Windows](../../../../scripts/update-windows.ps1) 从[固定地址](https://github.com/aik4o/RoamAgent/releases/latest/download/update.json)读取清单。

只接受正式版标签。客户端用固定仓库、`releases/download/<标签>/` 和各自的文件名拼接链接，忽略外部提供的下载地址。下载后核对大小与摘要，失败时保留旧版。手机手动检查失败时提示重试。

## Alternatives considered

**只替换安装包地址。** Windows 原本就会拼接 ZIP 链接，查询版本的匿名请求仍会被限流。

**始终下载 latest 下的安装包。** 若检查后恰好发布新版，安装包可能与已展示的版本及摘要不一致。固定标签让一次更新始终指向同一版。

## Consequences

每次查更新对匿名 REST 接口的请求由一次降为零。GitHub 发布页和文件分发服务仍须可达。旧客户端升级前仍沿用旧方式，遇到限流时可从[发布页](https://github.com/aik4o/RoamAgent/releases/latest)手动安装。摘要能发现损坏，发布仓库本身仍须可信。

## Verification

[Windows 测试](../../../../scripts/test_windows_update.py)和[手机测试](../../../../apps/android/test/app_updater_test.dart)验证固定地址、跨版本判断和损坏拒绝。手机模拟 HTTP 403 后显示检查失败。用 v0.1.110 的两个正式包执行工作流中的清单生成代码，大小和摘要均与文件一致。PowerShell 5.1 实际从 latest 下载校验文件并核对指定版本的 ZIP。未主动耗尽 GitHub 额度。
