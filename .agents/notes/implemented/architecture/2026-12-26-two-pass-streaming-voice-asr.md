# Agent Note: Two-Pass 真流式语音识别与可选 LLM 润色

Status: implemented

## Problem

早期语音输入存在两类严重体验故障：其一，手机每隔半秒通过 HTTP POST 重复上传整段音频，服务端反复整段重识别，导致边说边出字延迟极高甚至无实时文字；其二，停止录音后调用 CPU `faster-whisper` 处理 5 秒音频耗时达 23 秒，频繁触发客户端超时并完全不可用。同时，用户手机为华为/鸿蒙设备，不可依赖 Google GMS 语音服务。

## Decision

在 PC 端 [`scripts/voice_asr_worker.py`](../../../../scripts/voice_asr_worker.py)、[`crates/bridge-hub/src/voice.rs`](../../../../crates/bridge-hub/src/voice.rs) 与 Android 端 [`workspace_home_screen.dart`](../../../../apps/android/lib/screens/workspace_home_screen.dart) 之间实施 **Two-Pass 真流式语音管线**：

1. **后台开机双模型预热**：Hub 启动时立即拉起常驻 Python Worker，Worker 先即时回报 `ready` 避免启动超时，再在后台线程依次预热流式与离线模型。
2. **Pass 1（边说边出字）**：Android 原生通过 `peekPcmDelta(offset)` 每 200ms 切取增量 16kHz PCM，复用现有 E2EE v2 WebSocket（`/ws/v1/stream`）发送 `voice.start` / `voice.chunk`；Hub 通过单连接 FIFO 队列送入 `sherpa-onnx` `OnlineRecognizer`（`streaming-zipformer-bilingual-zh-en` INT8）做 `O(1)` 增量解码并回推 `voice.partial` 实时上屏。
3. **Pass 2（停录二段精修）**：停录时发送 `voice.stop`（仅附带最后剩余 PCM Delta），由预热的 `SenseVoiceSmall` INT8 对完整缓冲区高精度重识别，并结合项目名与对话上下文做同音词/英文术语精修后回推 `voice.final`。
4. **可选 LLM 润色**：通过 `GET/POST /api/v1/host/voice-polish`（配置存 `~/.agent-bridge/voice_polish.json`，默认关闭）允许用户在手机设置页可选接入 DeepSeek、本地 Ollama 或 Gemini OpenAI 兼容接口做停录后口语清洗。
5. **降级兜底**：若 WebSocket 临时断开，Android 自动回退至 HTTP 增量接口，不中断录音体验。

## Alternatives considered

- **继续使用 `faster-whisper`（CPU 或 CUDA）**：本机缺少 `cublas64_12.dll` 导致 CUDA 初始化失败，CPU 模式识别 5 秒音频耗时 23 秒，完全不满足实时交互需求；已正式记录于 [否决记录](../../rejected/architecture/2026-12-26-cpu-whisper-and-on-device-asr.md)。
- **在 Android APK 内置 `sherpa-onnx` 离线模型**：虽可零网络延迟，但会使 APK 体积从 65.9 MB 暴涨 200–400 MB、手机端发热耗电高，且无法利用电脑端算力与后续可选本地 Ollama 润色。
- **使用 Android 系统 `SpeechRecognizer`**：华为/鸿蒙设备缺乏稳定可用的 Google 语音服务支持，跨机型兼容性差且无法注入开发术语词表。
- **纯单段流式 Zipformer（无 Pass 2）**：出字极快但标点、英文混合术语与长句准确率不如 `SenseVoiceSmall`，保留 Pass 2 仅增加约 0.4–1 秒停录精修即可显著提升最终可用度。

## Consequences

- **收益**：流式单帧解码压至约 15–40ms（高负载下 1–156ms），停录精修约 0.4–1 秒，彻底消除超时；Android APK 体积零增长（维持 65.9 MB）；默认 100% 本地免费离线，同时为重度口语用户保留可选 LLM 润色开关。
- **代价**：PC 端本地模型缓存需约 440 MB 磁盘（Zipformer INT8 ~200 MB + SenseVoiceSmall INT8 ~240 MB）与常驻内存；Hub 重启后约有 10–25 秒后台预热窗口（期间返回友好提示，不再崩溃）。
