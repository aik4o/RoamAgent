use std::env;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::engine::general_purpose::STANDARD as BASE64_STD;
use base64::Engine;
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::Mutex;
use uuid::Uuid;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x08000000;

fn default_asr_provider() -> String {
    "local_sensevoice".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VoiceAsrConfig {
    #[serde(default = "default_asr_provider")]
    pub provider: String,
    #[serde(default)]
    pub base_url: String,
    #[serde(default)]
    pub api_key: String,
    #[serde(default)]
    pub model: String,
}

impl Default for VoiceAsrConfig {
    fn default() -> Self {
        Self {
            provider: default_asr_provider(),
            base_url: String::new(),
            api_key: String::new(),
            model: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct VoicePolishConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub base_url: String,
    #[serde(default)]
    pub api_key: String,
    #[serde(default)]
    pub model: String,
}

const VALID_ASR_PROVIDERS: &[&str] = &[
    "siliconflow_sensevoice",
    "siliconflow_telespeech",
    "groq_whisper_turbo",
    "groq_whisper_v3",
    "local_sensevoice",
    "custom_openai",
];

fn provider_defaults(provider: &str) -> (&'static str, &'static str, &'static str) {
    match provider {
        "siliconflow_sensevoice" => (
            "硅基流动 · SenseVoiceSmall",
            "https://api.siliconflow.cn/v1/audio/transcriptions",
            "FunAudioLLM/SenseVoiceSmall",
        ),
        "siliconflow_telespeech" => (
            "硅基流动 · TeleSpeechASR",
            "https://api.siliconflow.cn/v1/audio/transcriptions",
            "TeleAI/TeleSpeechASR",
        ),
        "groq_whisper_turbo" => (
            "Groq · Whisper v3 Turbo",
            "https://api.groq.com/openai/v1/audio/transcriptions",
            "whisper-large-v3-turbo",
        ),
        "groq_whisper_v3" => (
            "Groq · Whisper Large v3",
            "https://api.groq.com/openai/v1/audio/transcriptions",
            "whisper-large-v3",
        ),
        "custom_openai" => ("自定义语音接口", "", ""),
        _ => ("本地离线 · SenseVoiceSmall", "", ""),
    }
}

fn local_sensevoice_available() -> bool {
    if let Ok(custom) = env::var("AGENT_BRIDGE_SENSEVOICE_DIR") {
        let p = PathBuf::from(custom);
        if p.join("model.int8.onnx").is_file() && p.join("tokens.txt").is_file() {
            return true;
        }
    }
    if Path::new(r"E:\.cache\sherpa-onnx\sense-voice-small\model.int8.onnx").is_file()
        && Path::new(r"E:\.cache\sherpa-onnx\sense-voice-small\tokens.txt").is_file()
    {
        return true;
    }
    if let Some(home) = env::var_os("USERPROFILE").or_else(|| env::var_os("HOME")) {
        let p = PathBuf::from(home)
            .join(".cache")
            .join("sherpa-onnx")
            .join("sense-voice-small");
        if p.join("model.int8.onnx").is_file() && p.join("tokens.txt").is_file() {
            return true;
        }
    }
    false
}

fn voice_asr_config_path() -> Option<PathBuf> {
    let home = env::var_os("USERPROFILE").or_else(|| env::var_os("HOME"))?;
    Some(PathBuf::from(home).join(".agent-bridge").join("voice_asr.json"))
}

pub fn load_voice_asr_config() -> VoiceAsrConfig {
    voice_asr_config_path()
        .and_then(|p| std::fs::read_to_string(p).ok())
        .and_then(|raw| serde_json::from_str::<VoiceAsrConfig>(&raw).ok())
        .filter(|cfg| VALID_ASR_PROVIDERS.contains(&cfg.provider.as_str()))
        .unwrap_or_default()
}

pub fn save_voice_asr_config(mut cfg: VoiceAsrConfig) -> Result<VoiceAsrConfig, String> {
    cfg.provider = cfg.provider.trim().to_ascii_lowercase();
    cfg.base_url = cfg.base_url.trim().trim_end_matches('/').to_string();
    cfg.model = cfg.model.trim().to_string();
    cfg.api_key = cfg.api_key.trim().to_string();

    if !VALID_ASR_PROVIDERS.contains(&cfg.provider.as_str()) {
        return Err(format!("不支持的语音识别服务商: {}", cfg.provider));
    }

    let (_, default_url, default_model) = provider_defaults(&cfg.provider);
    if cfg.provider != "local_sensevoice" && cfg.provider != "custom_openai" {
        if cfg.base_url.is_empty() {
            cfg.base_url = default_url.to_string();
        }
        if cfg.model.is_empty() {
            cfg.model = default_model.to_string();
        }
    }

    // Preserve previously saved API key when user edits other fields on the same provider/host
    if cfg.api_key.is_empty() && cfg.provider != "local_sensevoice" {
        let prev = load_voice_asr_config();
        let same_family = prev.provider == cfg.provider
            || (prev.provider.starts_with("siliconflow_") && cfg.provider.starts_with("siliconflow_"))
            || (prev.provider.starts_with("groq_") && cfg.provider.starts_with("groq_"))
            || (!cfg.base_url.is_empty() && prev.base_url == cfg.base_url);
        if same_family && !prev.api_key.is_empty() {
            cfg.api_key = prev.api_key;
        }
    }

    match cfg.provider.as_str() {
        "siliconflow_sensevoice"
        | "siliconflow_telespeech"
        | "groq_whisper_turbo"
        | "groq_whisper_v3" => {
            if cfg.api_key.is_empty() {
                return Err("该云端语音服务需要填写免费的 API Key".into());
            }
        }
        "custom_openai" => {
            if cfg.base_url.is_empty()
                || !(cfg.base_url.starts_with("https://") || cfg.base_url.starts_with("http://"))
            {
                return Err("自定义语音接口需要填写有效的 http(s):// 地址".into());
            }
            if cfg.model.is_empty() {
                return Err("自定义语音接口需要填写模型名称".into());
            }
        }
        _ => {}
    }

    if let Some(path) = voice_asr_config_path() {
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let raw = serde_json::to_string_pretty(&cfg).map_err(|e| e.to_string())?;
        std::fs::write(path, raw).map_err(|e| format!("保存语音识别配置失败: {e}"))?;
    }
    Ok(cfg)
}

pub fn voice_asr_info_json(cfg: &VoiceAsrConfig) -> Value {
    let key_hint = if cfg.api_key.is_empty() {
        String::new()
    } else if cfg.api_key.len() <= 8 {
        "****".into()
    } else {
        format!(
            "{}...{}",
            &cfg.api_key[..4],
            &cfg.api_key[cfg.api_key.len() - 4..]
        )
    };
    let has_local = local_sensevoice_available();
    let (active_name, _, _) = provider_defaults(&cfg.provider);

    let providers = json!([
        {
            "id": "siliconflow_sensevoice",
            "name": "硅基流动 · SenseVoiceSmall",
            "category": "free_cloud",
            "badge": "免费 · 国内直连",
            "summary": "官方长期免费云端 FP16 原版 SenseVoiceSmall，中文与中英混排极准，原生带标点。",
            "requirements": "前往 cloud.siliconflow.cn 免费注册并创建 API Key（无需代理，不记录语音日志）。",
            "defaultBaseUrl": "https://api.siliconflow.cn/v1/audio/transcriptions",
            "defaultModel": "FunAudioLLM/SenseVoiceSmall",
            "requiresApiKey": true,
            "editableEndpoint": false,
            "available": true
        },
        {
            "id": "siliconflow_telespeech",
            "name": "硅基流动 · TeleSpeechASR",
            "category": "free_cloud",
            "badge": "免费 · 国内直连",
            "summary": "中国电信开源 TeleSpeech 中文语音模型，免费云端调用，适合纯中文长句。",
            "requirements": "与硅基流动共用同一免费 API Key（cloud.siliconflow.cn）。",
            "defaultBaseUrl": "https://api.siliconflow.cn/v1/audio/transcriptions",
            "defaultModel": "TeleAI/TeleSpeechASR",
            "requiresApiKey": true,
            "editableEndpoint": false,
            "available": true
        },
        {
            "id": "groq_whisper_turbo",
            "name": "Groq · Whisper v3 Turbo",
            "category": "free_cloud",
            "badge": "高免费额度 · 极速",
            "summary": "Groq 免费高速 Whisper Large v3 Turbo，识别约 0.3~0.8 秒，英文技术词与代码术语极准。",
            "requirements": "前往 console.groq.com 免费获取 API Key（电脑端开启代理即可稳定访问）。",
            "defaultBaseUrl": "https://api.groq.com/openai/v1/audio/transcriptions",
            "defaultModel": "whisper-large-v3-turbo",
            "requiresApiKey": true,
            "editableEndpoint": false,
            "available": true
        },
        {
            "id": "groq_whisper_v3",
            "name": "Groq · Whisper Large v3",
            "category": "free_cloud",
            "badge": "高免费额度 · 高精度",
            "summary": "完整版 Whisper Large v3，复杂口音与长句理解能力更强。",
            "requirements": "与 Groq 共用同一免费 API Key（console.groq.com）。",
            "defaultBaseUrl": "https://api.groq.com/openai/v1/audio/transcriptions",
            "defaultModel": "whisper-large-v3",
            "requiresApiKey": true,
            "editableEndpoint": false,
            "available": true
        },
        {
            "id": "local_sensevoice",
            "name": "本地离线 · SenseVoiceSmall",
            "category": "local_offline",
            "badge": "免费离线 · 零出网",
            "summary": "完全在你的电脑本地 CPU 运行（已移除问题流式模型，采用整段静音切片与防重保护）。",
            "requirements": "无需注册与 API Key；需电脑已缓存 SenseVoiceSmall 模型，首次启动预热约 15~25 秒。",
            "defaultBaseUrl": "",
            "defaultModel": "sense-voice-small",
            "requiresApiKey": false,
            "editableEndpoint": false,
            "available": has_local
        },
        {
            "id": "custom_openai",
            "name": "自定义 OpenAI 兼容语音接口",
            "category": "custom",
            "badge": "自定义 · 标准协议",
            "summary": "接入任意支持标准 /v1/audio/transcriptions 接口的云端或聚合平台。",
            "requirements": "填写完整 Base URL（或 /audio/transcriptions 地址）、模型名与可选 API Key。",
            "defaultBaseUrl": "",
            "defaultModel": "whisper-1",
            "requiresApiKey": false,
            "editableEndpoint": true,
            "available": true
        }
    ]);

    json!({
        "config": {
            "provider": cfg.provider,
            "providerName": active_name,
            "baseUrl": cfg.base_url,
            "model": cfg.model,
            "apiKeySet": !cfg.api_key.is_empty(),
            "apiKeyHint": key_hint,
        },
        "localAvailable": has_local,
        "providers": providers,
    })
}

pub fn load_voice_polish_config() -> VoicePolishConfig {
    VoicePolishConfig::default()
}

pub fn save_voice_polish_config(_cfg: VoicePolishConfig) -> Result<VoicePolishConfig, String> {
    Ok(VoicePolishConfig::default())
}

pub fn voice_polish_public_json(_cfg: &VoicePolishConfig) -> Value {
    json!({
        "enabled": false,
        "baseUrl": "",
        "model": "",
        "apiKeySet": false,
        "apiKeyHint": "",
    })
}

fn ensure_wav_16k_mono(raw: Vec<u8>) -> Vec<u8> {
    if raw.len() >= 44 && &raw[0..4] == b"RIFF" && &raw[8..12] == b"WAVE" {
        return raw;
    }
    let data_len = (raw.len() - (raw.len() % 2)) as u32;
    let mut wav = Vec::with_capacity(44 + data_len as usize);
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&(36u32.saturating_add(data_len)).to_le_bytes());
    wav.extend_from_slice(b"WAVE");
    wav.extend_from_slice(b"fmt ");
    wav.extend_from_slice(&16u32.to_le_bytes());
    wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
    wav.extend_from_slice(&1u16.to_le_bytes()); // Mono
    wav.extend_from_slice(&16000u32.to_le_bytes()); // 16kHz
    wav.extend_from_slice(&32000u32.to_le_bytes()); // ByteRate = 16000 * 1 * 2
    wav.extend_from_slice(&2u16.to_le_bytes()); // BlockAlign
    wav.extend_from_slice(&16u16.to_le_bytes()); // BitsPerSample
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_len.to_le_bytes());
    wav.extend_from_slice(&raw[..data_len as usize]);
    wav
}

fn build_audio_multipart(
    boundary: &str,
    wav_bytes: &[u8],
    model: &str,
    language: Option<&str>,
) -> Vec<u8> {
    let mut body = Vec::with_capacity(wav_bytes.len() + 512);
    let push_field = |buf: &mut Vec<u8>, name: &str, val: &str| {
        buf.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        buf.extend_from_slice(
            format!("Content-Disposition: form-data; name=\"{name}\"\r\n\r\n").as_bytes(),
        );
        buf.extend_from_slice(val.as_bytes());
        buf.extend_from_slice(b"\r\n");
    };

    push_field(&mut body, "model", model);
    push_field(&mut body, "response_format", "json");
    if let Some(lang) = language.filter(|l| matches!(*l, "zh" | "en" | "ja")) {
        push_field(&mut body, "language", lang);
    }

    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        b"Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n",
    );
    body.extend_from_slice(b"Content-Type: audio/wav\r\n\r\n");
    body.extend_from_slice(wav_bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    body
}

fn strip_asr_special_tags(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'<' && i + 1 < bytes.len() && bytes[i + 1] == b'|' {
            if let Some(end_rel) = input[i + 2..].find("|>") {
                i += 2 + end_rel + 2;
                continue;
            }
        }
        if let Some(ch) = input[i..].chars().next() {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    out.trim().to_string()
}

fn resolve_transcriptions_endpoint(base_url: &str) -> String {
    let clean = base_url.trim().trim_end_matches('/');
    if clean.ends_with("/audio/transcriptions") {
        clean.to_string()
    } else if clean.ends_with("/v1") || clean.ends_with("/openai/v1") {
        format!("{clean}/audio/transcriptions")
    } else {
        format!("{clean}/v1/audio/transcriptions")
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VoiceTranscribeRequest {
    #[serde(default)]
    pub audio_base64: String,
    #[serde(default)]
    pub pcm_base64: String,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub offset: u64,
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default)]
    pub draft_text: Option<String>,
    #[serde(default)]
    pub language: Option<String>,
    #[serde(default)]
    pub project_title: Option<String>,
    #[serde(default)]
    pub agent_name: Option<String>,
    #[serde(default)]
    pub recent_context: Option<String>,
    #[serde(default)]
    pub vocab_hints: Vec<String>,
}

struct RunningAsrWorker {
    stdin: ChildStdin,
    stdout: Lines<BufReader<ChildStdout>>,
    _child: Child,
}

pub struct VoiceAsrService {
    worker: Mutex<Option<RunningAsrWorker>>,
    http: Client,
}

impl Default for VoiceAsrService {
    fn default() -> Self {
        Self::new()
    }
}

fn find_worker_script() -> Option<PathBuf> {
    if let Ok(custom) = env::var("AGENT_BRIDGE_ASR_WORKER") {
        let p = PathBuf::from(custom);
        if p.exists() {
            return Some(p);
        }
    }
    if let Ok(exe) = env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            let sibling = exe_dir.join("scripts").join("voice_asr_worker.py");
            if sibling.exists() {
                return Some(sibling);
            }
            if let Some(parent) = exe_dir.parent() {
                let up = parent.join("scripts").join("voice_asr_worker.py");
                if up.exists() {
                    return Some(up);
                }
            }
        }
    }
    if let Ok(cwd) = env::current_dir() {
        let p = cwd.join("scripts").join("voice_asr_worker.py");
        if p.exists() {
            return Some(p);
        }
    }
    None
}

