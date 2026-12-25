#!/usr/bin/env python3
"""
AgentBridge Two-Stage Context-Aware Local Voice ASR Worker.

Stage 1 (`mode="partial"`): Real-time live preview (<250ms on CPU)
  Powered by k2-fsa/sherpa-onnx (Apache-2.0) + FunAudioLLM/SenseVoiceSmall INT8 (Apache-2.0)
  for ultra-fast Chinese / English / Japanese code-switching live captions while speaking.

Stage 2 (`mode="final"`): Post-stop high-accuracy smart polish
  Powered by SYSTRAN/faster-whisper (MIT) + OpenAI Whisper `small` (MIT) using dynamic
  conversation-context `initial_prompt`, cross-checked against SenseVoice (guaranteeing
  zero empty drops), followed by pypinyin (MIT) phonetic context matching & term refinement.

Protocol (JSON Lines over stdin/stdout):
  Request:
    {"id": "...", "audioPath": "...", "mode": "partial"|"final", "draftText": "...",
     "language": "auto"|"zh"|"en"|"ja", "projectTitle": "...", "agentName": "...",
     "recentContext": "...", "vocabHints": [...]}
  Response:
    {"id": "...", "ok": true, "mode": "...", "text": "...", "rawText": "...",
     "polished": true|false, "language": "...", "durationMs": 140}
"""

from __future__ import annotations

import difflib
import json
import os
import re
import sys
import threading
import time
import wave
from typing import Any

import numpy as np

os.environ.setdefault("HF_ENDPOINT", "https://hf-mirror.com")
if os.path.exists("E:\\") and "HF_HOME" not in os.environ:
    os.environ["HF_HOME"] = r"E:\.cache\huggingface"

WHISPER_MODEL_NAME = os.environ.get("AGENT_BRIDGE_ASR_MODEL", "small")
WHISPER_CACHE = os.environ.get(
    "AGENT_BRIDGE_ASR_CACHE",
    r"E:\.cache\huggingface\faster-whisper" if os.path.exists("E:\\") else None,
)
SENSEVOICE_DIR = os.environ.get(
    "AGENT_BRIDGE_SENSEVOICE_DIR",
    r"E:\.cache\sherpa-onnx\sense-voice-small" if os.path.exists("E:\\") else os.path.expanduser("~/.cache/sherpa-onnx/sense-voice-small"),
)

# High-confidence ZH/EN developer homophones & common dictation slips
# Note: use (?<![A-Za-z]) / (?![A-Za-z]) instead of \b because Chinese chars are \w in Unicode regex!
DEFAULT_HOMOPHONE_FIXES: list[tuple[str, str, list[str]]] = [
    (r"反向代理|反中立|反重力代理", "反重力", ["antigravity", "反重力", "agent", "对话", "项目", "codex", "deepseek", "语音", "输入"]),
    (r"(?<![A-Za-z])(?:codeium|codeex|codix|codexx?)(?![A-Za-z])", "Codex", ["codex", "gpt", "openai", "agent", "对话", "项目"]),
    (r"(?<![A-Za-z])(?:deepse|deep\s*seek)(?![A-Za-z])", "DeepSeek", ["deepseek", "harness", "agent", "对话", "项目"]),
    (r"(?<![A-Za-z])u\s*proxy(?![A-Za-z])", "UU 远程", ["uu", "远程", "穿透", "内网"]),
    (r"屏幕常量", "屏幕常亮", []),
    (r"回复连接|恢复链接", "恢复连接", ["连接", "主机", "扫码", "重连"]),
    (r"深求|深度求索", "DeepSeek", ["deepseek", "harness", "agent", "对话", "项目"]),
    (r"泰尔斯克|泰尔斯凯尔|尾鳞", "Tailscale", ["tailscale", "穿透", "内网", "外网", "ip"]),
    (r"多克|道克", "Docker", ["docker", "容器", "镜像"]),
    (r"拉斯特", "Rust", ["rust", "cargo", "hub"]),
    (r"弗拉特", "Flutter", ["flutter", "apk", "android", "手机"]),
]

_whisper_model = None
_sensevoice_recognizers: dict[str, Any] = {}


