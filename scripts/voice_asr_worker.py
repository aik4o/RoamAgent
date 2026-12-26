#!/usr/bin/env python3
"""
AgentBridge Local Offline Voice ASR Worker (SenseVoiceSmall INT8).

Clean, whole-utterance offline recognizer:
  - Removes the unstable streaming Zipformer Pass 1 (which caused syllable stuttering
    and zero punctuation on long utterances).
  - Pre-warms only SenseVoiceSmall INT8 with built-in ITN + punctuation.
  - Segments long recordings cleanly on silence pauses (6s-14s windows) to prevent
    CTC token-repetition collapse, with a conservative stutter-collapse guard.
  - Never logs recognized user speech or invokes external LLM polish.
"""

from __future__ import annotations

import base64
import json
import os
import re
import sys
import threading
import time
import wave
from typing import Any

import numpy as np

SENSEVOICE_DIR = os.environ.get(
    "AGENT_BRIDGE_SENSEVOICE_DIR",
    r"E:\.cache\sherpa-onnx\sense-voice-small"
    if os.path.exists("E:\\")
    else os.path.expanduser("~/.cache/sherpa-onnx/sense-voice-small"),
)

_model_lock = threading.Lock()
_sv_recognizer: Any = None
_sv_loading = False
_sv_load_error: str | None = None
_sv_ready_event = threading.Event()


def _load_sensevoice_sync() -> None:
    global _sv_recognizer, _sv_loading, _sv_load_error
    with _model_lock:
        if _sv_recognizer is not None or _sv_loading:
            return
        _sv_loading = True
        _sv_load_error = None
    try:
        model_path = os.path.join(SENSEVOICE_DIR, "model.int8.onnx")
        tokens_path = os.path.join(SENSEVOICE_DIR, "tokens.txt")
        if not (os.path.exists(model_path) and os.path.exists(tokens_path)):
            raise FileNotFoundError(f"SenseVoice 模型文件缺失: {SENSEVOICE_DIR}")

        import sherpa_onnx

        rec = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=model_path,
            tokens=tokens_path,
            num_threads=max(4, min(8, os.cpu_count() or 4)),
            use_itn=True,
            language="auto",
        )
        dummy = np.zeros(3200, dtype=np.float32)
        st = rec.create_stream()
        st.accept_waveform(16000, dummy)
        rec.decode_stream(st)

        with _model_lock:
            _sv_recognizer = rec
            _sv_loading = False
        _sv_ready_event.set()
    except Exception as exc:
        with _model_lock:
            _sv_load_error = str(exc)
            _sv_loading = False
        _sv_ready_event.set()


def pcm16_bytes_to_float32(pcm_bytes: bytes) -> np.ndarray:
    usable = len(pcm_bytes) - (len(pcm_bytes) % 2)
    if usable <= 0:
        return np.zeros(0, dtype=np.float32)
    return np.ascontiguousarray(
        np.frombuffer(pcm_bytes[:usable], dtype=np.int16).astype(np.float32) / 32768.0,
        dtype=np.float32,
    )


def wav_bytes_to_pcm16(raw: bytes) -> bytes:
    if len(raw) >= 44 and raw[:4] == b"RIFF" and raw[8:12] == b"WAVE":
        pos = 12
        while pos + 8 <= len(raw):
            chunk_id = raw[pos : pos + 4]
            chunk_size = int.from_bytes(raw[pos + 4 : pos + 8], "little")
            if chunk_id == b"data":
                return raw[pos + 8 : pos + 8 + chunk_size]
            pos += 8 + chunk_size + (chunk_size % 2)
        return raw[44:]
    return raw


def load_wav_float32_16k(audio_path: str) -> np.ndarray:
    with wave.open(audio_path, "rb") as wf:
        channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        sample_rate = wf.getframerate()
        raw = wf.readframes(wf.getnframes())

    if sampwidth == 2:
        data = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    elif sampwidth == 4:
        data = np.frombuffer(raw, dtype=np.int32).astype(np.float32) / 2147483648.0
    elif sampwidth == 1:
        data = (np.frombuffer(raw, dtype=np.uint8).astype(np.float32) - 128.0) / 128.0
    else:
        raise ValueError(f"Unsupported WAV sample width: {sampwidth}")

    if channels > 1:
        data = data.reshape(-1, channels).mean(axis=1)

    if sample_rate != 16000 and len(data) > 1:
        target_len = int(round(len(data) * 16000.0 / float(sample_rate)))
        x_old = np.linspace(0.0, 1.0, num=len(data), endpoint=False)
        x_new = np.linspace(0.0, 1.0, num=max(1, target_len), endpoint=False)
        data = np.interp(x_new, x_old, data).astype(np.float32)

    return np.ascontiguousarray(data, dtype=np.float32)


def clean_asr_output(raw: str) -> str:
    if not raw:
        return ""
    s = re.sub(r"<\|[^|]+\|>", "", raw).strip()
    # Collapse pathological CTC single-character loops (4+ identical chars -> 1),
    # while keeping normal Chinese reduplication (e.g. 看看, 试试, 好好好).
    s = re.sub(r"([\u4e00-\u9fff])\1{3,}", r"\1", s)
    # Collapse repeated 2-char CTC loops (3+ exact repeats -> 1)
    s = re.sub(r"([\u4e00-\u9fff]{2})\1{2,}", r"\1", s)
    s = re.sub(r"([，。！？,.!?])\1+", r"\1", s)
    return s.strip()