impl VoiceAsrService {
    pub fn new() -> Self {
        let http = Client::builder()
            .user_agent("AgentBridgeASR/3.0")
            .timeout(Duration::from_secs(35))
            .build()
            .unwrap_or_else(|_| Client::new());
        Self {
            worker: Mutex::new(None),
            http,
        }
    }

    /// Pre-warm local Python SenseVoice worker only when local_sensevoice is selected.
    pub fn prewarm(self: &Arc<Self>) {
        let cfg = load_voice_asr_config();
        if cfg.provider != "local_sensevoice" {
            return;
        }
        let svc = Arc::clone(self);
        tokio::spawn(async move {
            let mut guard = svc.worker.lock().await;
            if guard.is_none() {
                match Self::spawn_worker().await {
                    Ok(w) => {
                        *guard = Some(w);
                        tracing::info!("Local offline SenseVoice worker pre-warmed");
                    }
                    Err(err) => {
                        tracing::warn!("Voice ASR pre-warm skipped: {err}");
                    }
                }
            }
        });
    }

    async fn spawn_worker() -> Result<RunningAsrWorker, String> {
        let script = find_worker_script()
            .ok_or_else(|| "找不到语音识别脚本 scripts/voice_asr_worker.py".to_string())?;
        let py = env::var("AGENT_BRIDGE_PYTHON").unwrap_or_else(|_| "python".to_string());

        let mut cmd = Command::new(py);
        cmd.arg("-u")
            .arg(&script)
            .env("PYTHONIOENCODING", "utf-8")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);

