# RoamAgent（漫游 Agent）

> **Unified mobile remote control for native desktop AI Agents — real-time bidirectional sync, remote wake-up, zero-lag long sessions, and context-aware voice input.**
>
> **统一手机端实时双向控制电脑原生桌面 AI Agent —— 告别笨重的远程桌面与割裂的多软件，装进口袋随时掌舵。**

---

## Why RoamAgent? / 为什么做 RoamAgent？

Most existing remote coding tools only wrap CLI/SSH terminals. **RoamAgent** is built specifically for **native desktop GUI AI Agents** — when you create a project, start/rename/delete a chat, or send a prompt on your phone, your desktop client reflects it live in real time:

- **Unified Multi-Agent Sync（一端统管多款原生桌面 Agent）**
  - **DeepSeek Harness** — In-process Cordis desktop plugin (`packages/dsh-bridge-plugin`) with live session/workspace sync, streaming deltas, and tool approval cards.
  - **OpenAI Codex Desktop (GPT)** — Built-in Rust adapter over official `codex app-server --stdio` + shared `~/.codex` projects & threads.
  - **Antigravity（反重力）** — Built-in Rust adapter with paginated transcripts and in-place user messages via local Connect RPC.
- **Invisible Rust Background Hub（无感 Rust 后台服务 + 远程唤醒）**
  - Rust Hub with an optional Codex relay (`crates/bridge-hub`) running silently on Windows startup (<20 MB RAM, no extra desktop window).
  - **Remote Launch**: Even when a desktop Agent isn't open yet, tap **Launch（启动）** on your phone to wake up the native desktop app on your PC.
- **Zero-Lag Long Conversations（长会话零卡顿）**
  - Paginated message window (15 / 25 / 50 messages per page, on-demand expansion for large tool outputs) + ultra-compact collapsible thinking & tool bars so main Markdown responses stay front and center.
- **Two-Stage Context-Aware Voice Input（两阶段本地上下文智能语音输入，中 / 英 / 日）**
  - **Stage 1 (Live while speaking)**: Ultra-low-latency local `SenseVoiceSmall` (`sherpa-onnx`) streams words directly into the input box as you talk (~300–500 ms).
  - **Stage 2 (Post-stop smart polish)**: Automatically refines speech using `faster-whisper` (`small`) with live conversation `initial_prompt` + Pinyin/English fuzzy context matching so misheard technical terms and homophones are fixed automatically.
- **Multi-Host & Multi-Terminal（多台电脑一键切换 + 多终端同时在线）**
  - Scan a QR code once (or paste a pairing URI) to persist multiple PCs (e.g., Desktop + Laptop) with 1-tap switching and automatic reconnect on app/hub restart.
  - Supports USB (`adb reverse`), LAN Wi-Fi, and **Tailscale** (`100.64.0.0/10` auto-detected) for secure 4G/5G remote access without self-hosting a relay server.

---

## Architecture / 系统架构

```mermaid
flowchart LR
    Phone["Android Mobile App (Flutter)\nLive Chat · Projects · Voice · Remote Launch"]
    Hub["RoamAgent Rust Hub (Tokio + Axum)\nAuth · Multi-Host · WS Bus · Dir Browser · ASR"]
    DSH["DeepSeek Harness\n(In-Process Cordis Plugin)"]
    Codex["OpenAI Codex Desktop\n(codex app-server JSON-RPC)"]
    AG["Antigravity\n(ConversationService + Transcripts)"]
    ASR["Local Voice Worker\n(SenseVoiceSmall + faster-whisper)"]

    Phone <-- "HTTPS / WSS\n(LAN / Tailscale / USB)" --> Hub
    Hub <-- "Loopback WS" --> DSH
    Hub <-- "stdio JSON-RPC" --> Codex
    Hub <-- "Local Connect RPC" --> AG
    Hub <-- "stdio JSONL" --> ASR
```

---

## Repository Structure / 目录结构

```text
.
├── crates/
│   ├── bridge-protocol/         # Shared Rust multi-agent protocol types
│   └── bridge-hub/              # Rust Hub (HTTP/WS gateway, QR pairing, Tailscale, Codex/Antigravity adapters, remote launcher, voice endpoint)
├── packages/
│   └── dsh-bridge-plugin/       # Native DeepSeek Harness Cordis plugin (TypeScript)
├── apps/
│   ├── android/                 # Flutter Android companion app (with native 16kHz WAV recorder)
│   └── tauri-client/            # Cross-platform Tauri 2 client skeleton
├── scripts/
│   └── voice_asr_worker.py      # Two-stage local ZH/EN/JA context-aware voice worker
├── install-agent-bridge.ps1     # Windows 1-click installer & silent logon autostart
├── uninstall-agent-bridge.ps1   # Windows 1-click uninstaller
├── start-hub-silent.vbs         # Silent background launcher (zero console window)
├── build-android-apk.ps1        # Android release APK build script
└── THIRD_PARTY_NOTICES.md       # Open-source attributions & licenses
```

---

## Quick Start / 快速开始

### 1. Build & Install on Windows Host / 电脑端编译与一键安装

