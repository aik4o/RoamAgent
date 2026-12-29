use std::collections::{HashMap, HashSet};
use std::env;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use bridge_protocol::{
    AdapterToHubFrame, AgentCapabilities, AgentDescriptor, BridgeMessage, BridgeSessionSummary,
    BridgeWorkspace, HubToAdapterFrame, MessageBlock, MessagesPage,
};
use reqwest::Client;
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use tokio::sync::{mpsc, RwLock};

use crate::adapter_bus::HubBus;

#[cfg(windows)]
mod discovery;
mod local_projects;
mod questions;
mod options;
mod side_chats;

const AGENT_ID: &str = "antigravity";
const LANGUAGE_SERVICE: &str = "exa.language_server_pb.LanguageServerService";
const PREVIEW_MAX_CHARS: usize = 600;

#[derive(Clone)]
pub struct AntigravityConfig {
    pub ls_address: Option<String>,
    pub csrf_token: Option<String>,
    pub app_data_dir: PathBuf,
}

#[derive(PartialEq)]
struct LocalConnection {
    address: std::net::SocketAddr,
    csrf: reqwest::header::HeaderValue,
}

impl LocalConnection {
    fn new(address: std::net::SocketAddr, token: &str) -> Option<Self> {
        if !address.ip().is_loopback() || address.port() == 0 || token.trim().is_empty() {
            return None;
        }
        let mut csrf = reqwest::header::HeaderValue::from_str(token).ok()?;
        csrf.set_sensitive(true);
        Some(Self { address, csrf })
    }
}

impl AntigravityConfig {
    pub fn from_env_and_args(ls_address: Option<String>, csrf_token: Option<String>) -> Option<Self> {
        let app_data_dir = env::var("ANTIGRAVITY_APP_DATA_DIR")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                let home = env::var_os("USERPROFILE").or_else(|| env::var_os("HOME"))?;
                Some(PathBuf::from(home).join(".gemini").join("antigravity"))
            })?;

        // Command-line overrides are explicit. The startup environment can
        // contain a previous instance's port and token, so discovery wins over it.
        #[cfg(windows)]
        if ls_address.is_none() && csrf_token.is_none() && app_data_dir.join("daemon").is_dir() {
            return Some(Self { app_data_dir, ls_address: None, csrf_token: None });
        }

        let ls = ls_address.or_else(|| {
            env::var("ANTIGRAVITY_LS_ADDRESS")
                .ok()
                .filter(|s| !s.trim().is_empty())
        });
        let csrf = csrf_token.or_else(|| {
            env::var("ANTIGRAVITY_CSRF_TOKEN")
                .ok()
                .filter(|s| !s.trim().is_empty())
        });

        if ls.is_none() && !app_data_dir.join("conversation_summaries.db").exists() {
            return None;
        }

        Some(Self {
            ls_address: ls,
            csrf_token: csrf,
            app_data_dir,
        })
    }

    fn has_live_api(&self) -> bool {
        (self.ls_address.is_some() && self.csrf_token.is_some())
            || (cfg!(windows) && self.ls_address.is_none() && self.csrf_token.is_none())
    }

    async fn connection(&self) -> Option<LocalConnection> {
        #[cfg(windows)]
        if self.ls_address.is_none() && self.csrf_token.is_none() {
            let dir = self.app_data_dir.join("daemon");
            return tokio::task::spawn_blocking(move || discovery::discover(&dir)).await.ok()?;
        }
        LocalConnection::new(
            local_endpoint(self.ls_address.as_deref()?)?,
            self.csrf_token.as_deref()?,
        )
    }
}

struct AntigravityAdapterState {
    bus: Arc<HubBus>,
    cfg: AntigravityConfig,
    http: Client,
    followed_sessions: RwLock<HashMap<String, i64>>,
    selected_models: RwLock<HashMap<String, String>>,
    last_workspaces: RwLock<HashMap<String, BridgeWorkspace>>,
    last_sessions: RwLock<HashMap<String, BridgeSessionSummary>>,
    side_parents: RwLock<HashMap<String, String>>,
    awaiting_listing: RwLock<HashMap<String, Instant>>,
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn truncate_preview(text: &str, max_chars: usize) -> (String, bool, usize) {
    let total = text.chars().count();
    if total <= max_chars {
        (text.to_string(), false, total)
    } else {
        let preview: String = text.chars().take(max_chars).collect();
        (format!("{preview}..."), true, total)
    }
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hex_str = std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or("");
            if let Ok(b) = u8::from_str_radix(hex_str, 16) {
                out.push(b);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

fn decode_file_uri(uri: &str) -> String {
    let decoded = percent_decode(uri.trim());
    let stripped = decoded
        .strip_prefix("file:///")
        .or_else(|| decoded.strip_prefix("file://"))
        .unwrap_or(&decoded);
    if cfg!(windows) {
        stripped.replace('/', "\\")
    } else {
        stripped.to_string()
    }
}

fn basename_of_path(path: &str) -> String {
    let trimmed = path.trim_end_matches(['\\', '/']);
    trimmed
        .rsplit(['\\', '/'])
        .next()
        .unwrap_or(trimmed)
        .to_string()
}

/// Parse RFC3339 timestamp (`2026-12-25T11:59:55.554Z` or `2026-12-25 11:59:55+00:00`) to epoch ms.
pub(crate) fn parse_iso_to_ms(s: &str) -> i64 {
    let s = s.trim();
    if s.len() < 19 {
        return 0;
    }
    let b = s.as_bytes();
    let parse_num = |range: std::ops::Range<usize>| -> Option<i64> {
        std::str::from_utf8(&b[range]).ok()?.parse::<i64>().ok()
    };
    let (Some(year), Some(month), Some(day), Some(hour), Some(min), Some(sec)) = (
        parse_num(0..4),
        parse_num(5..7),
        parse_num(8..10),
        parse_num(11..13),
        parse_num(14..16),
        parse_num(17..19),
    ) else {
        return 0;
    };

    // Civil date to days since 1970-01-01 (Howard Hinnant algorithm)
    let y = year - if month <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = month;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;

    let secs = days * 86400 + hour * 3600 + min * 60 + sec;
    secs * 1000
}

fn clean_user_request_text(raw: &str) -> String {
    let mut text = raw.trim().to_string();
    if let Some(start) = text.find("<USER_REQUEST>") {
        let after = &text[start + "<USER_REQUEST>".len()..];
        if let Some(end) = after.find("</USER_REQUEST>") {
            text = after[..end].trim().to_string();
        } else {
            text = after.trim().to_string();
        }
    }
    if let Some(meta_idx) = text.find("<ADDITIONAL_METADATA>") {
        text = text[..meta_idx].trim().to_string();
    }
    text
}

fn custom_workspaces_file() -> Option<PathBuf> {
    let home = env::var_os("USERPROFILE").or_else(|| env::var_os("HOME"))?;
    Some(
        PathBuf::from(home)
            .join(".agent-bridge")
            .join("antigravity-workspaces.json"),
    )
}

fn load_custom_workspaces() -> Vec<BridgeWorkspace> {
    let Some(path) = custom_workspaces_file() else {
        return Vec::new();
    };
    let Ok(raw) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    serde_json::from_str::<Vec<BridgeWorkspace>>(&raw).unwrap_or_default()
}

fn save_custom_workspace(
    db_path: &Path,
    path: &str,
    custom_title: Option<&str>,
) -> Result<BridgeWorkspace, String> {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return Err("项目路径不能为空".into());
    }
    let dir = PathBuf::from(trimmed);
    if !dir.exists() {
        std::fs::create_dir_all(&dir).map_err(|e| format!("无法创建目录 {trimmed}: {e}"))?;
    } else if !dir.is_dir() {
        return Err(format!("路径不是文件夹: {trimmed}"));
    }

    let canonical = dir.to_string_lossy().to_string();
    let norm = canonical
        .replace('/', "\\")
        .trim_end_matches('\\')
        .to_lowercase();

    let mut list = load_custom_workspaces();
    // Keep the mobile ID (including existing drafts) after the first native conversation.
    if let Some(ws) = list.iter().find(|w| {
        w.path.replace('/', "\\").trim_end_matches('\\').to_lowercase() == norm
    }) {
        return Ok(ws.clone());
    }

    // If this folder already belongs to an existing Antigravity project in SQLite, reuse it.
    for existing in load_projects_from_sqlite(db_path) {
        let ex_norm = existing
            .path
            .replace('/', "\\")
            .trim_end_matches('\\')
            .to_lowercase();
        if !ex_norm.is_empty() && ex_norm == norm {
            return Ok(existing);
        }
    }

    let default_name = basename_of_path(&canonical);
    let title = custom_title
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&default_name)
        .to_string();
    let now = now_ms().to_string();
    let ws = BridgeWorkspace {
        id: format!("custom-{}", uuid::Uuid::new_v4()),
        agent_id: AGENT_ID.to_string(),
        title,
        path: canonical,
        session_ids: Vec::new(),
        created_at: now.clone(),
        updated_at: now,
    };

    list.insert(0, ws.clone());
    if let Some(file_path) = custom_workspaces_file() {
        if let Some(parent) = file_path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let encoded = serde_json::to_string_pretty(&list).map_err(|e| e.to_string())?;
        std::fs::write(&file_path, encoded).map_err(|e| format!("保存项目失败: {e}"))?;
    }
    Ok(ws)
}

fn load_projects_from_sqlite(db_path: &Path) -> Vec<BridgeWorkspace> {
    if !db_path.exists() {
        return Vec::new();
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let Ok(conn) = Connection::open_with_flags(db_path, flags) else {
        return Vec::new();
    };
    let mut stmt = match conn.prepare(
        "SELECT cs.project_id,
                MAX(cs.workspace_uris) AS uris,
                MAX(COALESCE(fts.project, '')) AS proj_name,
                MAX(cs.last_modified_time) AS latest_mod
         FROM conversation_summaries cs
         LEFT JOIN conversations_fts fts ON fts.conversation_id = cs.conversation_id
         WHERE cs.project_id != ''
           AND cs.project_id != 'outside-of-project'
           AND cs.project_id != 'default-cli-project'
         GROUP BY cs.project_id
         ORDER BY latest_mod DESC",
    ) {
        Ok(s) => s,
        Err(_) => return Vec::new(),
    };

    let rows = match stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1).unwrap_or_default(),
            row.get::<_, String>(2).unwrap_or_default(),
            row.get::<_, String>(3).unwrap_or_default(),
        ))
    }) {
        Ok(r) => r,
        Err(_) => return Vec::new(),
    };

    let mut out = Vec::new();
    for item in rows.flatten() {
        let (project_id, uris_json, proj_name, latest_mod) = item;
        let first_path = serde_json::from_str::<Vec<String>>(&uris_json)
            .ok()
            .and_then(|v| v.into_iter().next())
            .map(|u| decode_file_uri(&u))
            .unwrap_or_default();

        let title = if !proj_name.trim().is_empty() {
            proj_name.trim().to_string()
        } else if !first_path.is_empty() {
            basename_of_path(&first_path)
        } else {
            let short: String = project_id.chars().take(8).collect();
            format!("项目 {short}")
        };

        out.push(BridgeWorkspace {
            id: project_id,
            agent_id: AGENT_ID.to_string(),
            title,
            path: first_path,
            session_ids: Vec::new(),
            created_at: latest_mod.clone(),
            updated_at: latest_mod,
        });
    }
    out
}