        #[cfg(windows)]
        {
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("启动本地语音识别进程失败: {e}"))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "无法获取语音进程 stdin".to_string())?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| "无法获取语音进程 stdout".to_string())?;
        let mut lines = BufReader::new(stdout).lines();

        match tokio::time::timeout(Duration::from_secs(30), lines.next_line()).await {
            Ok(Ok(Some(_ready_line))) => Ok(RunningAsrWorker {
                stdin,
                stdout: lines,
                _child: child,
            }),
            Ok(Ok(None)) => Err("本地语音识别进程提前退出（请确认已安装 sherpa-onnx）".into()),
            Ok(Err(e)) => Err(format!("读取语音识别进程状态失败: {e}")),
            Err(_) => Err("本地语音识别进程启动超时".into()),
        }
    }

    async fn transcribe_cloud(
        &self,
        cfg: &VoiceAsrConfig,
        raw_audio: Vec<u8>,
        language: Option<&str>,
    ) -> Result<Value, (u16, String)> {
        let t0 = Instant::now();
        let (provider_label, default_url, default_model) = provider_defaults(&cfg.provider);
        let raw_url = if cfg.base_url.is_empty() {
            default_url
        } else {
            cfg.base_url.as_str()
        };
        let model = if cfg.model.is_empty() {
            default_model
        } else {
            cfg.model.as_str()
        };
        if raw_url.is_empty() || model.is_empty() {
            return Err((400, "云端语音接口配置不完整，请在设置中重新配置".into()));
        }

        let endpoint = resolve_transcriptions_endpoint(raw_url);
        let wav = ensure_wav_16k_mono(raw_audio);
        let boundary = format!("----AgentBridgeASR{}", Uuid::new_v4().simple());
        let body = build_audio_multipart(&boundary, &wav, model, language);

        let is_local_url = endpoint.contains("127.0.0.1") || endpoint.contains("localhost");
        let client = if is_local_url {
            Client::builder()
                .no_proxy()
                .timeout(Duration::from_secs(35))
                .build()
                .unwrap_or_else(|_| self.http.clone())
        } else {
            self.http.clone()
        };

        let mut req_builder = client
            .post(&endpoint)
            .header(
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            )
            .body(body);
        if !cfg.api_key.is_empty() {
            req_builder = req_builder.bearer_auth(&cfg.api_key);
        }

        let resp = req_builder
            .send()
            .await
            .map_err(|e| (502, format!("{provider_label} 请求失败: {e}")))?;

        let status = resp.status();
        let resp_text = resp
            .text()
            .await
            .map_err(|e| (502, format!("读取 {provider_label} 响应失败: {e}")))?;

        if !status.is_success() {
            let err_msg = serde_json::from_str::<Value>(&resp_text)
                .ok()
                .and_then(|v| {
                    v.get("error")
                        .and_then(|e| e.get("message").or(Some(e)))
                        .and_then(|m| m.as_str())
                        .map(|s| s.to_string())
                        .or_else(|| v.get("message").and_then(|m| m.as_str()).map(|s| s.to_string()))
                })
                .unwrap_or_else(|| {
                    let preview: String = resp_text.chars().take(160).collect();
                    format!("HTTP {} {}", status.as_u16(), preview)
                });
            let code = if status.as_u16() == 401 || status.as_u16() == 403 {
                401
            } else {
                502
            };
            return Err((code, format!("{provider_label} 返回错误: {err_msg}")));
        }

        let parsed_text = serde_json::from_str::<Value>(&resp_text)
            .ok()
            .and_then(|v| v.get("text").and_then(|t| t.as_str()).map(|s| s.to_string()))
            .unwrap_or(resp_text);
        let cleaned = strip_asr_special_tags(&parsed_text);
        let duration_ms = t0.elapsed().as_millis() as u64;

        Ok(json!({
            "ok": true,
            "mode": "final",
            "engine": cfg.provider,
            "engineLabel": provider_label,
            "text": cleaned,
            "durationMs": duration_ms,
        }))
    }

    pub async fn transcribe(&self, req: VoiceTranscribeRequest) -> Result<Value, (u16, String)> {
        let mode = req.mode.unwrap_or_else(|| "final".into());
        if mode == "cancel" {
            return Ok(json!({ "ok": true, "mode": "cancel", "text": "" }));
        }
        let cfg = load_voice_asr_config();

        if cfg.provider != "local_sensevoice" {
            if mode == "partial" {
                return Ok(json!({ "ok": true, "mode": "partial", "busy": true, "text": "" }));
            }
            let b64 = if !req.audio_base64.trim().is_empty() {
                req.audio_base64.trim()
            } else {
                req.pcm_base64.trim()
            };
            if b64.is_empty() {
                return Err((400, "录音时间过短，请重试".into()));
            }
            let raw = BASE64_STD
                .decode(b64)
                .map_err(|_| (400, "无效的音频编码数据".into()))?;
            if raw.len() < 1600 {
                return Err((400, "录音时间过短，请重试".into()));
            }
            return self
                .transcribe_cloud(&cfg, raw, req.language.as_deref())
                .await;
        }

        let has_session = req
            .session_id
            .as_deref()
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);
        if mode != "status"
            && req.pcm_base64.trim().is_empty()
            && req.audio_base64.trim().is_empty()
            && !has_session
        {
            return Err((400, "录音时间过短，请重试".into()));
        }

        let req_id = Uuid::new_v4().to_string();
        let payload = json!({
            "id": req_id,
            "sessionId": req.session_id.unwrap_or_default(),
            "offset": req.offset,
            "pcmBase64": req.pcm_base64.trim(),
            "audioBase64": req.audio_base64.trim(),
            "mode": mode,
            "draftText": req.draft_text.unwrap_or_default(),
            "language": req.language.unwrap_or_else(|| "auto".into()),
            "projectTitle": req.project_title.unwrap_or_default(),
            "agentName": req.agent_name.unwrap_or_default(),
            "recentContext": req.recent_context.unwrap_or_default(),
            "vocabHints": req.vocab_hints,
        });

        self.send_to_worker(payload).await
    }

    /// Backwards-compatible handler for WebSocket voice frames if an older client sends them.
    pub async fn handle_ws_frame(&self, frame: Value) -> Option<Value> {
        let frame_type = frame.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let session_id = frame
            .get("sessionId")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let mode = match frame_type {
            "voice.start" => "start",
            "voice.chunk" => "partial",
            "voice.stop" => "final",
            "voice.cancel" => "cancel",
            _ => return None,
        };
        if mode == "start" || mode == "cancel" || mode == "partial" {
            return None;
        }
        let req = VoiceTranscribeRequest {
            audio_base64: frame
                .get("audioBase64")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            pcm_base64: frame
                .get("pcmBase64")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            session_id: Some(session_id.clone()),
            offset: frame.get("offset").and_then(|v| v.as_u64()).unwrap_or(0),
            mode: Some("final".into()),
            draft_text: None,
            language: frame
                .get("language")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string()),
            project_title: None,
            agent_name: None,
            recent_context: None,
            vocab_hints: Vec::new(),
        };
        match self.transcribe(req).await {
            Ok(res) => Some(json!({
                "type": "voice.final",
                "sessionId": session_id,
                "text": res.get("text").and_then(|v| v.as_str()).unwrap_or(""),
                "engine": res.get("engine").and_then(|v| v.as_str()).unwrap_or("local_sensevoice"),
                "engineLabel": res.get("engineLabel").and_then(|v| v.as_str()).unwrap_or(""),
                "durationMs": res.get("durationMs").and_then(|v| v.as_u64()).unwrap_or(0),
            })),
            Err((_, msg)) => Some(json!({
                "type": "voice.error",
                "sessionId": session_id,
                "mode": "final",
                "error": msg,
            })),
        }
    }

    async fn send_to_worker(&self, payload: Value) -> Result<Value, (u16, String)> {
        let mut guard = self.worker.lock().await;
        if guard.is_none() {
            let w = Self::spawn_worker().await.map_err(|e| (503, e))?;
            *guard = Some(w);
        }

        let line = serde_json::to_string(&payload).map_err(|e| (500, e.to_string()))?;
        let timeout_secs = 45;
        let attempt = Self::exchange_once(guard.as_mut().unwrap(), &line, timeout_secs).await;
        match attempt {
            Ok(val) => Ok(val),
            Err((true, msg)) => Err((503, msg)),
            Err((false, err)) => {
                *guard = None;
                let w = Self::spawn_worker()
                    .await
                    .map_err(|e| (503, format!("{err}; 重启失败: {e}")))?;
                *guard = Some(w);
                Self::exchange_once(guard.as_mut().unwrap(), &line, timeout_secs)
                    .await
                    .map_err(|(_, e)| (500, e))
            }
        }
    }

    async fn exchange_once(
        worker: &mut RunningAsrWorker,
        line: &str,
        timeout_secs: u64,
    ) -> Result<Value, (bool, String)> {
        worker
            .stdin
            .write_all(line.as_bytes())
            .await
            .map_err(|e| (false, format!("发送语音任务失败: {e}")))?;
        worker
            .stdin
            .write_all(b"\n")
            .await
            .map_err(|e| (false, format!("发送语音任务失败: {e}")))?;
        worker
            .stdin
            .flush()
            .await
            .map_err(|e| (false, format!("刷新语音管道失败: {e}")))?;

        let resp_line =
            tokio::time::timeout(Duration::from_secs(timeout_secs), worker.stdout.next_line())
                .await
                .map_err(|_| (false, "语音识别超时，请重试".to_string()))?
                .map_err(|e| (false, format!("读取语音识别结果失败: {e}")))?
                .ok_or_else(|| (false, "本地语音识别进程已退出".to_string()))?;

        let parsed: Value = serde_json::from_str(&resp_line)
            .map_err(|e| (false, format!("解析语音识别结果失败: {e}")))?;
        if parsed.get("ok").and_then(|v| v.as_bool()) == Some(true) {
            Ok(parsed)
        } else {
            let msg = parsed
                .get("error")
                .and_then(|v| v.as_str())
                .unwrap_or("语音识别失败");
            Err((true, msg.to_string()))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wraps_raw_pcm_in_valid_wav_header() {
        let pcm = vec![0u8; 3200];
        let wav = ensure_wav_16k_mono(pcm);
        assert_eq!(wav.len(), 3244);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(&wav[8..12], b"WAVE");
        assert_eq!(&wav[36..40], b"data");
    }

    #[test]
    fn strips_sensevoice_special_tags() {
        assert_eq!(
            strip_asr_special_tags("<|zh|><|NEUTRAL|><|Speech|>你好，世界！"),
            "你好，世界！"
        );
    }

    #[test]
    fn resolves_openai_audio_endpoint() {
        assert_eq!(
            resolve_transcriptions_endpoint("https://api.siliconflow.cn/v1"),
            "https://api.siliconflow.cn/v1/audio/transcriptions"
        );
        assert_eq!(
            resolve_transcriptions_endpoint("https://api.groq.com/openai/v1/audio/transcriptions"),
            "https://api.groq.com/openai/v1/audio/transcriptions"
        );
    }
}
