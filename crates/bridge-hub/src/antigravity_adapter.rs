use std::collections::{HashMap, HashSet};
use std::env;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use bridge_protocol::{
    AdapterToHubFrame, AgentCapabilities, AgentDescriptor, BridgeMessage, BridgeSessionSummary,
    BridgeWorkspace, HubToAdapterFrame, MessageBlock, MessagesPage,
};
use reqwest::Client;
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use tokio::sync::{mpsc, RwLock};

use crate::adapter_bus::HubBus;

const AGENT_ID: &str = "antigravity";
const PREVIEW_MAX_CHARS: usize = 600;

#[derive(Debug, Clone)]
pub struct AntigravityConfig {
    pub ls_address: Option<String>,
    pub csrf_token: Option<String>,
    pub app_data_dir: PathBuf,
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
        self.ls_address.is_some() && self.csrf_token.is_some()
    }
}

struct AntigravityAdapterState {
    bus: Arc<HubBus>,
    cfg: AntigravityConfig,
    http: Client,
    followed_sessions: RwLock<HashMap<String, i64>>,
    last_workspaces: RwLock<HashMap<String, BridgeWorkspace>>,
    last_sessions: RwLock<HashMap<String, BridgeSessionSummary>>,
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
fn parse_iso_to_ms(s: &str) -> i64 {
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

    let mut list = load_custom_workspaces();
    if let Some(existing) = list.iter().find(|w| {
        w.path
            .replace('/', "\\")
            .trim_end_matches('\\')
            .to_lowercase()
            == norm
    }) {
        return Ok(existing.clone());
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

fn parse_transcript_line(line: &str, full_detail: bool) -> Option<BridgeMessage> {
    let val = serde_json::from_str::<Value>(line).ok()?;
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
                    let args_str = tc
                        .get("args")
                        .or_else(|| tc.get("arguments"))
                        .map(|v| v.to_string())
                        .unwrap_or_default();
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
    raw.lines()
        .filter(|l| !l.trim().is_empty())
        .filter_map(|l| parse_transcript_line(l, full_detail))
        .collect()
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

impl AntigravityAdapterState {
    async fn call_conversation_service(&self, method: &str, body: Value) -> Result<Value, String> {
        let ls = self
            .cfg
            .ls_address
            .as_deref()
            .ok_or_else(|| "Antigravity 本地服务地址未配置 (ANTIGRAVITY_LS_ADDRESS)".to_string())?;
        let csrf = self
            .cfg
            .csrf_token
            .as_deref()
            .ok_or_else(|| "Antigravity CSRF Token 未配置 (ANTIGRAVITY_CSRF_TOKEN)".to_string())?;

        let url = format!("http://{ls}/product.v1.ConversationService/{method}");
        let res = self
            .http
            .post(&url)
            .header("Content-Type", "application/json")
            .header("Connect-Protocol-Version", "1")
            .header("x-antigravity-csrf-token", csrf)
            .json(&body)
            .timeout(Duration::from_secs(15))
            .send()
            .await
            .map_err(|e| format!("Antigravity API 请求失败: {e}"))?;

        let status = res.status();
        let text = res.text().await.unwrap_or_default();
        if !status.is_success() {
            return Err(format!("Antigravity API HTTP {}: {}", status.as_u16(), text));
        }
        serde_json::from_str(&text).map_err(|e| format!("Antigravity JSON 解析失败: {e}"))
    }

    async fn list_sessions_internal(&self) -> Result<Vec<BridgeSessionSummary>, String> {
        if self.cfg.has_live_api() {
            match self
                .call_conversation_service(
                    "ListConversations",
                    json!({ "pageSize": 100, "includeArchived": false }),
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
            "listPendingApprovals" => Ok(json!([])),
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
                if let Some(pid) = &workspace_id {
                    if !pid.starts_with("custom-") {
                        body.insert("projectId".into(), json!(pid));
                    }
                }
                if let Some(t) = &title {
                    body.insert("title".into(), json!(t));
                }
                if let Some(prompt) = &initial_prompt {
                    body.insert("prompt".into(), json!([{ "text": prompt }]));
                }

                let res = self
                    .call_conversation_service("CreateConversation", Value::Object(body))
                    .await?;
                let conv = res
                    .get("conversation")
                    .ok_or_else(|| "CreateConversation returned no conversation".to_string())?;
                let summary = conversation_json_to_summary(conv)
                    .ok_or_else(|| "Invalid conversation payload".to_string())?;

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
            "sendMessage" => {
                let sid = params
                    .get("sessionId")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| "Missing sessionId".to_string())?
                    .to_string();
                let text = params
                    .get("text")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| "消息内容不能为空".to_string())?
                    .to_string();

                let mut project_id = self
                    .last_sessions
                    .read()
                    .await
                    .get(&sid)
                    .and_then(|s| s.workspace_id.clone());
                let mut orig_title = self
                    .last_sessions
                    .read()
                    .await
                    .get(&sid)
                    .map(|s| s.title.clone())
                    .unwrap_or_else(|| "对话".into());
                let mut environment_id: Option<String> = None;

                if let Ok(conv) = self
                    .call_conversation_service("GetConversation", json!({ "conversationId": sid }))
                    .await
                {
                    if let Some(pid) = conv
                        .get("metadata")
                        .and_then(|m| m.get("projectId"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty() && *s != "outside-of-project")
                    {
                        project_id = Some(pid.to_string());
                    }
                    if let Some(eid) = conv
                        .get("metadata")
                        .and_then(|m| m.get("environmentId"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        environment_id = Some(eid.to_string());
                    }
                    if let Some(s) = conversation_json_to_summary(&conv) {
                        if !s.title.trim().is_empty() {
                            orig_title = s.title;
                        }
                    }
                }

                let dir = self.cfg.app_data_dir.clone();
                let sid_clone = sid.clone();
                let (transcript_path_str, recent_excerpt) = tokio::task::spawn_blocking(move || {
                    let transcript_path = dir
                        .join("brain")
                        .join(&sid_clone)
                        .join(".system_generated")
                        .join("logs")
                        .join("transcript.jsonl");
                    let msgs = read_transcript_messages(&dir, &sid_clone, false);
                    let mut lines = Vec::new();
                    for m in msgs.iter().rev().take(10).collect::<Vec<_>>().into_iter().rev() {
                        let text_only: Vec<&str> = m
                            .blocks
                            .iter()
                            .filter_map(|b| match b {
                                MessageBlock::Text { text } if !text.trim().is_empty() => {
                                    Some(text.trim())
                                }
                                _ => None,
                            })
                            .collect();
                        if !text_only.is_empty() {
                            let role_label = if m.role == "user" { "用户" } else { "助手" };
                            let joined = text_only.join("\n");
                            let (snippet, _, _) = truncate_preview(&joined, 320);
                            lines.push(format!("[{role_label}] {snippet}"));
                        }
                    }
                    (
                        transcript_path.to_string_lossy().to_string(),
                        lines.join("\n"),
                    )
                })
                .await
                .unwrap_or_default();

                let base_title = orig_title
                    .trim_start_matches("续: ")
                    .trim_start_matches("续:")
                    .trim();
                let (clean_base, _, _) = truncate_preview(base_title, 48);
                let next_title = format!("续: {clean_base}");

                let full_prompt = if recent_excerpt.is_empty() {
                    format!(
                        "（续接原对话 {sid}，完整记录见 {transcript_path_str}）\n\n{text}"
                    )
                } else {
                    format!(
                        "请续接之前的对话（原对话 ID: {sid}，完整记录见 {transcript_path_str}）。\n最近对话摘录：\n{recent_excerpt}\n\n用户的新追问：\n{text}"
                    )
                };

                let mut body = serde_json::Map::new();
                if let Some(pid) = &project_id {
                    if !pid.starts_with("custom-") {
                        body.insert("projectId".into(), json!(pid));
                        if let Some(eid) = &environment_id {
                            body.insert("environmentId".into(), json!(eid));
                        }
                    }
                }
                body.insert("title".into(), json!(next_title));
                body.insert("prompt".into(), json!([{ "text": full_prompt }]));

                let res = self
                    .call_conversation_service("CreateConversation", Value::Object(body))
                    .await?;
                let conv = res
                    .get("conversation")
                    .ok_or_else(|| "CreateConversation returned no conversation".to_string())?;
                let summary = conversation_json_to_summary(conv)
                    .ok_or_else(|| "Invalid conversation payload".to_string())?;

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

                Ok(json!({
                    "ok": true,
                    "continued": true,
                    "session": summary,
                }))
            }
            "cancelSession" => Err("Antigravity 本地接口暂不支持远程中断运行中的对话".into()),
            _ => Err(format!("Unsupported Antigravity RPC method: {method}")),
        }
    }

    async fn poll_once(&self) {
        if let Ok(fresh) = self.list_sessions_internal().await {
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
            let removed: Vec<String> = prev
                .keys()
                .filter(|k| !seen.contains(*k))
                .cloned()
                .collect();
            for rid in removed {
                prev.remove(&rid);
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
pub fn spawn_antigravity_adapter(bus: Arc<HubBus>, cfg: AntigravityConfig) {
    tokio::spawn(async move {
        let live = cfg.has_live_api();
        let state = Arc::new(AntigravityAdapterState {
            bus: Arc::clone(&bus),
            cfg,
            http: Client::builder()
                .no_proxy()
                .build()
                .unwrap_or_else(|_| Client::new()),
            followed_sessions: RwLock::new(HashMap::new()),
            last_workspaces: RwLock::new(HashMap::new()),
            last_sessions: RwLock::new(HashMap::new()),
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
                model_selection: false,
            },
        };

        let (hub_tx, mut hub_rx) = mpsc::unbounded_channel::<String>();
        bus.register_adapter(descriptor, hub_tx).await;
        tracing::info!(
            "Built-in Antigravity adapter registered on HubBus (live_api={live})"
        );

        // Background live sync poller
        let poll_state = Arc::clone(&state);
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(2));
            ticker.tick().await;
            loop {
                ticker.tick().await;
                poll_state.poll_once().await;
            }
        });

        // Hub -> Adapter command loop
        while let Some(raw) = hub_rx.recv().await {
            let Ok(frame) = serde_json::from_str::<HubToAdapterFrame>(&raw) else {
                continue;
            };
            let st = Arc::clone(&state);
            tokio::spawn(async move {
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
    });
}
