# GitHub 匿名 API 限流阻断查更新

## 30 秒摘要

Windows 检查更新时收到 HTTP 403，响应明确报告 API 额度耗尽。发布包仍然存在。手机的检查逻辑也依赖同一路径，且会把请求失败显示成已经是最新版。

## 根因

两端都先请求 GitHub REST 的最新版本接口。Windows 即使已知仓库和文件名，仍需从该响应取版本和摘要。共享出口的匿名请求额度用尽后，客户端在下载前就停止。

## 为什么没拦住

旧测试直接返回成功的版本信息，只检查拿到版本后的安装过程。手机只测试了版本比较，未区分请求失败和没有新版本。

## 护栏

[Windows 隔离测试](../../scripts/test_windows_update.py)和[手机测试](../../apps/android/test/app_updater_test.dart)仅接受[固定的清单与安装包地址](../../.agents/notes/implemented/bug-fix/2026-12-27-release-download.md)，覆盖错误摘要。手机还用 HTTP 403 验证失败提示。