def get_sensevoice(language: str = "auto"):
    lang_key = language if language in ("auto", "zh", "en", "ja", "ko", "yue") else "auto"
    if lang_key in _sensevoice_recognizers:
        return _sensevoice_recognizers[lang_key]

    model_path = os.path.join(SENSEVOICE_DIR, "model.int8.onnx")
    tokens_path = os.path.join(SENSEVOICE_DIR, "tokens.txt")
    if not (os.path.exists(model_path) and os.path.exists(tokens_path)):
        return None

    import sherpa_onnx

    rec = sherpa_onnx.OfflineRecognizer.from_sense_voice(
        model=model_path,
        tokens=tokens_path,
        num_threads=max(4, min(6, os.cpu_count() or 4)),
        use_itn=True,
        language=lang_key,
    )
    _sensevoice_recognizers[lang_key] = rec
    return rec


def get_whisper_model():
    global _whisper_model
    if _whisper_model is not None:
        return _whisper_model
    from faster_whisper import WhisperModel

    kwargs: dict[str, Any] = {}
    if WHISPER_CACHE:
        os.makedirs(WHISPER_CACHE, exist_ok=True)
        kwargs["download_root"] = WHISPER_CACHE

    device = os.environ.get("AGENT_BRIDGE_ASR_DEVICE", "cpu").strip().lower()
    if device == "cuda":
        try:
            _whisper_model = WhisperModel(WHISPER_MODEL_NAME, device="cuda", compute_type="float16", **kwargs)
            return _whisper_model
        except Exception:
            pass

    _whisper_model = WhisperModel(
        WHISPER_MODEL_NAME,
        device="cpu",
        compute_type="int8",
        cpu_threads=max(4, min(8, os.cpu_count() or 4)),
        **kwargs,
    )
    return _whisper_model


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


def extract_english_terms(text: str) -> list[str]:
    if not text:
        return []
    found: list[str] = []
    seen: set[str] = set()
    stop = {"http", "https", "com", "the", "and", "for", "with", "that", "this", "from", "have", "true", "false"}
    for token in re.findall(r"[A-Za-z][A-Za-z0-9_\-\.]{1,30}", text):
        low = token.lower()
        if low in stop:
            continue
        if low not in seen:
            seen.add(low)
            found.append(token)
        if len(found) >= 28:
            break
    return found


def extract_chinese_phrases(text: str) -> list[str]:
    """Extract distinctive 2-5 character Chinese phrases from project/conversation context."""
    if not text:
        return []
    phrases: list[str] = []
    seen: set[str] = set()
    for seg in re.findall(r"[\u4e00-\u9fff]{2,8}", text):
        if len(seg) <= 5 and seg not in seen:
            seen.add(seg)
            phrases.append(seg)
        elif len(seg) > 5:
            # Add sub-terms from titles/headers
            for n in (2, 3, 4):
                for i in range(0, min(len(seg) - n + 1, 6)):
                    sub = seg[i : i + n]
                    if sub not in seen:
                        seen.add(sub)
                        phrases.append(sub)
        if len(phrases) >= 40:
            break
    return phrases


def to_pinyin_key(zh_text: str) -> str:
    try:
        from pypinyin import Style, lazy_pinyin

        return "".join(lazy_pinyin(zh_text, style=Style.NORMAL))
    except Exception:
        return ""


def build_initial_prompt(req: dict[str, Any]) -> str:
    language = (req.get("language") or "auto").strip().lower()
    project_title = (req.get("projectTitle") or "").strip()
    agent_name = (req.get("agentName") or "").strip()
    recent_context = (req.get("recentContext") or "").strip()
    vocab_hints = req.get("vocabHints") or []

    if language == "en":
        primer = "Technical conversation in English with software engineering terms."
    elif language == "ja":
        primer = "日本語とEnglishの技術用語を含む会話です。"
    else:
        primer = "以下是简体中文、English和日本語混合的软件开发与AI Agent语音对话。"

    terms: list[str] = []
    seen: set[str] = set()

    def add_term(t: str) -> None:
        t = t.strip()
        if not t or len(t) > 40:
            return
        k = t.lower()
        if k not in seen:
            seen.add(k)
            terms.append(t)

    for base in [
        "AgentBridge",
        "DeepSeek Harness",
        "Codex",
        "Antigravity",
        "反重力",
        "Tailscale",
        "Docker",
        "Rust",
        "Flutter",
        "Laptop",
    ]:
        add_term(base)
    if agent_name:
        add_term(agent_name)
    if project_title:
        add_term(project_title)
    if isinstance(vocab_hints, list):
        for v in vocab_hints[:20]:
            if isinstance(v, str):
                add_term(v)
    for tok in extract_english_terms(recent_context):
        add_term(tok)

    parts = [primer]
    if project_title:
        parts.append(f"当前项目：{project_title}。")
    if terms:
        parts.append("关键词：" + "、".join(terms[:24]) + "。")
    if recent_context:
        snippet = re.sub(r"\s+", " ", recent_context)[-160:]
        parts.append(f"上下文：{snippet}")

    return " ".join(parts)[:420]