从 [GitHub Releases](https://github.com/aik4o/RoamAgent/releases/latest) 下载 `AgentBridge-windows-hub.zip`，解压到固定目录，运行 `一键安装并打开配对码.bat`。首次安装或从 v0.1.107 及更早版本升级，每台 Windows 电脑各运行一次。原配对保留，运行中的 DeepSeek Harness 桌面端下次重启时加载新插件。

发版由 [GitHub Actions](.github/workflows/android-auto-release.yml) 完成。Windows 在登录时和每 30 分钟检查稳定版本，空闲时更新。要停用检查，可在安装目录运行 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\update-windows.ps1 -Unregister`。手机可独立升级，旧主机缺少的功能需要更新该主机。

**可选的 Codex 联动启动**。先在手机的连接设置中启用 Codex 桌面端。等当前任务完成，自行退出桌面应用，然后在 Windows 安装目录双击 `Codex 联动启动.bat`。打开 Codex，等启动器确认联动。自动更新后的目录位于 `%LOCALAPPDATA%\Programs\RoamAgent` 下对应版本中。普通入口仍可独立使用。

手机打开 Codex 主对话后，点左上角菜单，再选“侧边聊天”，可以打开已有侧聊或新建。点“返回主对话”即可切回。若当前对话仍由独立进程管理，可先在电脑里新建，再回手机刷新。

自行从源码编译时使用以下步骤。

Prerequisites: Rust (`stable`), Node.js + `pnpm` (for DeepSeek Harness plugin), optional Python 3.10+ (for local voice ASR).

```powershell
# 1) Build DeepSeek Harness plugin
pnpm install
pnpm build

# 2) Build Rust Hub
cargo build --release --bin agent-bridge-hub --bin roam-codex-link
$target = (cargo metadata --format-version 1 --no-deps | ConvertFrom-Json).target_directory
New-Item -ItemType Directory -Force -Path dist | Out-Null
Copy-Item "$target/release/agent-bridge-hub.exe", "$target/release/roam-codex-link.exe" -Destination dist

# 3) One-click setup: registers DeepSeek plugin + Windows silent autostart
.\install-agent-bridge.ps1
```

Open `http://127.0.0.1:19527/pair` on your PC to view the pairing QR code (install and sign in to [Tailscale](https://tailscale.com) on both PC and phone for automatic 4G/5G access).

#### Antigravity 原对话发送（Windows）

Windows 上的 Hub 默认[自动发现 Antigravity 本机服务](.agents/notes/implemented/architecture/2026-12-26-antigravity-discovery.md)。反重力重启或更换端口、令牌后，Hub 在下次轮询或请求时重新识别，无需手改配置或重启 Hub。

如需固定连接，可在启动时显式指定 `--antigravity-ls-address` 和 `--antigravity-csrf-token`。在没有 daemon 目录的旧版环境中仍可使用 `~/.agent-bridge/antigravity-live.env` 中的 `ANTIGRAVITY_LS_ADDRESS` 和 `ANTIGRAVITY_CSRF_TOKEN`。请勿将凭证提交至仓库。

手机端打开已有对话即可追问。此功能依赖 [Antigravity 未公开的本机接口](.agents/notes/implemented/architecture/2026-12-26-antigravity-local-connect.md)，桌面端升级可能影响兼容性。若发送结果不明，请先查看原对话，避免重复发送。

### 2. Optional: Enable Local Two-Stage Voice Input / 启用本地两阶段语音输入

```powershell
pip install faster-whisper sherpa-onnx pypinyin
```

The Hub lazily warms up `SenseVoiceSmall` (live captions) and `faster-whisper small` (post-stop smart polish) automatically on first voice use.

### 3. Build Android APK / 编译安卓客户端

Prerequisites: Flutter SDK, JDK 21, Android SDK.

```powershell
.\build-android-apk.ps1
# Output: dist\AgentBridge-android.apk
```

Install the APK on your Android phone, scan the PC QR code once, and all paired hosts are persisted for automatic reconnect.

### 4. Run Tests / 运行测试

```powershell
# Rust workspace & concurrent multi-terminal integration tests
cargo test --workspace

# DeepSeek Harness plugin tests
pnpm --filter @agent-bridge/dsh-plugin test

# Flutter unit tests
cd apps/android && flutter analyze && flutter test
```

---

## Roadmap / 后续规划

- [x] DeepSeek Harness, OpenAI Codex Desktop, and Antigravity unified live sync
- [x] Multi-host persistence, auto-reconnect, and concurrent multi-terminal sync
- [x] Remote project creation with live PC directory browser
- [x] Remote wake-up / launch of unopened desktop Agents
- [x] Two-stage local ZH/EN/JA context-aware voice input
- [ ] Docker container & dev-environment management module
- [ ] iOS / macOS / Linux native companion builds

---

## Documentation & Governance / 文档与工程治理

- [AGENTS.md](AGENTS.md) — AI 协作常驻宪章、红线与常用验证命令
- [docs/architecture.md](docs/architecture.md) — 当前生效的系统架构总图
- [docs/glossary.md](docs/glossary.md) — 领域唯一权威术语表
- [docs/defensive-patterns.md](docs/defensive-patterns.md) — 防御性开发与 Review 清单
- [docs/postmortem/](docs/postmortem/README.md) — 典型事故复盘与护栏记录
- [.agents/notes/](.agents/notes/README.md) — 重大设计决策记录（为什么改、否决了什么方案）
- [CHANGELOG.md](CHANGELOG.md) — 版本更新记录

---

## Third-Party Open-Source Projects & License

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for all integrated open-source libraries and models (`faster-whisper`, `OpenAI Whisper`, `sherpa-onnx`, `SenseVoice`, `pypinyin`, `Rust/Axum/Tokio`, `Flutter`).

Licensed under the [GNU General Public License v3.0 (GPL-3.0)](LICENSE).
