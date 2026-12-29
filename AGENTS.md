# AGENTS.md

RoamAgent（AgentBridge）是面向电脑原生桌面 AI Agent 的移动端双向控制网关。修改代码前先读 [架构总图](docs/architecture.md) 与 [术语表](docs/glossary.md)；修改文档与决策记录必须遵守 [文档标准](docs/AGENTS.md) 与 [Agent Notes 规范](.agents/notes/README.md)。

## 不可逾越红线

- **改动范围**：用户明确要求的改动和必要的小修可直接做。超出要求的大改必须先说明原因、范围和影响，征得用户同意后再动手。
- **严禁调整或格式化无关代码**：仅做最小化精准改动，绝不对未修改的代码行重新排版、重排导入或全局格式化。
- **桌面 Agent 接口**：本项目长期允许使用公开和未公开接口，无需按接口或用途另行授权。遵守身份验证与用户权限边界，保护凭证，按[防御性模式清单](docs/defensive-patterns.md)处理本机通信。
- **严禁明文降级 E2EE v2**：已协商 E2EE v2 的 WebSocket 与 RPC 通道禁止回退明文，且必须严格校验单调递增序号防重放。
- **严禁提交凭证与密钥**：`~/.agent-bridge/` 下的配对密钥、Tunnel Token、`voice_polish.json` API Key 及 `antigravity-live.env` 绝不写入仓库。
- **Windows 后台进程脱离拉起**：重启或部署 `agent-bridge-hub.exe`、`cloudflared.exe` 时，必须通过 WMI `Win32_Process.Create` 拉起 `start-hub-silent.vbs`，避免被终端 Job Object 连带终止，详见 [事故复盘 0001](docs/postmortem/0001-windows-job-object-kills-background-hub.md)。

## 代码与变更审查前必读

修改网关路由、WebSocket 协议、隧道穿透、Android 状态管理、子进程生命周期或语音管线前，先读 [防御性模式清单](docs/defensive-patterns.md)。

## 仓库布局

```text
crates/bridge-protocol/    Rust 共享多 Agent 协议类型
crates/bridge-hub/         Rust Hub（HTTP/WS 网关、E2EE v2、配对、穿透、Agent 适配、语音服务）
packages/dsh-bridge-plugin/ DeepSeek Harness 原生 Cordis 插件（TypeScript）
apps/android/              Flutter Android 移动端（含原生 16kHz PCM 录音通道）
scripts/                   本地语音 ASR Worker、文档检查与候选包验收脚本
docs/                      现行架构、术语表、防御模式、事故复盘与文档标准（docs/AGENTS.md）
.agents/notes/             架构与功能决策记录：为什么改、否决了什么方案（.agents/notes/README.md）
```

## 常用构建与验证命令

按[功能表](docs/agent-feature-matrix.md)复现并补回归测试，发布前做[候选包真机验收](docs/release-verification.md)。

改动完成后只跑与改动面匹配的验证，并如实报告实际执行过的命令：

```powershell
# Rust Hub 编译与测试
cargo test --workspace
cargo build --release --bin agent-bridge-hub

# DeepSeek Harness 插件构建与测试
pnpm --filter @agent-bridge/dsh-bridge-plugin test

# Android 静态检查、回归与打包
Push-Location apps/android
flutter analyze
flutter test
Pop-Location
.\build-android-apk.ps1

# 发布流程离线测试
python scripts/test_release_gate.py

# 文档门禁（改动任何 Markdown 或 AGENTS.md 后必跑）
python scripts/verify_docs.py
```

## 文档同步触发规则

- **改动当前架构、端口、协议或模块职责**：同步更新 [docs/architecture.md](docs/architecture.md)。
- **引入新领域概念或重命名核心术语**：先登记到 [docs/glossary.md](docs/glossary.md)，全仓统一用词。
- **做出有取舍的设计决策或否决某技术路线**：同一次提交新增或更新 `.agents/notes/`（纯样式微调或机械改动免写）。
- **修完隐蔽、高代价或系统性 Bug**：补充一篇 `docs/postmortem/` 复盘，并把新护栏沉淀到 [docs/defensive-patterns.md](docs/defensive-patterns.md) 或自动化测试。
- **用户提出的优化与后续更正**：按[记录规范](.agents/notes/README.md)在同一改动中更新对应主题。交付前逐项核对为什么改、怎么改、放弃了什么、实际效果和代价，注明验证依据与未验证项。不得收录私聊原文、设备标识或密钥。
- **用户可感知的功能新增、修复或破坏性变更**：当次同步追加到 [CHANGELOG.md](CHANGELOG.md) 的 `Unreleased` 段落。
