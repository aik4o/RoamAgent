# 事故复盘 0003：语音模型冷加载 29.8 秒撞上 20 秒启动超时引发死循环

## 30 秒摘要（Executive summary）

用户点击语音输入后持续报错“本地语音识别进程启动超时”，重试多次依然失败。根因是旧版 [`scripts/voice_asr_worker.py`](../../scripts/voice_asr_worker.py) 在输出 `ready` 握手前同步加载 `SenseVoiceSmall` INT8（冷启动实测 29.8 秒），而 [`crates/bridge-hub/src/voice.rs`](../../crates/bridge-hub/src/voice.rs) 将启动超时硬编码为 20 秒，导致 Hub 每次在第 20 秒强杀即将加载完成的 Python 进程，下一次请求又从零重来。现已改为 Hub 启动后台预热 + Worker 立即回报 `ready` 异步加载模型，并沉淀至 [防御性模式 #6](../defensive-patterns.md)。

## 根因机制

- 同步阻塞握手把“进程是否存活”与“数百 MB 模型是否加载完毕”绑在同一个 20 秒定时器上。
- 当硬件负载或磁盘冷缓存使模型加载超过 20 秒时，系统进入必现的 `spawn → 加载 20s → 超时强杀 → 下次请求再 spawn` 死循环，且把软性的“预热中”当成了硬进程崩溃。

## 为什么当时没拦住

- 本地预热过的开发机热缓存下模型加载偶尔低于 20 秒，掩盖了冷启动必然超时的边界；且错误提示未区分“进程崩了”与“模型正在加载”。

## 新增护栏

- **进程存活与模型就绪解耦**：Worker 启动后立即输出 `ready` JSON 行并在后台线程依次预热 Zipformer（Pass 1）与 SenseVoiceSmall（Pass 2）；未就绪期间返回软错误（HTTP 503 / `voice.error` 提示“预热中”），Hub 保持 Worker 存活不强杀。
- **开机预热**：`main.rs` 在 Hub 启动时主动调用 `VoiceAsrService::prewarm()`，使首次录音直接命中热模型。
- **架构与规则固化**：详见 [Two-Pass 语音架构决策](../../.agents/notes/implemented/architecture/2026-12-26-two-pass-streaming-voice-asr.md) 与 [防御性模式清单 #6](../defensive-patterns.md)。
