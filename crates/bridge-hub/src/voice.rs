use std::env;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::Mutex;
use uuid::Uuid;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VoiceTranscribeRequest {
    pub audio_base64: String,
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
        Self {
            worker: Mutex::new(None),
        }
    }

    async fn spawn_worker() -> Result<RunningAsrWorker, String> {
        let script = find_worker_script()
            .ok_or_else(|| "找不到语音识别脚本 scripts/voice_asr_worker.py".to_string())?;
        let py = env::var("AGENT_BRIDGE_PYTHON").unwrap_or_else(|_| "python".to_string());

        let mut cmd = Command::new(py);
        cmd.arg(&script)
            .env("PYTHONIOENCODING", "utf-8")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);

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

        // Wait for ready banner
        match tokio::time::timeout(Duration::from_secs(20), lines.next_line()).await {
            Ok(Ok(Some(_ready_line))) => Ok(RunningAsrWorker {
                stdin,
                stdout: lines,
                _child: child,
            }),
            Ok(Ok(None)) => Err("本地语音识别进程提前退出（请确认已安装 faster-whisper）".into()),
            Ok(Err(e)) => Err(format!("读取语音识别进程状态失败: {e}")),
            Err(_) => Err("本地语音识别进程启动超时".into()),
        }
    }

    pub async fn transcribe(&self, req: VoiceTranscribeRequest) -> Result<Value, (u16, String)> {
        let audio_bytes = STANDARD
            .decode(req.audio_base64.trim())
            .map_err(|e| (400, format!("音频 Base64 解码失败: {e}")))?;
        if audio_bytes.len() < 44 {
            return Err((400, "录音时间过短，请重试".into()));
        }

        let temp_path = env::temp_dir().join(format!("agent-bridge-asr-{}.wav", Uuid::new_v4()));
        tokio::fs::write(&temp_path, &audio_bytes)
            .await
            .map_err(|e| (500, format!("写入临时音频文件失败: {e}")))?;

        let req_id = Uuid::new_v4().to_string();
        let payload = json!({
            "id": req_id,
            "audioPath": temp_path.to_string_lossy().to_string(),
            "mode": req.mode.unwrap_or_else(|| "final".into()),
            "draftText": req.draft_text.unwrap_or_default(),
            "language": req.language.unwrap_or_else(|| "auto".into()),
            "projectTitle": req.project_title.unwrap_or_default(),
            "agentName": req.agent_name.unwrap_or_default(),
            "recentContext": req.recent_context.unwrap_or_default(),
            "vocabHints": req.vocab_hints,
        });

        let outcome = self.send_to_worker(payload).await;
        let _ = tokio::fs::remove_file(&temp_path).await;
        outcome
    }

    async fn send_to_worker(&self, payload: Value) -> Result<Value, (u16, String)> {
        let mut guard = self.worker.lock().await;
        if guard.is_none() {
            let w = Self::spawn_worker().await.map_err(|e| (503, e))?;
            *guard = Some(w);
        }

        let line = serde_json::to_string(&payload).map_err(|e| (500, e.to_string()))?;
        let attempt = Self::exchange_once(guard.as_mut().unwrap(), &line).await;
        match attempt {
            Ok(val) => Ok(val),
            Err(err) => {
                // Retry once after clean worker respawn in case Python worker exited
                *guard = None;
                let w = Self::spawn_worker()
                    .await
                    .map_err(|e| (503, format!("{err}; 重启失败: {e}")))?;
                *guard = Some(w);
                Self::exchange_once(guard.as_mut().unwrap(), &line)
                    .await
                    .map_err(|e| (500, e))
            }
        }
    }

    async fn exchange_once(worker: &mut RunningAsrWorker, line: &str) -> Result<Value, String> {
        worker
            .stdin
            .write_all(line.as_bytes())
            .await
            .map_err(|e| format!("发送语音任务失败: {e}"))?;
        worker
            .stdin
            .write_all(b"\n")
            .await
            .map_err(|e| format!("发送语音任务失败: {e}"))?;
        worker
            .stdin
            .flush()
            .await
            .map_err(|e| format!("刷新语音管道失败: {e}"))?;

        let resp_line = tokio::time::timeout(Duration::from_secs(60), worker.stdout.next_line())
            .await
            .map_err(|_| "语音识别超时（首次加载模型可能需要几秒，请重试）".to_string())?
            .map_err(|e| format!("读取语音识别结果失败: {e}"))?
            .ok_or_else(|| "本地语音识别进程已退出".to_string())?;

        let parsed: Value = serde_json::from_str(&resp_line)
            .map_err(|e| format!("解析语音识别结果失败: {e}"))?;
        if parsed.get("ok").and_then(|v| v.as_bool()) == Some(true) {
            Ok(parsed)
        } else {
            let msg = parsed
                .get("error")
                .and_then(|v| v.as_str())
                .unwrap_or("语音识别失败");
            Err(msg.to_string())
        }
    }
}