def decode_sensevoice_chunk(rec: Any, audio_np: np.ndarray) -> str:
    if len(audio_np) < 1600:
        return ""
    rms = float(np.sqrt(np.mean(audio_np * audio_np)))
    if rms < 0.003:
        return ""
    stream = rec.create_stream()
    stream.accept_waveform(16000, audio_np)
    rec.decode_stream(stream)
    return clean_asr_output(stream.result.text or "")


def find_silence_split_sample(
    tail: np.ndarray,
    min_prefix_sec: float = 6.0,
    min_suffix_sec: float = 0.35,
) -> int | None:
    sr = 16000
    min_prefix = int(min_prefix_sec * sr)
    min_suffix = int(min_suffix_sec * sr)
    if len(tail) < min_prefix + min_suffix + int(0.3 * sr):
        return None
    frame_len = 320  # 20ms
    n_frames = len(tail) // frame_len
    if n_frames < 20:
        return None
    frames = tail[: n_frames * frame_len].reshape(n_frames, frame_len)
    rms = np.sqrt(np.mean(frames * frames, axis=1))
    p85 = float(np.percentile(rms, 85))
    thresh = max(0.008, min(0.032, p85 * 0.25))
    start_f = min_prefix // frame_len
    end_f = (len(tail) - min_suffix) // frame_len
    needed = 12  # 240ms pause
    run = 0
    for f in range(end_f, start_f - 1, -1):
        if rms[f] < thresh:
            run += 1
            if run >= needed:
                return (f + needed // 2) * frame_len
        else:
            run = 0
    return None


def decode_long_audio_segmented(rec: Any, audio_np: np.ndarray) -> str:
    sr = 16000
    max_win = 14 * sr
    if len(audio_np) <= 16 * sr:
        return decode_sensevoice_chunk(rec, audio_np)
    parts: list[str] = []
    pos = 0
    while pos < len(audio_np):
        remaining = len(audio_np) - pos
        if remaining <= max_win:
            txt = decode_sensevoice_chunk(rec, audio_np[pos:])
            if txt:
                parts.append(txt)
            break
        window = audio_np[pos : pos + max_win]
        split = find_silence_split_sample(window, min_prefix_sec=6.0, min_suffix_sec=0.35)
        step = split if (split is not None and split > 3 * sr) else max_win
        txt = decode_sensevoice_chunk(rec, audio_np[pos : pos + step])
        if txt:
            parts.append(txt)
        pos += step
    return "".join(parts).strip()


def transcribe(req: dict[str, Any]) -> dict[str, Any]:
    t0 = time.perf_counter()
    mode = (req.get("mode") or "final").strip().lower()

    if mode == "status":
        return {
            "ok": True,
            "mode": "status",
            "ready": _sv_recognizer is not None,
            "loading": _sv_loading,
            "error": _sv_load_error,
        }

    if mode in ("cancel", "start", "partial"):
        return {"ok": True, "mode": mode, "text": ""}

    raw_audio = b""
    audio_b64 = req.get("audioBase64") or ""
    pcm_b64 = req.get("pcmBase64") or ""
    audio_path = req.get("audioPath") or ""

    if audio_b64:
        raw_audio = wav_bytes_to_pcm16(base64.b64decode(audio_b64))
    elif pcm_b64:
        raw_audio = wav_bytes_to_pcm16(base64.b64decode(pcm_b64))

    if raw_audio:
        audio_np = pcm16_bytes_to_float32(raw_audio)
    elif audio_path and os.path.exists(audio_path):
        audio_np = load_wav_float32_16k(audio_path)
    else:
        return {"ok": False, "error": "未收到有效音频数据"}

    if _sv_recognizer is None and _sv_loading:
        _sv_ready_event.wait(timeout=35.0)
    if _sv_recognizer is None:
        err = _sv_load_error or "本地离线语音模型尚未就绪，请稍后重试或切换免费云端语音服务"
        return {"ok": False, "error": err}

    text = decode_long_audio_segmented(_sv_recognizer, audio_np)
    elapsed_ms = int((time.perf_counter() - t0) * 1000)

    return {
        "ok": True,
        "mode": "final",
        "engine": "local_sensevoice",
        "engineLabel": "本地离线 · SenseVoiceSmall",
        "text": text,
        "durationMs": elapsed_ms,
    }


def main() -> None:
    threading.Thread(target=_load_sensevoice_sync, daemon=True).start()

    sys.stdout.write(
        json.dumps(
            {
                "ready": True,
                "model": "sense-voice-small",
            },
            ensure_ascii=False,
        )
        + "\n"
    )
    sys.stdout.flush()

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req_id = ""
        try:
            req = json.loads(line)
            req_id = str(req.get("id") or "")
            res = transcribe(req)
            res["id"] = req_id
        except Exception as exc:
            res = {"id": req_id, "ok": False, "error": str(exc)}
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