fn load_sessions_from_sqlite_fallback(db_path: &Path) -> Vec<BridgeSessionSummary> {
    if !db_path.exists() {
        return Vec::new();
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let Ok(conn) = Connection::open_with_flags(db_path, flags) else {
        return Vec::new();
    };
    let mut stmt = match conn.prepare(
        "SELECT conversation_id, title, preview, project_id, status, last_modified_time
         FROM conversation_summaries
         WHERE parent_conversation_id = ''
         ORDER BY last_modified_time DESC
         LIMIT 80",
    ) {
        Ok(s) => s,
        Err(_) => return Vec::new(),
    };

    let rows = match stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1).unwrap_or_default(),
            row.get::<_, String>(2).unwrap_or_default(),
            row.get::<_, String>(3).unwrap_or_default(),
            row.get::<_, String>(4).unwrap_or_default(),
            row.get::<_, String>(5).unwrap_or_default(),
        ))
    }) {
        Ok(r) => r,
        Err(_) => return Vec::new(),
    };

    let mut out = Vec::new();
    for (id, title, preview, project_id, status, modified) in rows.flatten() {
        let raw_title = if !title.trim().is_empty() {
            title.trim()
        } else if !preview.trim().is_empty() {
            preview.trim()
        } else {
            "新对话"
        };
        let (clean_title, _, _) = truncate_preview(raw_title.lines().next().unwrap_or(raw_title), 64);
        let ws_id = if project_id.is_empty() || project_id == "outside-of-project" {
            None
        } else {
            Some(project_id)
        };
        out.push(BridgeSessionSummary {
            id,
            agent_id: AGENT_ID.to_string(),
            workspace_id: ws_id,
            title: clean_title,
            cwd: None,
            updated_at: parse_iso_to_ms(&modified),
            running: status.contains("RUNNING"),
            blank: title.is_empty() && preview.is_empty(),
            archived: false,
            pinned: false,
            model: None,
        });
    }
    out
}

fn is_user_question_tool(name: &str) -> bool {
    matches!(
        name.trim().to_ascii_lowercase().as_str(),
        "ask_question" | "askuserquestion" | "ask_user_question" | "request_user_input"
    )
}

fn parse_user_question_args(args: &Value) -> Option<Value> {
    let raw_q = args.get("questions")?;
    let parsed_q: Value = match raw_q {
        Value::Array(_) => raw_q.clone(),
        Value::String(s) => serde_json::from_str::<Value>(s).ok()?,
        _ => return None,
    };
    let arr = parsed_q.as_array()?;
    let mut normalized = Vec::new();
    for item in arr {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let question = obj
            .get("question")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if question.is_empty() {
            continue;
        }
        let is_multi = obj
            .get("is_multi_select")
            .or_else(|| obj.get("isMultiSelect"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let options: Vec<String> = obj
            .get("options")
            .and_then(|v| v.as_array())
            .map(|opts| {
                opts.iter()
                    .filter_map(|o| match o {
                        Value::String(s) => {
                            let t = s.trim();
                            (!t.is_empty()).then(|| t.to_string())
                        }
                        Value::Object(m) => m
                            .get("label")
                            .or_else(|| m.get("text"))
                            .or_else(|| m.get("value"))
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(String::from),
                        _ => None,
                    })
                    .collect()
            })
            .unwrap_or_default();
        normalized.push(json!({
            "question": question,
            "options": options,
            "isMultiSelect": is_multi,
        }));
    }
    if normalized.is_empty() {
        None
    } else {
        Some(Value::Array(normalized))
    }
}

fn extract_question_answer_lines(text: &str) -> Option<String> {
    let lines: Vec<&str> = text
        .lines()
        .map(str::trim)
        .filter(|l| {
            l.strip_prefix('A').and_then(|s| s.split_once(':'))
                .is_some_and(|(n, _)| n.parse::<usize>().is_ok_and(|i| i > 0))
        })
        .collect();
    if !lines.first().is_some_and(|l| l.starts_with("A1:")) {
        None
    } else {
        Some(lines.join("\n"))
    }
}

fn parse_transcript_line(val: &Value, full_detail: bool) -> Option<BridgeMessage> {
    let step_idx = val.get("step_index").and_then(|v| v.as_i64())?;
    let seq = step_idx + 1;
    let time = val
        .get("created_at")
        .and_then(|v| v.as_str())
        .map(parse_iso_to_ms)
        .filter(|&t| t > 0)
        .unwrap_or_else(now_ms);
    let kind = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    let source = val.get("source").and_then(|v| v.as_str()).unwrap_or("");
    let limit = if full_detail { usize::MAX } else { PREVIEW_MAX_CHARS };

    match kind {
        "USER_INPUT" if source == "USER_EXPLICIT" => {
            let content = val.get("content").and_then(|v| v.as_str()).unwrap_or("");
            let cleaned = clean_user_request_text(content);
            if cleaned.is_empty() {
                return None;
            }
            Some(BridgeMessage {
                seq,
                time,
                role: "user".into(),
                blocks: vec![MessageBlock::Text { text: cleaned }],
                interrupted: None,
                streaming: None,
            })
        }
        "PLANNER_RESPONSE" => {
            let mut blocks = Vec::new();
            if let Some(thinking) = val
                .get("thinking")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let (t_prev, _, _) = truncate_preview(thinking, limit);
                blocks.push(MessageBlock::Reasoning { text: t_prev });
            }
            if let Some(content) = val
                .get("content")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                blocks.push(MessageBlock::Text {
                    text: content.to_string(),
                });
            }
            if let Some(calls) = val.get("tool_calls").and_then(|v| v.as_array()) {
                for (i, tc) in calls.iter().enumerate() {
                    let name = tc
                        .get("name")
                        .and_then(|v| v.as_str())
                        .unwrap_or("tool")
                        .to_string();
                    let call_id = tc
                        .get("id")
                        .and_then(|v| v.as_str())
                        .map(String::from)
                        .unwrap_or_else(|| format!("tc_{seq}_{i}"));
                    let args_val = tc.get("args").or_else(|| tc.get("arguments"));
                    if is_user_question_tool(&name) {
                        if let Some(questions) = args_val.and_then(parse_user_question_args) {
                            blocks.push(MessageBlock::UserQuestion {
                                // Each tool occupies a step after its planner, in call order.
                                call_id: questions::call_id(seq + i as i64, &questions),
                                questions,
                                answered: false,
                                answer_summary: None,
                            });
                            continue;
                        }
                    }
                    let args_str = args_val.map(|v| v.to_string()).unwrap_or_default();
                    let (arg_prev, arg_trunc, _) = truncate_preview(&args_str, limit);
                    blocks.push(MessageBlock::ToolCall {
                        call_id,
                        name,
                        arguments_preview: arg_prev,
                        arguments_truncated: arg_trunc,
                    });
                }
            }
            if blocks.is_empty() {
                return None;
            }
            Some(BridgeMessage {
                seq,
                time,
                role: "assistant".into(),
                blocks,
                interrupted: None,
                streaming: None,
            })
        }
        "GENERIC" if source == "MODEL" => {
            let content = val
                .get("content")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())?;
            let is_error = val
                .get("exit_code")
                .and_then(|v| v.as_i64())
                .map(|c| c != 0)
                .unwrap_or(false);
            let (out_prev, out_trunc, total_chars) = truncate_preview(content, limit);
            Some(BridgeMessage {
                seq,
                time,
                role: "assistant".into(),
                blocks: vec![MessageBlock::ToolResult {
                    call_id: format!("step_{seq}"),
                    name: Some("tool".into()),
                    is_error,
                    output_preview: out_prev,
                    output_truncated: out_trunc,
                    total_chars,
                }],
                interrupted: None,
                streaming: None,
            })
        }
        "ERROR_MESSAGE" => {
            let err_text = val
                .get("error")
                .and_then(|v| v.as_str())
                .unwrap_or("运行出错");
            Some(BridgeMessage {
                seq,
                time,
                role: "assistant".into(),
                blocks: vec![MessageBlock::Text {
                    text: format!("⚠️ {err_text}"),
                }],
                interrupted: Some(true),
                streaming: None,
            })
        }
        _ => None,
    }
}

