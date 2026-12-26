# Agent Note: 否决 CPU Whisper 与 Android 端内置大模型语音方案

Status: rejected — CPU Whisper 延迟达 23 秒不可用，端侧内置模型会导致 APK 暴涨 200-400 MB 且手机发热严重

## Problem

需要为 RoamAgent 提供支持中/英/日混合、低延迟实时上屏且不依赖 Google GMS 的语音输入能力，候选路线包含继续优化 PC 端 `faster-whisper`（CPU）或在 Android 客户端直接内置离线语音大模型。

## Proposal

1. 路线 A：在 PC 端继续使用 `faster-whisper` (`small`/`base`) 执行停录精修或全量识别。
2. 路线 B：将 `sherpa-onnx` 原生库与双模型权重直接打入 Android APK，在手机本地执行全量识别。

## Alternatives considered

- **PC 端 `faster-whisper`（CUDA / CPU）**：实测时，测试机环境缺少 `cublas64_12.dll` 导致 CUDA 启动失败，回退 CPU 后识别 5 秒音频高达 23 秒，远超交互容忍上限并频繁触发超时，必须彻底移除，不得再次引入。
- **Android 端内置离线语音大模型**：会令 APK 体积增加 200–400 MB、显著增加低端/中端手机内存占用与发热，且难以结合 PC 端高算力与可选本地 Ollama 润色。
- **最终采纳方案**：采用 PC 端常驻预热的 `sherpa-onnx` 流式 Zipformer INT8（Pass 1）+ `SenseVoiceSmall` INT8（Pass 2）经现有 E2EE v2 WebSocket 推流，详见 [Two-Pass 语音架构决策](../../implemented/architecture/2026-12-26-two-pass-streaming-voice-asr.md)。