def apply_context_refinement(text: str, req: dict[str, Any], deep_polish: bool = False) -> str:
    if not text:
        return ""

    project_title = str(req.get("projectTitle") or "")
    agent_name = str(req.get("agentName") or "")
    recent_context = str(req.get("recentContext") or "")
    vocab_hints = [str(x) for x in (req.get("vocabHints") or []) if isinstance(x, str)]
    context_text = " ".join([project_title, agent_name, recent_context, " ".join(vocab_hints)])
    context_lower = context_text.lower()

    refined = text.strip()
    # Clean SenseVoice metadata tags if any leak (e.g. <|zh|><|NEUTRAL|>)
    refined = re.sub(r"<\|[^|]+\|>", "", refined).strip()

    # 1. Known high-confidence homophone fixes
    for pattern, replacement, triggers in DEFAULT_HOMOPHONE_FIXES:
        if not triggers or any(t in context_lower for t in triggers):
            refined = re.sub(pattern, replacement, refined, flags=re.IGNORECASE)

    # 2. Exact case normalization + fuzzy English term matching against active context
    en_terms = extract_english_terms(
        context_text + " AgentBridge DeepSeek Harness Codex Antigravity Tailscale Docker Rust Flutter Laptop"
    )
    for term in en_terms:
        if len(term) >= 3:
            refined = re.sub(
                rf"(?<![A-Za-z]){re.escape(term)}(?![A-Za-z])",
                term,
                refined,
                flags=re.IGNORECASE,
            )

    if deep_polish:
        # Fuzzy-correct slightly misheard English tokens against active context terms
        en_lookup = {t.lower(): t for t in en_terms if len(t) >= 4}
        if en_lookup:
            def _fix_en_token(m: re.Match[str]) -> str:
                tok = m.group(0)
                low = tok.lower()
                if low in en_lookup or len(tok) < 4:
                    return tok
                best_term = None
                best_ratio = 0.0
                for cand_low, cand_orig in en_lookup.items():
                    if cand_low[0] != low[0]:
                        continue
                    r = difflib.SequenceMatcher(None, low, cand_low).ratio()
                    if r > best_ratio:
                        best_ratio = r
                        best_term = cand_orig
                return best_term if (best_term and best_ratio >= 0.78) else tok

            refined = re.sub(r"(?<![A-Za-z])[A-Za-z][A-Za-z0-9_\-]{3,24}(?![A-Za-z])", _fix_en_token, refined)

        # 3. Dynamic Pinyin phonetic context matching for project/agent/domain Chinese terms
        # Only match against curated high-signal terms (project titles, vocab hints, agent names)
        domain_zh_sources = " ".join([project_title, agent_name, " ".join(vocab_hints), "反重力 侧边栏 多终端 恢复连接 屏幕常亮 语音识别 远程启动"])
        zh_terms = [p for p in extract_chinese_phrases(domain_zh_sources) if 2 <= len(p) <= 5]
        pinyin_map: dict[str, str] = {}
        for term in zh_terms:
            py = to_pinyin_key(term)
            if len(py) >= 4 and py not in pinyin_map:
                pinyin_map[py] = term

        if pinyin_map:
            # Sliding window over Chinese runs in refined text
            def _fix_zh_run(m: re.Match[str]) -> str:
                run = m.group(0)
                if len(run) < 2:
                    return run
                chars = list(run)
                i = 0
                out_parts: list[str] = []
                while i < len(chars):
                    matched = False
                    for win in (5, 4, 3, 2):
                        if i + win <= len(chars):
                            sub = "".join(chars[i : i + win])
                            sub_py = to_pinyin_key(sub)
                            target = pinyin_map.get(sub_py)
                            if target and target != sub and len(target) == len(sub):
                                out_parts.append(target)
                                i += win
                                matched = True
                                break
                    if not matched:
                        out_parts.append(chars[i])
                        i += 1
                return "".join(out_parts)

            refined = re.sub(r"[\u4e00-\u9fff]{2,}", _fix_zh_run, refined)

        # 4. Light spoken-filler cleanup at start of utterance (never alters meaningful content)
        refined = re.sub(r"^(?:嗯+|呃+|啊+|那个)[，,、\s]+", "", refined)
        # Collapse accidental duplicate punctuation
        refined = re.sub(r"([，。！？,.!?])\1+", r"\1", refined)

    return refined.strip()