fn parse_transcript_str(raw: &str, full_detail: bool) -> Vec<BridgeMessage> {
    let mut msgs = Vec::new();
    let mut results = HashMap::new();
    for val in raw.lines().filter_map(|line| serde_json::from_str::<Value>(line).ok()) {
        let Some(msg) = parse_transcript_line(&val, full_detail) else { continue };
        if val["status"] == "DONE"
            && matches!(msg.blocks.first(), Some(MessageBlock::ToolResult { is_error: false, .. }))
        {
            if let Some(summary) = val["content"].as_str().filter(|s| s.contains("A1:"))
                .and_then(extract_question_answer_lines)
            {
                results.insert(msg.seq - 1, (msgs.len(), summary));
            }
        }
        msgs.push(msg);
    }
    // Associate only the exact completed tool step, including when JSONL lines arrive out of order.
    let mut linked = Vec::new();
    for msg in &mut msgs {
        for block in &mut msg.blocks {
            if let MessageBlock::UserQuestion { call_id, answered, answer_summary, .. } = block {
                if let Some((idx, summary)) = questions::step_index(call_id).and_then(|i| results.remove(&i)) {
                    *answered = true;
                    *answer_summary = Some(summary);
                    linked.push((idx, call_id.clone()));
                }
            }
        }
    }
    for (idx, id) in linked {
        if let MessageBlock::ToolResult { call_id, name, .. } = &mut msgs[idx].blocks[0] {
            *call_id = id;
            *name = Some("ask_question".into());
        }
    }
    msgs
}

fn read_transcript_messages(app_data_dir: &Path, session_id: &str, full_detail: bool) -> Vec<BridgeMessage> {
    let logs_dir = app_data_dir
        .join("brain")
        .join(session_id)
        .join(".system_generated")
        .join("logs");
    let path = if full_detail && logs_dir.join("transcript_full.jsonl").exists() {
        logs_dir.join("transcript_full.jsonl")
    } else {
        logs_dir.join("transcript.jsonl")
    };
    let Ok(raw) = std::fs::read_to_string(&path) else {
        return Vec::new();
    };
    parse_transcript_str(&raw, full_detail)
}

fn transcript_alerts(id: &str, lines: &str) -> Vec<Value> {
    let mut events = Vec::new();
    for msg in parse_transcript_str(lines, false) {
        if msg.interrupted == Some(true) {
            events.push(json!({"type":"session.result","agentId":AGENT_ID,
                "sessionId":id,"interrupted":true}));
        }
        for block in msg.blocks {
            if let MessageBlock::UserQuestion { call_id, answered: false, .. } = block {
                events.push(json!({"type":"session.question","agentId":AGENT_ID,
                    "sessionId":id,"callId":call_id}));
            }
        }
    }
    events
}