def decode_sensevoice(audio_np: np.ndarray, language: str) -> str:
    rec = get_sensevoice(language)
    if rec is None:
        return ""
    stream = rec.create_stream()
    stream.accept_waveform(16000, audio_np)
    rec.decode_stream(stream)
    return (stream.result.text or "").strip()


def decode_whisper(audio_np: np.ndarray, language: str, initial_prompt: str, beam_size: int) -> tuple[str, str]:
    lang_arg = None if language in ("", "auto", "mixed") else language
    model = get_whisper_model()
    segments, info = model.transcribe(
        audio_np,
        language=lang_arg,
        initial_prompt=initial_prompt,
        beam_size=beam_size,
        best_of=1,
        vad_filter=True,
        vad_parameters={"min_silence_duration_ms": 300},
        condition_on_previous_text=False,
    )
    text = "".join(seg.text for seg in segments).strip()
    return text, getattr(info, "language", language)


def transcribe(req: dict[str, Any]) -> dict[str, Any]:
    t0 = time.perf_counter()
    audio_path = req.get("audioPath") or ""
    if not audio_path or not os.path.exists(audio_path):
        return {"ok": False, "error": f"Audio file not found: {audio_path}"}

    mode = (req.get("mode") or "final").strip().lower()
    lang_raw = (req.get("language") or "auto").strip().lower()
    draft_text = (req.get("draftText") or "").strip()
    audio_np = load_wav_float32_16k(audio_path)

    # Stage 1: Real-time live streaming preview while speaking (<200ms via SenseVoiceSmall)
    if mode == "partial":
        raw = decode_sensevoice(audio_np, lang_raw)
        if not raw:
            # Fallback to fast whisper if SenseVoice model not downloaded yet
            raw, _ = decode_whisper(audio_np, lang_raw, build_initial_prompt(req), beam_size=1)
        refined = apply_context_refinement(raw, req, deep_polish=False)
        elapsed_ms = int((time.perf_counter() - t0) * 1000)
        return {
            "ok": True,
            "mode": "partial",
            "text": refined,
            "rawText": raw,
            "polished": False,
            "language": lang_raw,
            "durationMs": elapsed_ms,
        }

    # Stage 2: Post-stop high-accuracy final recognition + context-aware smart polish
    initial_prompt = build_initial_prompt(req)
    sv_raw = decode_sensevoice(audio_np, lang_raw)
    wh_raw, detected_lang = decode_whisper(audio_np, lang_raw, initial_prompt, beam_size=1)

    # Reliability guarantee: never return empty or clipped result if SenseVoice/draft heard full speech
    sv_clean = re.sub(r"<\|[^|]+\|>", "", sv_raw).strip()
    chosen_raw = wh_raw
    if not chosen_raw or (len(sv_clean) >= 4 and len(chosen_raw) < len(sv_clean) * 0.45):
        chosen_raw = sv_clean or draft_text or wh_raw

    refined = apply_context_refinement(chosen_raw, req, deep_polish=True)
    if not refined and draft_text:
        refined = apply_context_refinement(draft_text, req, deep_polish=True)

    elapsed_ms = int((time.perf_counter() - t0) * 1000)
    return {
        "ok": True,
        "mode": "final",
        "text": refined,
        "rawText": chosen_raw,
        "polished": bool(draft_text and refined != draft_text) or (refined != chosen_raw),
        "language": detected_lang or lang_raw,
        "durationMs": elapsed_ms,
    }


def main() -> None:
    # Pre-warm SenseVoice immediately (<0.5s) and Whisper small in background so first stop is fast
    try:
        get_sensevoice("auto")
    except Exception:
        pass
    threading.Thread(target=lambda: get_whisper_model(), daemon=True).start()

    sys.stdout.write(
        json.dumps(
            {
                "ready": True,
                "liveModel": "sense-voice-small",
                "finalModel": WHISPER_MODEL_NAME,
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