fn conversation_json_to_summary(conv: &Value) -> Option<BridgeSessionSummary> {
    let id = conv.get("id")?.as_str()?.to_string();
    let meta = conv.get("metadata");
    let ann = conv.get("annotations");
    let st = conv.get("state");

    let archived = ann
        .and_then(|a| a.get("archived"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let pinned = ann
        .and_then(|a| a.get("pinned"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    let title_raw = ann
        .and_then(|a| a.get("title"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let summary_raw = st
        .and_then(|s| s.get("summary"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let chosen = title_raw.or(summary_raw).unwrap_or("新对话");
    let first_line = chosen.lines().next().unwrap_or(chosen).trim();
    let (title, _, _) = truncate_preview(first_line, 64);

    let project_id = meta
        .and_then(|m| m.get("projectId"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "outside-of-project")
        .map(String::from);

    let run_state = st
        .and_then(|s| s.get("runState"))
        .and_then(|v| v.as_str())
        .unwrap_or("RUN_STATE_IDLE");
    let running = run_state == "RUN_STATE_RUNNING";

    let updated_at = st
        .and_then(|s| s.get("updateTime"))
        .and_then(|v| v.as_str())
        .map(parse_iso_to_ms)
        .filter(|&t| t > 0)
        .or_else(|| {
            meta.and_then(|m| m.get("createTime"))
                .and_then(|v| v.as_str())
                .map(parse_iso_to_ms)
        })
        .unwrap_or_else(now_ms);

    Some(BridgeSessionSummary {
        id,
        agent_id: AGENT_ID.to_string(),
        workspace_id: project_id,
        title,
        cwd: None,
        updated_at,
        running,
        blank: title_raw.is_none() && summary_raw.is_none(),
        archived,
        pinned,
        model: None,
    })
}

fn local_endpoint(address: &str) -> Option<std::net::SocketAddr> {
    let addr = if let Some(port) = address.strip_prefix("localhost:") {
        std::net::SocketAddr::from(([127, 0, 0, 1], port.parse().ok()?))
    } else {
        address.parse().ok()?
    };
    (addr.ip().is_loopback() && addr.port() != 0).then_some(addr)
}

fn local_client() -> reqwest::Result<Client> {
    Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .build()
}

impl AntigravityAdapterState {
    async fn require_connection(&self) -> Result<LocalConnection, String> {
        self.cfg.connection().await.ok_or_else(|| {
            "未找到可用的 Antigravity 本机服务，请确认桌面端已启动并完成初始化".into()
        })
    }

    async fn call_connect(
        &self,
        connection: &LocalConnection,
        service: &str,
        method: &str,
        body: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        let res = self
            .http
            .post(format!("http://{}/{service}/{method}", connection.address))
            .header("Connect-Protocol-Version", "1")
            .header("x-antigravity-csrf-token", connection.csrf.clone())
            .json(&body)
            .timeout(timeout)
            .send()
            .await
            .map_err(|_| format!("Antigravity {method} 请求失败，请检查本机服务与端口"))?;

        let status = res.status();
        if status != reqwest::StatusCode::OK {
            return Err(format!("Antigravity {method} HTTP {}", status.as_u16()));
        }
        res.json().await.map_err(|_| format!("Antigravity {method} 响应无效"))
    }

    async fn call_conversation_service(&self, method: &str, body: Value) -> Result<Value, String> {
        let conn = self.require_connection().await?;
        self.call_connect(&conn, "product.v1.ConversationService", method, body, Duration::from_secs(15))
            .await
    }

    async fn send_user_message(&self, sid: &str, text: &str, files: &[Value]) -> Result<(), String> {
        let conn = self.require_connection().await?;
        // Both requests must finish within the Hub's 20-second RPC deadline.
        let models = self
            .call_connect(&conn, LANGUAGE_SERVICE, "GetAvailableModels", json!({}), Duration::from_secs(4))
            .await?;
        let model = self.plan_model(sid, &models).await?;

        if self.require_connection().await? != conn {
            return Err("Antigravity 服务已切换，消息未发送，请重试".into());
        }
        let mut payload = json!({
            "cascadeId": sid,
            "items": [{ "text": text }],
            "cascadeConfig": { "plannerConfig": { "planModel": model } },
        });
        let media: Vec<_> = files.iter().filter(|f| f["mediaType"].is_string()).map(|f| json!({
            "mimeType": f["mediaType"], "inlineData": f["data"], "description": f["name"]
        })).collect();
        if !media.is_empty() {
            payload["media"] = Value::Array(media);
        }
        let receipt = self
            .call_connect(
                &conn,
                LANGUAGE_SERVICE,
                "SendUserCascadeMessage",
                payload,
                Duration::from_secs(12),
            )
            .await
            .map_err(|err| format!("{err}，请先检查原对话，避免重复发送"))?;
        if receipt != json!({}) {
            return Err("Antigravity 发送回执异常，请先检查原对话，避免重复发送".into());
        }
        Ok(())
    }

    async fn list_sessions_internal(&self) -> Result<Vec<BridgeSessionSummary>, String> {
        let mut rows = self.native_sessions().await?;
        let custom = tokio::task::spawn_blocking(load_custom_workspaces).await.unwrap_or_default();
        local_projects::restore_ids(&mut rows, &custom);
        Ok(rows)
    }

    async fn native_sessions(&self) -> Result<Vec<BridgeSessionSummary>, String> {
        if let Some(conn) = self.cfg.connection().await {
            match self
                .call_connect(
                    &conn,
                    "product.v1.ConversationService",
                    "ListConversations",
                    json!({ "pageSize": 100, "includeArchived": false }),
                    Duration::from_secs(15),
                )
                .await
            {
                Ok(val) => {
                    let mut out = Vec::new();
                    if let Some(arr) = val.get("conversations").and_then(|v| v.as_array()) {
                        for c in arr {
                            if let Some(s) = conversation_json_to_summary(c) {
                                if !s.archived {
                                    out.push(s);
                                }
                            }
                        }
                    }
                    out.sort_by(|a, b| {
                        b.pinned
                            .cmp(&a.pinned)
                            .then_with(|| b.updated_at.cmp(&a.updated_at))
                    });
                    return Ok(out);
                }
                Err(err) => {
                    tracing::warn!("Antigravity ListConversations failed, falling back to SQLite: {err}");
                }
            }
        }
        let db_path = self.cfg.app_data_dir.join("conversation_summaries.db");
        Ok(tokio::task::spawn_blocking(move || load_sessions_from_sqlite_fallback(&db_path))
            .await
            .unwrap_or_default())
    }

    async fn list_workspaces_with_sessions(
        &self,
        sessions: &[BridgeSessionSummary],
    ) -> Vec<BridgeWorkspace> {
        let db_path = self.cfg.app_data_dir.join("conversation_summaries.db");
        let mut workspaces =
            tokio::task::spawn_blocking(move || {
                let mut list = load_custom_workspaces();
                let mut existing_ids: HashSet<String> = list.iter().map(|w| w.id.clone()).collect();
                existing_ids.extend(list.iter().filter_map(|w| w.id.strip_prefix("custom-").map(String::from)));
                for ws in load_projects_from_sqlite(&db_path) {
                    if existing_ids.insert(ws.id.clone()) {
                        list.push(ws);
                    }
                }
                list
            })
            .await
            .unwrap_or_default();

        let mut by_ws: HashMap<String, Vec<String>> = HashMap::new();
        for s in sessions {
            if let Some(wid) = &s.workspace_id {
                by_ws.entry(wid.clone()).or_default().push(s.id.clone());
            }
        }
        let mut seen: HashSet<String> = HashSet::new();
        for ws in &mut workspaces {
            seen.insert(ws.id.clone());
            if let Some(sids) = by_ws.remove(&ws.id) {
                ws.session_ids = sids;
            }
        }
        // Include any newly created projectId seen in ListConversations not yet indexed in SQLite
        for (pid, sids) in by_ws {
            if !seen.contains(&pid) {
                let short: String = pid.chars().take(8).collect();
                workspaces.push(BridgeWorkspace {
                    id: pid,
                    agent_id: AGENT_ID.to_string(),
                    title: format!("项目 {short}"),
                    path: String::new(),
                    session_ids: sids,
                    created_at: String::new(),
                    updated_at: String::new(),
                });
            }
        }
        workspaces
    }

    async fn list_workspaces_internal(&self) -> Result<Vec<BridgeWorkspace>, String> {
        let sessions = self.list_sessions_internal().await.unwrap_or_default();
        Ok(self.list_workspaces_with_sessions(&sessions).await)
    }

    async fn handle_rpc(&self, method: &str, params: Value) -> Result<Value, String> {
        match method {
            "listWorkspaces" => {
                let mut cached: Vec<BridgeWorkspace> =
                    self.last_workspaces.read().await.values().cloned().collect();
                let ws = if !cached.is_empty() {
                    cached.sort_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.title.cmp(&b.title)));
                    cached
                } else {
                    self.list_workspaces_internal().await?
                };
                serde_json::to_value(ws).map_err(|e| e.to_string())
            }
            "listSessions" => {
                let mut cached: Vec<BridgeSessionSummary> =
                    self.last_sessions.read().await.values().cloned().collect();
                let ss = if !cached.is_empty() {
                    cached.sort_by(|a, b| b.pinned.cmp(&a.pinned).then_with(|| b.updated_at.cmp(&a.updated_at)));
                    cached
                } else {
                    self.list_sessions_internal().await?
                };
                serde_json::to_value(ss).map_err(|e| e.to_string())
            }
            "listSideChats" | "createSideChat" => self.side_chats(&params, method == "createSideChat").await,
            "listPendingApprovals" => Ok(json!([])),
            "getModelCatalog" | "getSessionOptions" | "selectModel" | "selectPermission" => self.options(method, params).await,
            "createWorkspace" => {
                let path = params
                    .get("path")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing path".to_string())?
                    .to_string();
                let title = params
                    .get("title")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let db_path = self.cfg.app_data_dir.join("conversation_summaries.db");
                let ws = tokio::task::spawn_blocking(move || {
                    save_custom_workspace(&db_path, &path, title.as_deref())
                })
                .await
                .map_err(|e| e.to_string())??;

                self.last_workspaces
                    .write()
                    .await
                    .insert(ws.id.clone(), ws.clone());
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "workspace.upsert",
                                "workspace": ws,
                            }),
                        },
                    )
                    .await;
                serde_json::to_value(ws).map_err(|e| e.to_string())
            }
            "createSession" => {
                let workspace_id = params
                    .get("workspaceId")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
                let title = params
                    .get("title")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
                let initial_prompt = params
                    .get("initialPrompt")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);

                let mut body = serde_json::Map::new();
                let binding = self.local_project_binding(workspace_id.as_deref()).await?;
                let native_id = binding.as_ref().map(|(_, id)| id).or(workspace_id.as_ref());
                if let Some(pid) = native_id {
                    body.insert("projectId".into(), json!(pid));
                }
                if let Some(t) = &title {
                    body.insert("title".into(), json!(t));
                }
                if let Some(prompt) = &initial_prompt {
                    body.insert("prompt".into(), json!([{ "text": prompt }]));
                }

                let res = if let Some((conn, _)) = &binding {
                    if self.require_connection().await? != *conn {
                        return Err("反重力已切换，未发送，请刷新项目".into());
                    }
                    self.call_connect(conn, "product.v1.ConversationService", "CreateConversation",
                        Value::Object(body), Duration::from_secs(10)).await?
                } else {
                    self.call_conversation_service("CreateConversation", Value::Object(body)).await?
                };
                let conv = res
                    .get("conversation")
                    .ok_or_else(|| "CreateConversation returned no conversation".to_string())?;
                let mut summary = conversation_json_to_summary(conv)
                    .ok_or_else(|| "Invalid conversation payload".to_string())?;
                if let Some((_, expected)) = binding {
                    if summary.workspace_id.as_ref() != Some(&expected) {
                        return Err("反重力未确认对话所属项目，请在桌面核对，避免重复发送".into());
                    }
                    summary.workspace_id = workspace_id;
                }

                self.awaiting_listing.write().await.insert(summary.id.clone(), Instant::now());
                self.last_sessions
                    .write()
                    .await
                    .insert(summary.id.clone(), summary.clone());
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "session.upsert",
                                "session": summary,
                            }),
                        },
                    )
                    .await;

                serde_json::to_value(summary).map_err(|e| e.to_string())
            }
            "deleteSession" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let _ = self
                    .call_conversation_service(
                        "UpdateConversation",
                        json!({
                            "conversationId": sid,
                            "annotations": { "archived": true }
                        }),
                    )
                    .await?;
                self.last_sessions.write().await.remove(sid);
                self.side_parents.write().await.retain(|id, parent| id != sid && parent != sid);
                self.awaiting_listing.write().await.remove(sid);
                self.selected_models.write().await.remove(sid);
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "session.remove",
                                "agentId": AGENT_ID,
                                "sessionId": sid,
                            }),
                        },
                    )
                    .await;
                Ok(json!({ "deleted": true }))
            }
            "renameSession" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let title = params
                    .get("title")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing title".to_string())?;
                let conv = self
                    .call_conversation_service(
                        "UpdateConversation",
                        json!({
                            "conversationId": sid,
                            "annotations": { "title": title }
                        }),
                    )
                    .await?;
                if let Some(summary) = conversation_json_to_summary(&conv) {
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "session.upsert",
                                    "session": summary,
                                }),
                            },
                        )
                        .await;
                }
                Ok(json!({ "title": title }))
            }
            "setPinSession" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?;
                let pinned = params
                    .get("pinned")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let conv = self
                    .call_conversation_service(
                        "UpdateConversation",
                        json!({
                            "conversationId": sid,
                            "annotations": { "pinned": pinned }
                        }),
                    )
                    .await?;
                if let Some(summary) = conversation_json_to_summary(&conv) {
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "session.upsert",
                                    "session": summary,
                                }),
                            },
                        )
                        .await;
                }
                Ok(json!({ "pinned": pinned }))
            }
            "getMessagesPage" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?
                    .to_string();
                let before_seq = params.get("beforeSeq").and_then(|v| v.as_i64());
                let limit = params
                    .get("limit")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(25)
                    .clamp(1, 100) as usize;

                let dir = self.cfg.app_data_dir.clone();
                let sid_clone = sid.clone();
                let all = tokio::task::spawn_blocking(move || {
                    read_transcript_messages(&dir, &sid_clone, false)
                })
                .await
                .unwrap_or_default();

                let cursor = all.last().map(|m| m.seq).unwrap_or(0);
                if let Some(entry) = self.followed_sessions.write().await.get_mut(&sid) {
                    if cursor > *entry {
                        *entry = cursor;
                    }
                }
                let filtered: Vec<BridgeMessage> = match before_seq {
                    Some(b) => all.into_iter().filter(|m| m.seq < b).collect(),
                    None => all,
                };
                let total = filtered.len();
                let start = total.saturating_sub(limit);
                let page_msgs = filtered[start..].to_vec();
                let has_more = start > 0;
                let next_before_seq = if has_more {
                    page_msgs.first().map(|m| m.seq)
                } else {
                    None
                };

                let page = MessagesPage {
                    session_id: sid,
                    cursor,
                    messages: page_msgs,
                    has_more,
                    next_before_seq,
                };
                serde_json::to_value(page).map_err(|e| e.to_string())
            }
            "getMessageDetail" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "Missing sessionId".to_string())?
                    .to_string();
                let seq = params
                    .get("seq")
                    .and_then(|v| v.as_i64())
                    .ok_or_else(|| "Missing seq".to_string())?;
                let dir = self.cfg.app_data_dir.clone();
                let all = tokio::task::spawn_blocking(move || {
                    read_transcript_messages(&dir, &sid, true)
                })
                .await
                .unwrap_or_default();
                match all.into_iter().find(|m| m.seq == seq) {
                    Some(msg) => serde_json::to_value(msg).map_err(|e| e.to_string()),
                    None => Ok(Value::Null),
                }
            }
            "sendMessage" | "sendAttachments" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| uuid::Uuid::try_parse(s).is_ok())
                    .ok_or_else(|| "Antigravity 对话 ID 无效".to_string())?;
                if let Some(answer) = params.get("questionAnswer") {
                    if params.get("text").is_some() {
                        return Err("提问答复不能同时发送普通消息".into());
                    }
                    return self.answer_question(sid, answer).await;
                }
                let text = params
                    .get("text")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .ok_or_else(|| "消息内容不能为空".to_string())?;

                let files = if method == "sendAttachments" { params["files"].as_array().map(Vec::as_slice) } else { None };
                self.send_user_message(sid, text, files.unwrap_or_default()).await?;
                // Android switches conversations if the acknowledgement contains a session.
                Ok(json!({ "ok": true }))
            }
            "cancelSession" => Err("Antigravity 本地接口暂不支持远程中断运行中的对话".into()),
            _ => Err(format!("Unsupported Antigravity RPC method: {method}")),
        }
    }

    async fn poll_once(&self, alerts: &mut crate::conversation_alerts::AlertLog) {
        if let Ok(fresh) = self.list_sessions_internal().await {
            let root = self.cfg.app_data_dir.join("brain");
            let paths = fresh.iter().filter(|s| !s.id.is_empty() &&
                s.id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'))
                .map(|s| (s.id.clone(), root.join(&s.id).join(".system_generated/logs/transcript.jsonl")))
                .collect();
            alerts.poll(&self.bus, root, paths, transcript_alerts).await;
            // Sync workspace additions/updates/removals first so sessions land inside their project
            let fresh_ws = self.list_workspaces_with_sessions(&fresh).await;
            {
                let mut prev_ws = self.last_workspaces.write().await;
                let mut seen_ws = HashSet::new();
                for w in fresh_ws {
                    seen_ws.insert(w.id.clone());
                    let changed = prev_ws.get(&w.id).map(|old| old != &w).unwrap_or(true);
                    if changed {
                        prev_ws.insert(w.id.clone(), w.clone());
                        self.bus
                            .handle_adapter_frame(
                                AGENT_ID,
                                AdapterToHubFrame::GlobalEvent {
                                    event: json!({
                                        "type": "workspace.upsert",
                                        "workspace": w,
                                    }),
                                },
                            )
                            .await;
                    }
                }
                let removed_ws: Vec<String> = prev_ws
                    .keys()
                    .filter(|k| !seen_ws.contains(*k))
                    .cloned()
                    .collect();
                for rid in removed_ws {
                    prev_ws.remove(&rid);
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "workspace.remove",
                                    "agentId": AGENT_ID,
                                    "workspaceId": rid,
                                }),
                            },
                        )
                        .await;
                }
            }

            let mut prev = self.last_sessions.write().await;
            let mut seen = HashSet::new();
            for s in fresh {
                seen.insert(s.id.clone());
                let changed = prev.get(&s.id).map(|old| old != &s).unwrap_or(true);
                if changed {
                    prev.insert(s.id.clone(), s.clone());
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "session.upsert",
                                    "session": s,
                                }),
                            },
                        )
                        .await;
                }
            }
            // CreateConversation can return before the first ListConversations snapshot includes it.
            let removed: Vec<String> = {
                let mut pending = self.awaiting_listing.write().await;
                pending.retain(|id, created| !seen.contains(id) && created.elapsed() < Duration::from_secs(60));
                prev.keys()
                    .filter(|k| !seen.contains(*k) && !pending.contains_key(*k))
                    .cloned()
                    .collect()
            };
            for rid in removed {
                prev.remove(&rid);
                self.side_parents.write().await.retain(|_, parent| *parent != rid);
                self.bus
                    .handle_adapter_frame(
                        AGENT_ID,
                        AdapterToHubFrame::GlobalEvent {
                            event: json!({
                                "type": "session.remove",
                                "agentId": AGENT_ID,
                                "sessionId": rid,
                            }),
                        },
                    )
                    .await;
            }
        }

        // Tail transcripts for actively followed Antigravity conversations
        let followed: Vec<(String, i64)> = self
            .followed_sessions
            .read()
            .await
            .iter()
            .map(|(k, v)| (k.clone(), *v))
            .collect();
        for (sid, last_seq) in followed {
            let dir = self.cfg.app_data_dir.clone();
            let sid_clone = sid.clone();
            let msgs = tokio::task::spawn_blocking(move || {
                read_transcript_messages(&dir, &sid_clone, false)
            })
            .await
            .unwrap_or_default();
            let mut max_seq = last_seq;
            for msg in msgs {
                if msg.seq > last_seq {
                    if msg.seq > max_seq {
                        max_seq = msg.seq;
                    }
                    self.bus
                        .handle_adapter_frame(
                            AGENT_ID,
                            AdapterToHubFrame::SessionEvent {
                                session_id: sid.clone(),
                                event: json!({
                                    "type": "message.committed",
                                    "agentId": AGENT_ID,
                                    "sessionId": sid,
                                    "message": msg,
                                }),
                            },
                        )
                        .await;
                }
            }
            if max_seq > last_seq {
                if let Some(entry) = self.followed_sessions.write().await.get_mut(&sid) {
                    *entry = max_seq;
                }
            }
        }
    }
}

/// Spawn the built-in Antigravity (反重力) adapter and register it directly onto `HubBus`.
pub fn spawn_antigravity_adapter(bus: Arc<HubBus>, cfg: AntigravityConfig) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let live = cfg.has_live_api();
        let Ok(http) = local_client() else {
            tracing::error!("Antigravity 本机 HTTP 客户端初始化失败");
            return;
        };
        let state = Arc::new(AntigravityAdapterState {
            bus: Arc::clone(&bus),
            cfg,
            http,
            selected_models: RwLock::default(),
            followed_sessions: RwLock::new(HashMap::new()),
            last_workspaces: RwLock::new(HashMap::new()),
            last_sessions: RwLock::new(HashMap::new()),
            side_parents: RwLock::default(),
            awaiting_listing: RwLock::default(),
        });

        // Pre-populate initial workspace & session maps so poller only broadcasts real diffs
        if let Ok(initial) = state.list_sessions_internal().await {
            let initial_ws = state.list_workspaces_with_sessions(&initial).await;
            {
                let mut ws_map = state.last_workspaces.write().await;
                for w in initial_ws {
                    ws_map.insert(w.id.clone(), w);
                }
            }
            let mut map = state.last_sessions.write().await;
            for s in initial {
                map.insert(s.id.clone(), s);
            }
        }

        let descriptor = AgentDescriptor {
            id: AGENT_ID.to_string(),
            kind: "antigravity".to_string(),
            display_name: "Antigravity (反重力)".to_string(),
            available: true,
            capabilities: AgentCapabilities {
                create_workspace: true,
                delete_workspace: false,
                create_session: live,
                delete_session: live,
                rename_session: live,
                pin_session: live,
                stream_delta: false,
                approvals: false,
                model_selection: live,
            },
        };

        let (hub_tx, mut hub_rx) = mpsc::unbounded_channel::<String>();
        if !bus.register_adapter(descriptor, hub_tx).await { return; }
        let mut workers = tokio::task::JoinSet::new();
        tracing::info!(
            "Built-in Antigravity adapter registered on HubBus (live_api={live})"
        );

        // Background live sync poller
        let poll_state = Arc::clone(&state);
        workers.spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(2));
            let mut alerts = crate::conversation_alerts::AlertLog::default();
            ticker.tick().await;
            loop {
                ticker.tick().await;
                poll_state.poll_once(&mut alerts).await;
            }
        });

        // Hub -> Adapter command loop
        while let Some(raw) = hub_rx.recv().await {
            let Ok(frame) = serde_json::from_str::<HubToAdapterFrame>(&raw) else {
                continue;
            };
            while workers.try_join_next().is_some() {}
            let st = Arc::clone(&state);
            workers.spawn(async move {
                match frame {
                    HubToAdapterFrame::RpcRequest {
                        rpc_id,
                        method,
                        params,
                    } => {
                        let resp = match st.handle_rpc(&method, params).await {
                            Ok(result) => AdapterToHubFrame::RpcResponse {
                                rpc_id,
                                ok: true,
                                result: Some(result),
                                error: None,
                            },
                            Err(err) => AdapterToHubFrame::RpcResponse {
                                rpc_id,
                                ok: false,
                                result: None,
                                error: Some(err),
                            },
                        };
                        st.bus.handle_adapter_frame(AGENT_ID, resp).await;
                    }
                    HubToAdapterFrame::SessionFollow { session_id } => {
                        let dir = st.cfg.app_data_dir.clone();
                        let sid_clone = session_id.clone();
                        let last_seq = tokio::task::spawn_blocking(move || {
                            read_transcript_messages(&dir, &sid_clone, false)
                                .last()
                                .map(|m| m.seq)
                                .unwrap_or(0)
                        })
                        .await
                        .unwrap_or(0);
                        st.followed_sessions
                            .write()
                            .await
                            .insert(session_id, last_seq);
                    }
                    HubToAdapterFrame::SessionUnfollow { session_id } => {
                        st.followed_sessions.write().await.remove(&session_id);
                    }
                }
            });
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::{HeaderMap, StatusCode, Uri};
    use axum::{Json, Router};

    const SID: &str = "10cb11bd-ea66-4ff9-b43b-6d35cfe530f9";
    const MODELS: &str = "/exa.language_server_pb.LanguageServerService/GetAvailableModels";
    const SEND: &str = "/exa.language_server_pb.LanguageServerService/SendUserCascadeMessage";

    #[tokio::test]
    async fn custom_folder_is_registered_and_checked_before_the_first_prompt() {
        let folder = std::env::temp_dir();
        let uri = reqwest::Url::from_file_path(&folder).unwrap().to_string();
        for mismatch in [false, true] {
            let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let expected = uri.clone();
            let (state, mut rx) = mock_service_with_body(move |path, body| {
                let result = if path.ends_with("/ReadProjects") {
                    assert_eq!(body["ids"], json!([SID]));
                    if calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 0 {
                        json!({"notFoundIds":[SID]})
                    } else {
                        let actual = if mismatch { "file:///different" } else { &expected };
                        json!({"projects":[{"id":SID,"projectResources":{"resources":[{"folderUri":actual}]}}]})
                    }
                } else if path.ends_with("/CreateProject") {
                    assert_eq!(body["backend"], "BACKEND_TYPE_LOCAL");
                    assert_eq!(body["project"]["projectResources"]["resources"][0]["folderUri"], expected);
                    assert!(body["project"].get("permissionGrants").is_none());
                    json!({})
                } else {
                    assert!(path.ends_with("/CreateConversation"));
                    assert_eq!(body["projectId"], SID);
                    assert_eq!(body["prompt"][0]["text"], "hello");
                    json!({"conversation":{"id":"new","metadata":{"projectId":SID}}})
                };
                (StatusCode::OK, result)
            }).await;
            let key = format!("custom-{SID}");
            let ws = BridgeWorkspace {
                id: key.clone(), agent_id: AGENT_ID.into(), title: "folder".into(),
                path: folder.to_string_lossy().into_owned(), session_ids: Vec::new(),
                created_at: String::new(), updated_at: String::new(),
            };
            state.last_workspaces.write().await.insert(key.clone(), ws.clone());
            let result = state.handle_rpc("createSession", json!({
                "workspaceId":key, "initialPrompt":"hello"
            })).await;
            let mut methods = Vec::new();
            while let Ok((path, _, _)) = rx.try_recv() {
                methods.push(path.rsplit('/').next().unwrap().to_owned());
            }
            if mismatch {
                assert!(result.is_err());
                assert_eq!(methods, ["ReadProjects", "CreateProject", "ReadProjects"]);
            } else {
                assert_eq!(result.unwrap()["workspaceId"], key);
                assert_eq!(methods, ["ReadProjects", "CreateProject", "ReadProjects", "CreateConversation"]);
                let mut rows = [conversation_json_to_summary(&json!({"id":"new","metadata":{"projectId":SID}})).unwrap()];
                local_projects::restore_ids(&mut rows, &[ws]);
                assert_eq!(rows[0].workspace_id.as_deref(), Some(key.as_str()));
            }
        }
    }

    #[tokio::test]
    async fn missing_custom_workspace_never_silently_starts_an_unscoped_conversation() {
        let (state, mut rx) = mock_service(|_| (StatusCode::OK, json!({}))).await;
        let params = json!({"workspaceId":format!("custom-{SID}"),"initialPrompt":"hello"});
        assert!(state.handle_rpc("createSession", params).await.is_err());
        assert!(rx.try_recv().is_err());
    }

    #[tokio::test]
    async fn native_side_questions_are_scoped_and_resume_on_the_child() {
        let child = "7f282458-79c0-4e1f-aa53-bef613861675";
        let branch = "d7114546-bbb2-49c5-901c-601a4013404c";
        let archived = "39ddbd79-9a40-4d06-9c6c-889a550c5108";
        let stale = "45029e8e-2166-49bd-9ed6-e4f80109c9b9";
        let (state, mut calls) = mock_service(move |path| {
            let result = match path {
                MODELS => json!({"response":{"defaultAgentModelId":"a"}}),
                SEND => json!({}),
                _ => json!({"trajectorySummaries":{
                    (SID):{"annotations":{
                        "sideQuestionCascadeIds":[SID,child,branch,archived,stale,child],
                        "sideQuestionTitles":{(child):"only this side"}
                    }},
                    (branch):{"trajectoryType":"CORTEX_TRAJECTORY_TYPE_CASCADE"},
                    (archived):{"trajectoryType":"CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION","annotations":{"archived":true}},
                    (child):{"trajectoryType":"CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION","status":"CASCADE_RUN_STATUS_IDLE"}
                }}),
            };
            (StatusCode::OK, result)
        }).await;
        let root = conversation_json_to_summary(&json!({"id":SID,"metadata":{"projectId":"project"}})).unwrap();
        state.last_sessions.write().await.insert(SID.into(), root);
        let reply = state.handle_rpc("listSideChats", json!({"sessionId":SID})).await.unwrap();
        assert_eq!(reply["attachedToThreadId"], SID);
        assert_eq!(reply["sessions"].as_array().unwrap().len(), 1);
        let row = &reply["sessions"][0];
        assert_eq!(row["id"], child);
        assert_eq!(row["title"], "only this side");
        assert_eq!(row["agentId"], AGENT_ID);
        assert_eq!(row["workspaceId"], "project");
        assert!(state.handle_rpc("createSideChat", json!({"sessionId":child})).await.is_err());
        state.handle_rpc("selectModel", json!({"sessionId":child,"provider":AGENT_ID,"model":"a"})).await.unwrap();
        state.handle_rpc("sendMessage", json!({"sessionId":child,"text":"continue"})).await.unwrap();
        let mut sent = 0;
        while let Ok((path, _, body)) = calls.try_recv() {
            assert!(!path.ends_with("/StartCascade"));
            if path == SEND {
                assert_eq!(body["cascadeId"], child);
                sent += 1;
            }
        }
        assert_eq!(sent, 1);
        assert_eq!(state.last_sessions.read().await.len(), 1);
    }

    #[tokio::test]
    async fn creating_a_side_question_requires_native_link_and_never_replays_a_write() {
        for linked in [true, false] {
            let child = Arc::new(std::sync::Mutex::new(String::new()));
            let (state, mut calls) = mock_service_with_body(move |path, body| {
                let mut id = child.lock().unwrap();
                if path.ends_with("/StartCascade") {
                    *id = body["cascadeId"].as_str().unwrap().to_string();
                    return (StatusCode::OK, json!({"cascadeId":*id}));
                }
                let ids = if linked && !id.is_empty() { vec![id.clone()] } else { vec![] };
                (StatusCode::OK, json!({"trajectorySummaries":{
                    (SID):{"annotations":{"sideQuestionCascadeIds":ids}},
                    (id.clone()):{"trajectoryType":"CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION"}
                }}))
            }).await;
            let root = conversation_json_to_summary(&json!({"id":SID})).unwrap();
            state.last_sessions.write().await.insert(SID.into(), root);
            let result = state.handle_rpc("createSideChat", json!({"sessionId":SID})).await;
            assert_eq!(result.is_ok(), linked);
            let mut starts = 0;
            while let Ok((path, _, body)) = calls.try_recv() {
                if path.ends_with("/StartCascade") {
                    starts += 1;
                    assert_eq!(body["baseTrajectoryIdentifier"]["cascadeId"], SID);
                    assert_eq!(body["trajectoryType"], "CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION");
                    if let Ok(reply) = &result {
                        assert_eq!(reply["sessions"][0]["id"], body["cascadeId"]);
                    }
                } else {
                    assert!(path.ends_with("/GetAllCascadeTrajectories"));
                }
            }
            assert_eq!(starts, 1);
            assert_eq!(state.side_parents.read().await.len(), usize::from(linked));
        }
    }

    #[tokio::test]
    async fn unloaded_side_history_reads_only_the_linked_metadata() {
        let child = "071761dc-434f-481f-92e0-1bd76e8b4d45";
        let loaded = Arc::new(std::sync::Mutex::new(HashSet::<String>::new()));
        let (state, mut calls) = mock_service_with_body(move |path, body| {
            let mut ids = loaded.lock().unwrap();
            if path.ends_with("/GetConversationMetadata") {
                ids.insert(body["conversationId"].as_str().unwrap().into());
                return (StatusCode::OK, json!({}));
            }
            let mut rows = json!({});
            if ids.contains(SID) {
                rows[SID] = json!({"annotations":{"sideQuestionCascadeIds":[child, child, "invalid"]}});
            }
            if ids.contains(child) {
                rows[child] = json!({"trajectoryType":"CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION"});
            }
            (StatusCode::OK, json!({"trajectorySummaries":rows}))
        }).await;
        let root = conversation_json_to_summary(&json!({"id":SID})).unwrap();
        state.last_sessions.write().await.insert(SID.into(), root);
        for _ in 0..2 {
            let reply = state.handle_rpc("listSideChats", json!({"sessionId":SID})).await.unwrap();
            assert_eq!(reply["sessions"].as_array().unwrap().len(), 1);
            assert_eq!(reply["sessions"][0]["id"], child);
        }
        let mut requested = Vec::new();
        while let Ok((path, _, body)) = calls.try_recv() {
            if path.ends_with("/GetConversationMetadata") {
                requested.push(body["conversationId"].clone());
            } else {
                assert!(path.ends_with("/GetAllCascadeTrajectories"));
            }
        }
        assert_eq!(requested, vec![json!(SID), json!(child)]);
    }

    #[test]
    fn only_loopback_endpoints_accept_credentials() {
        assert_eq!(local_endpoint("localhost:1234"), local_endpoint("127.0.0.1:1234"));
        assert!(local_endpoint("127.0.0.1:1234").is_some());
        for host in ["host:80", "127.0.0.1:0", "localhost:80@host", "192.0.2.1:1234"] {
            assert!(local_endpoint(host).is_none());
        }
    }

    async fn mock_adapter(
        model: &str,
        send_status: StatusCode,
        receipt: Value,
    ) -> (AntigravityAdapterState, mpsc::UnboundedReceiver<(String, HeaderMap, Value)>) {
        let models = json!({"response": {"defaultAgentModelId": model}});
        mock_service(move |path| match path {
            MODELS => (StatusCode::OK, models.clone()),
            SEND => (send_status, receipt.clone()),
            _ => (StatusCode::NOT_FOUND, json!({})),
        }).await
    }

    async fn mock_service(
        respond: impl Fn(&str) -> (StatusCode, Value) + Clone + Send + Sync + 'static,
    ) -> (AntigravityAdapterState, mpsc::UnboundedReceiver<(String, HeaderMap, Value)>) {
        mock_service_with_body(move |path, _| respond(path)).await
    }

    async fn mock_service_with_body(
        respond: impl Fn(&str, &Value) -> (StatusCode, Value) + Clone + Send + Sync + 'static,
    ) -> (AntigravityAdapterState, mpsc::UnboundedReceiver<(String, HeaderMap, Value)>) {
        let (tx, rx) = mpsc::unbounded_channel();
        let app = Router::new().fallback(move |uri: Uri, headers: HeaderMap, Json(body): Json<Value>| {
            let (status, result) = respond(uri.path(), &body);
            let _ = tx.send((uri.path().to_string(), headers, body));
            async move { (status, Json(result)) }
        });
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let state = AntigravityAdapterState {
            bus: HubBus::new("test".into()),
            cfg: AntigravityConfig {
                ls_address: Some(address.to_string()),
                csrf_token: Some("test-only".into()),
                app_data_dir: PathBuf::new(),
            },
            http: local_client().unwrap(),
            selected_models: RwLock::default(),
            followed_sessions: RwLock::default(),
            last_workspaces: RwLock::default(),
            last_sessions: RwLock::default(),
            side_parents: RwLock::default(),
            awaiting_listing: RwLock::default(),
        };
        (state, rx)
    }

    #[tokio::test]
    async fn new_session_survives_a_stale_list_until_first_seen_or_expired() {
        let (state, _) = mock_service(|path| {
            let value = if path.ends_with("/CreateConversation") {
                json!({"conversation":{"id":SID}})
            } else {
                json!({"conversations":[]})
            };
            (StatusCode::OK, value)
        }).await;
        state.handle_rpc("createSession",json!({})).await.unwrap();
        let mut alerts = crate::conversation_alerts::AlertLog::default();
        state.poll_once(&mut alerts).await;
        assert!(state.last_sessions.read().await.contains_key(SID));
        state.awaiting_listing.write().await.insert(SID.into(), Instant::now() - Duration::from_secs(61));
        state.poll_once(&mut alerts).await;
        assert!(!state.last_sessions.read().await.contains_key(SID));
    }

    #[tokio::test]
    async fn selected_model_is_session_local_and_never_falls_back_if_unavailable() {
        let models = json!({"response":{
            "agentModelSorts":[{"groups":[{"modelIds":["a","b","b"]}]}],
            "models":{"a":{},"b":{"displayName":"B"},"unrelated":{}},
            "defaultAgentModelId":"a"
        }});
        let (state, mut calls) = mock_service(move |path| {
            (StatusCode::OK, if path == MODELS { models.clone() } else { json!({}) })
        }).await;
        let summary = conversation_json_to_summary(&json!({"id":SID})).unwrap();
        state.last_sessions.write().await.insert(SID.into(), summary);
        let select = |model: &str| json!({"sessionId":SID,"provider":"antigravity","model":model});
        assert!(state.handle_rpc("selectModel",select("unrelated")).await.is_err());
        state.handle_rpc("selectModel",select("b")).await.unwrap();
        let options = state.handle_rpc("getSessionOptions",json!({"sessionId":SID})).await.unwrap();
        assert_eq!(options["models"].as_array().unwrap().len(),2);
        assert_eq!(options["current"]["model"],"b");
        let changed = json!({"response":{"defaultAgentModelId":"a"}});
        assert!(state.plan_model(SID,&changed).await.is_err());
        assert_eq!(state.plan_model("other",&changed).await.unwrap(),"a");
        state.send_user_message(SID, "hi", &[
            json!({"mediaType":"image/png","name":"pic.png","data":"AQI="}),
            json!({"name":"notes.txt","data":"AwQ="}),
        ]).await.unwrap();
        for _ in 0..3 { assert_eq!(calls.try_recv().unwrap().0, MODELS); }
        assert!(calls.try_recv().unwrap().0.ends_with("/GetAllCascadeTrajectories"));
        assert_eq!(calls.try_recv().unwrap().0, MODELS);
        let (path,_,body) = calls.try_recv().unwrap();
        assert_eq!(path, SEND);
        assert_eq!(body["cascadeConfig"]["plannerConfig"]["planModel"],"b");
        assert_eq!(body["media"], json!([{
            "mimeType":"image/png","inlineData":"AQI=","description":"pic.png"
        }]));
    }

    #[tokio::test]
    async fn permission_changes_merge_one_annotation_and_require_native_readback() {
        use std::sync::atomic::{AtomicBool, Ordering};
        for persisted in [false, true] {
            let updated = Arc::new(AtomicBool::new(false));
            let (state, mut calls) = mock_service(move |path| {
                if path.ends_with("/GetAllCascadeTrajectories") {
                    let preset = if persisted && updated.load(Ordering::SeqCst) {
                        json!("AGENT_PERMISSION_PRESET_REQUEST_REVIEW")
                    } else {
                        Value::Null
                    };
                    return (StatusCode::OK, json!({"trajectorySummaries":{(SID):{
                        "status":"CASCADE_RUN_STATUS_IDLE",
                        "annotations":{"title":"keep","permissionPreset":preset}
                    }}}));
                }
                if path.ends_with("/UpdateConversationAnnotations") {
                    updated.store(true, Ordering::SeqCst);
                    return (StatusCode::OK, json!({}));
                }
                (StatusCode::NOT_FOUND, json!({}))
            }).await;
            let summary = conversation_json_to_summary(&json!({"id":SID})).unwrap();
            state.last_sessions.write().await.insert(SID.into(), summary);
            let before = state.handle_rpc("getSessionOptions", json!({"sessionId":SID})).await.unwrap();
            assert_eq!(before["permission"], "inherit");
            assert!(before["modelError"].is_string());
            assert_eq!(before["permissions"].as_array().unwrap().len(), 4);
            let change = json!({"sessionId":SID,"preset":"request-review"});
            let result = state.handle_rpc("selectPermission",change).await;
            assert_eq!(result.is_ok(),persisted);
            let mut writes = 0;
            while let Ok((path, _, body)) = calls.try_recv() {
                if path.ends_with("/UpdateConversationAnnotations") {
                    writes += 1;
                    assert_eq!(body,json!({"cascadeIds":[SID],"mergeAnnotations":true,
                        "annotations":{"permissionPreset":"AGENT_PERMISSION_PRESET_REQUEST_REVIEW"}}));
                }
            }
            assert_eq!(writes,1);
        }
    }

    #[tokio::test]
    async fn permission_changes_reject_unknown_or_running_targets_before_writing() {
        let (state, mut calls) = mock_service(|_| {
            (StatusCode::OK, json!({"trajectorySummaries":{(SID):{"status":"CASCADE_RUN_STATUS_RUNNING"}}}))
        }).await;
        let request = |preset: &str| json!({"sessionId":SID,"preset":preset});
        assert!(state.handle_rpc("selectPermission",request("auto")).await.is_err());
        let summary = conversation_json_to_summary(&json!({"id":SID})).unwrap();
        state.last_sessions.write().await.insert(SID.into(), summary);
        assert!(state.handle_rpc("selectPermission",request("other")).await.is_err());
        assert!(calls.try_recv().is_err());
        assert!(state.handle_rpc("selectPermission",request("turbo")).await.is_err());
        assert!(calls.try_recv().unwrap().0.ends_with("/GetAllCascadeTrajectories"));
        assert!(calls.try_recv().is_err());
    }

    #[tokio::test]
    async fn sends_literal_text_once_to_original_conversation() {
        let (state, mut calls) = mock_adapter("dynamic-model", StatusCode::OK, json!({})).await;
        let text = "继续\n\"原文\" & %USERPROFILE% 🚀";
        let params = json!({"sessionId": SID, "text": text, "mode": "queue"});
        assert_eq!(state.handle_rpc("sendMessage", params).await.unwrap(), json!({"ok": true}));
        let (path, _, body) = calls.try_recv().unwrap();
        assert_eq!(path, MODELS);
        assert_eq!(body, json!({}));
        let (path, headers, body) = calls.try_recv().unwrap();
        assert_eq!(path, SEND);
        assert_eq!(headers["content-type"], "application/json");
        assert_eq!(headers["connect-protocol-version"], "1");
        assert_eq!(headers["x-antigravity-csrf-token"], "test-only");
        assert_eq!(body, json!({
            "cascadeId": SID,
            "items": [{"text": text}],
            "cascadeConfig": {"plannerConfig": {"planModel": "dynamic-model"}},
        }));
        assert!(calls.try_recv().is_err());
    }

    #[tokio::test]
    async fn missing_model_or_blank_text_never_sends() {
        let (state, mut calls) = mock_adapter(" ", StatusCode::OK, json!({})).await;
        for text in [" ", "继续"] {
            let params = json!({"sessionId": SID, "text": text});
            assert!(state.handle_rpc("sendMessage", params).await.is_err());
        }
        assert_eq!(calls.try_recv().unwrap().0, MODELS);
        assert!(calls.try_recv().is_err());
    }

    #[tokio::test]
    async fn failed_send_never_retries_or_creates_another_conversation() {
        for status in [StatusCode::BAD_REQUEST, StatusCode::NOT_FOUND, StatusCode::OK] {
            let (state, mut calls) = mock_adapter("model", status, json!({"error": "private"})).await;
            let params = json!({"sessionId": SID, "text": "继续"});
            let err = state.handle_rpc("sendMessage", params).await.unwrap_err();
            assert!(!err.contains("private"));
            assert_eq!(calls.try_recv().unwrap().0, MODELS);
            assert_eq!(calls.try_recv().unwrap().0, SEND);
            assert!(calls.try_recv().is_err());
        }
    }

    const STEPS: &str = "/exa.language_server_pb.LanguageServerService/GetCascadeTrajectorySteps";
    const ANSWER: &str = "/exa.language_server_pb.LanguageServerService/HandleCascadeUserInteraction";

    fn question_fixture() -> (Value, Value, Value) {
        let spec = json!({"questions": [
            {"question":"颜色", "options":[{"id":"r","text":"红"},{"id":"b","text":"蓝"}]},
            {"question":"水果", "isMultiSelect":true,
             "options":[{"id":"42","text":"苹果"},{"id":"x","text":"梨"}]}
        ]});
        let params = json!({"sessionId":SID,"questionAnswer":{
            "callId": questions::call_id(12, &parse_user_question_args(&spec).unwrap()),
            "answers":[{"selectedIndices":[1]},{"selectedIndices":[0,1],"writeInResponse":"香蕉"}]
        }});
        let step = json!({
            "type":"CORTEX_STEP_TYPE_ASK_QUESTION","status":"CORTEX_STEP_STATUS_WAITING",
            "metadata":{"sourceTrajectoryStepInfo":{"cascadeId":SID,"trajectoryId":"traj","stepIndex":12}},
            "requestedInteraction":{"askQuestion":spec}
        });
        let expected = json!({"stepIndex":12,"trajectoryId":"traj","askQuestion":{"responses":[
            {"question":"颜色","selectedOptionIds":["b"]},
            {"question":"水果","selectedOptionIds":["42","x"],"writeInResponse":"香蕉"}
        ]}});
        (params, step, expected)
    }

    #[tokio::test]
    async fn submits_option_ids_once_and_checks_the_completed_interaction() {
        use std::sync::atomic::{AtomicBool, Ordering};
        for confirmed in [true, false] {
            let (params, waiting, expected) = question_fixture();
            let posted = Arc::new(AtomicBool::new(false));
            let mut done = waiting.clone();
            done["status"] = json!("CORTEX_STEP_STATUS_DONE");
            done["completedInteractions"] = json!([{"response": expected}]);
            if !confirmed {
                done["completedInteractions"][0]["response"]["askQuestion"]["responses"][0]["selectedOptionIds"] = json!(["r"]);
            }
            let (state, mut calls) = mock_service(move |path| match path {
                STEPS => {
                    let current = if posted.load(Ordering::SeqCst) { &done } else { &waiting };
                    (StatusCode::OK, json!({"steps":[current]}))
                }
                ANSWER => {
                    posted.store(true, Ordering::SeqCst);
                    (StatusCode::OK, json!({}))
                }
                _ => (StatusCode::BAD_REQUEST, json!({})),
            }).await;
            let result = state.handle_rpc("sendMessage", params.clone()).await;
            if confirmed {
                assert_eq!(result.unwrap(), json!({"answered":true,"callId":params["questionAnswer"]["callId"]}));
            } else {
                assert!(result.is_err());
            }
            for (endpoint, body) in [
                (STEPS, json!({"cascadeId":SID,"stepOffset":12})),
                (ANSWER, json!({"cascadeId":SID,"interaction":expected})),
                (STEPS, json!({"cascadeId":SID,"stepOffset":12})),
            ] {
                let (path, _, actual) = calls.try_recv().unwrap();
                assert_eq!(path, endpoint);
                assert_eq!(actual, body);
            }
            assert!(calls.try_recv().is_err());
        }
    }

    #[tokio::test]
    async fn stale_invalid_and_permission_requests_never_send() {
        for cause in ["done", "permission", "changed", "wrong_step", "empty", "multiple", "out_of_range"] {
            let (mut params, mut step, _) = question_fixture();
            let selection = &mut params["questionAnswer"]["answers"][0]["selectedIndices"];
            match cause {
                "done" => step["status"] = json!("CORTEX_STEP_STATUS_DONE"),
                "permission" => step["requestedInteraction"] = json!({"permission":{}}),
                "changed" => step["requestedInteraction"]["askQuestion"]["questions"][0]["options"][1]["text"] = json!("绿"),
                "wrong_step" => step["metadata"]["sourceTrajectoryStepInfo"]["stepIndex"] = json!(13),
                "empty" => *selection = json!([]),
                "multiple" => *selection = json!([0,1]),
                _ => *selection = json!([2]),
            }
            let (state, mut calls) = mock_service(move |_| (StatusCode::OK, json!({"steps":[step]}))).await;
            assert!(state.handle_rpc("sendMessage", params).await.is_err(), "{cause}");
            assert_eq!(calls.try_recv().unwrap().0, STEPS);
            assert!(calls.try_recv().is_err());
        }
    }

    #[tokio::test]
    async fn ambiguous_answer_never_retries_or_falls_back_to_chat() {
        let (params, step, _) = question_fixture();
        let (state, mut calls) = mock_service(move |path| match path {
            STEPS => (StatusCode::OK, json!({"steps":[step]})),
            _ => (StatusCode::INTERNAL_SERVER_ERROR, json!({})),
        }).await;
        assert!(state.handle_rpc("sendMessage", params).await.is_err());
        assert_eq!(calls.try_recv().unwrap().0, STEPS);
        assert_eq!(calls.try_recv().unwrap().0, ANSWER);
        assert!(calls.try_recv().is_err());
    }

    #[test]
    fn only_a_matching_completed_tool_result_resolves_a_question() {
        let planner = json!({"step_index":10,"type":"PLANNER_RESPONSE","tool_calls":[
            {"name":"update_steps"},
            {"name":"ask_question","args":{"questions":[{"question":"选哪个？","options":["一","二"]}]}}
        ]});
        let other = json!({"step_index":11,"source":"MODEL","type":"GENERIC","status":"DONE","content":"A1: 其他输出"});
        let text = json!({"step_index":13,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"B. 二"});
        let prefix = format!("{planner}\n{other}\n{text}");
        let msgs = parse_transcript_str(&prefix, false);
        assert!(matches!(msgs[0].blocks[1], MessageBlock::UserQuestion { answered:false, .. }));
        let result = json!({"step_index":12,"source":"MODEL","type":"GENERIC","status":"DONE","content":"A1: 二"});
        let msgs = parse_transcript_str(&format!("{prefix}\n{result}"), false);
        let MessageBlock::UserQuestion { call_id, answered:true, .. } = &msgs[0].blocks[1] else { panic!() };
        assert_eq!(questions::step_index(call_id), Some(12));
        assert!(matches!(&msgs[3].blocks[0], MessageBlock::ToolResult {call_id:id, ..} if id==call_id));
    }

    #[test]
    fn alert_for_pending_question_and_error_only() {
        let question = json!({"step_index":10,"type":"PLANNER_RESPONSE","tool_calls":[
            {"name":"ask_question","args":{"questions":[{"question":"private","options":["a","b"]}]}}
        ]});
        let error = json!({"step_index":12,"type":"ERROR_MESSAGE","error":"private"});
        let alerts = transcript_alerts("test", &format!("{question}\n{error}"));
        assert_eq!(alerts[0]["type"], "session.question");
        assert_eq!(alerts[1]["interrupted"], true);
        assert!(!json!(alerts).to_string().contains("private"));
        let answer = json!({"step_index":11,"type":"GENERIC","source":"MODEL","status":"DONE","content":"A1: a"});
        assert!(transcript_alerts("test", &format!("{question}\n{answer}")).is_empty());
    }

    #[test]
    fn parses_antigravity_ask_question_and_marks_answered() {
        let q_json = serde_json::to_string(&json!([
            {
                "question": "请选择一个方案",
                "options": ["选项一", "选项二", "选项三", "选项四"],
                "is_multi_select": false
            }
        ]))
        .unwrap();
        let line1 = json!({
            "step_index": 10,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-26T14:00:00Z",
            "tool_calls": [{
                "name": "ask_question",
                "args": { "questions": q_json }
            }]
        })
        .to_string();
        let unanswered = parse_transcript_str(&line1, false);
        assert_eq!(unanswered.len(), 1);
        match &unanswered[0].blocks[0] {
            MessageBlock::UserQuestion { questions, answered, .. } => {
                assert!(!answered);
                assert_eq!(questions.as_array().unwrap().len(), 1);
                assert_eq!(questions[0]["options"].as_array().unwrap().len(), 4);
            }
            other => panic!("expected UserQuestion, got {other:?}"),
        }

        let line2 = json!({
            "step_index": 11,
            "source": "MODEL",
            "type": "GENERIC",
            "status": "DONE",
            "created_at": "2026-12-26T14:01:00Z",
            "content": "Duration: 5s\nA1: 选项二"
        })
        .to_string();
        let combined = format!("{line1}\n{line2}");
        let resolved = parse_transcript_str(&combined, false);
        match &resolved[0].blocks[0] {
            MessageBlock::UserQuestion { answered, answer_summary, .. } => {
                assert!(*answered);
                assert_eq!(answer_summary.as_deref(), Some("A1: 选项二"));
            }
            other => panic!("expected answered UserQuestion, got {other:?}"),
        }
    }
}
