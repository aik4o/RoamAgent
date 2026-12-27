//! Shared ACP transport. Each CLI owns an independent session namespace.
use crate::cli::{label, Program, CURSOR, OC};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use bridge_protocol::{AdapterToHubFrame, AgentCapabilities, AgentDescriptor, HubToAdapterFrame};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{ChildStdin, ChildStdout};
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::{adapter_bus::HubBus, antigravity_adapter::parse_iso_to_ms, connections::AGY};

type Reply = Result<Value, String>;
const LIST_TIMEOUT: &str = "session/list 超时，请先刷新核实结果";
fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}
fn prefix(agent: &str) -> &'static str {
    match agent {
        OC => "oc_",
        CURSOR => "cursor_",
        _ => "agy_",
    }
}
fn key(agent: &str, raw: &str) -> String {
    format!("{}{raw}", prefix(agent))
}
fn workspace(agent: &str, cwd: &str) -> String {
    format!(
        "{agent}-dir:{}",
        hex::encode(<sha2::Sha256 as sha2::Digest>::digest(cwd.as_bytes()))
    )
}
fn raw<'a>(agent: &str, id: &'a str) -> Result<&'a str, String> {
    id.strip_prefix(prefix(agent))
        .filter(|s| match agent {
            OC => s.strip_prefix("ses_").is_some_and(|tail| {
                (8..=120).contains(&tail.len()) && tail.bytes().all(|b| b.is_ascii_alphanumeric())
            }),
            CURSOR => {
                !s.is_empty()
                    && s.len() <= 128
                    && s.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
            }
            _ => Uuid::try_parse(s).is_ok_and(|u| u.to_string() == *s),
        })
        .ok_or_else(|| "无效的 CLI 对话".into())
}

#[derive(Default)]
struct Transcript {
    messages: Vec<Value>,
    role: String,
    text: String,
}
impl Transcript {
    fn flush(&mut self) -> Option<Value> {
        let text = std::mem::take(&mut self.text);
        if text.trim().is_empty() {
            return None;
        }
        let msg = json!({"role":self.role,"seq":self.messages.len()+1,"time":now(),
            "blocks":[{"type":"text","text":text}]});
        self.messages.push(msg.clone());
        Some(msg)
    }
    fn append(&mut self, role: &str, text: &str) {
        if self.role != role {
            self.flush();
            self.role = role.into();
        }
        self.text.push_str(text);
    }
    fn page(&self, id: &str, p: &Value) -> Value {
        let end = p["beforeSeq"]
            .as_u64()
            .map(|v| v.saturating_sub(1) as usize)
            .unwrap_or(usize::MAX)
            .min(self.messages.len());
        let start = end.saturating_sub(p["limit"].as_u64().unwrap_or(25).clamp(1, 100) as usize);
        json!({"sessionId":id,"messages":&self.messages[start..end],"hasMore":start>0,
            "cursor":self.messages.len(),"nextBeforeSeq":start+1})
    }
}

fn options(agent: &str, resp: &Value) -> Value {
    let configs = resp["configOptions"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    let find = |kind: &str| {
        configs
            .iter()
            .find(|v| v["category"] == kind || v["id"] == kind)
    };
    let model = find("model");
    let mode = find("mode");
    let rows = |list: &Value| -> Vec<Value> {
        list.as_array()
            .into_iter()
            .flatten()
            .flat_map(|row| {
                row["options"]
                    .as_array()
                    .cloned()
                    .unwrap_or_else(|| vec![row.clone()])
            })
            .collect()
    };
    let models: Vec<_> = rows(
        model
            .map(|c| &c["options"])
            .unwrap_or(&resp["models"]["availableModels"]),
    )
    .into_iter()
    .filter_map(|m| {
        let id = m["value"].as_str().or_else(|| m["modelId"].as_str())?;
        Some(json!({"provider":agent,"model":id,"label":m["name"]}))
    })
    .collect();
    let presets: Vec<_> = rows(
        mode.map(|c| &c["options"])
            .unwrap_or(&resp["modes"]["availableModes"]),
    )
    .into_iter()
    .filter_map(|v| {
        let id = v["value"].as_str().or_else(|| v["id"].as_str())?;
        let allowed = match agent {
            AGY => matches!(id, "plan" | "default" | "accept-edits" | "auto"),
            OC => matches!(id, "plan" | "build"),
            CURSOR => matches!(id, "ask" | "plan" | "agent" | "default"),
            _ => false,
        };
        allowed.then(|| json!({"value":id,"name":v["name"],"description":v["description"]}))
    })
    .collect();
    json!({"models":models,"permissions":presets,
      "modelKey":model.map(|c|&c["id"]),"modeKey":mode.map(|c|&c["id"]),
      "current":{"provider":agent,"model":model.map(|c|&c["currentValue"]).unwrap_or(&resp["models"]["currentModelId"])},
      "permission":mode.map(|c|&c["currentValue"]).unwrap_or(&resp["modes"]["currentModeId"])})
}

struct Client {
    bus: Arc<HubBus>,
    child: tokio::process::Child,
    input: ChildStdin,
    output: Lines<BufReader<ChildStdout>>,
    next: u64,
    sessions: BTreeMap<String, Value>,
    folders: BTreeMap<String, String>,
    history: HashMap<String, Transcript>,
    settings: HashMap<String, Value>,
    prompts: HashMap<u64, String>,
    approvals: HashMap<String, (Value, Value)>,
    bin: Program,
    following: HashSet<String>,
}

impl Client {
    async fn write(&mut self, v: Value) -> Result<(), String> {
        let mut bytes = serde_json::to_vec(&v).map_err(|e| e.to_string())?;
        bytes.push(b'\n');
        self.input
            .write_all(&bytes)
            .await
            .map_err(|_| "CLI 输入管道已关闭".to_string())
    }
    async fn request(&mut self, method: &str, p: Value) -> Result<u64, String> {
        self.next += 1;
        self.write(json!({"jsonrpc":"2.0","method":method,"params":p,"id":self.next}))
            .await?;
        Ok(self.next)
    }
    async fn call(&mut self, method: &str, p: Value) -> Reply {
        self.call_with_deadline(method, p, false).await
    }
    async fn call_with_deadline(&mut self, method: &str, p: Value, startup: bool) -> Reply {
        // A cold OpenCode profile can bootstrap plugins before the first listing.
        // Keep the regular deadline for interactive RPCs and never replay a write.
        let seconds = if startup && self.bin.id == OC { 45 } else { 14 };
        let id = self.request(method, p).await?;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(seconds);
        loop {
            let line = tokio::time::timeout_at(deadline, self.output.next_line())
                .await
                .map_err(|_| match method {
                    "session/list" => LIST_TIMEOUT.to_owned(),
                    _ => format!("{method} 超时，请先刷新核实结果"),
                })?
                .map_err(|e| e.to_string())?
                .ok_or("CLI 已退出")?;
            let Ok(v) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if v["method"].is_null() && v["id"] == id {
                if let Some(error) = v["error"]["message"].as_str() {
                    return Err(error.chars().take(300).collect());
                }
                return Ok(v["result"].clone());
            }
            self.event(v).await?;
        }
    }
    async fn publish(&self, id: &str) {
        if let Some(s) = self.sessions.get(id) {
            self.bus
                .broadcast_global(&json!({"type":"session.upsert","session":s}))
                .await;
        }
    }
    async fn message(&self, id: &str, msg: Value) {
        let event =
            json!({"type":"message.committed","agentId":self.bin.id,"sessionId":id,"message":msg});
        self.bus
            .handle_adapter_frame(
                self.bin.id,
                AdapterToHubFrame::SessionEvent {
                    session_id: id.into(),
                    event,
                },
            )
            .await;
    }
    async fn event(&mut self, v: Value) -> Result<(), String> {
        let params = &v["params"];
        let id = key(
            self.bin.id,
            params["sessionId"].as_str().unwrap_or_default(),
        );
        match v["method"].as_str() {
            Some("session/update") => {
                let update = &params["update"];
                let kind = update["sessionUpdate"].as_str().unwrap_or_default();
                if kind == "session_info_update" && update["title"].is_string() {
                    if let Some(s) = self.sessions.get_mut(&id) {
                        s["title"] = update["title"].clone();
                    }
                    self.publish(&id).await;
                }
                let Some(log) = self.history.get_mut(&id) else {
                    return Ok(());
                };
                let Some(text) = update["content"]["text"].as_str() else {
                    return Ok(());
                };
                let running = self.sessions.get(&id).is_some_and(|s| s["running"] == true);
                match kind {
                    "user_message_chunk" if !running => log.append("user", text),
                    "agent_message_chunk" => {
                        log.append("assistant", text);
                        if running {
                            self.bus
                                .broadcast_session(
                                    self.bin.id,
                                    &id,
                                    &json!({"type":"message.stream_delta",
                                "agentId":self.bin.id,"sessionId":id,"channel":"text","delta":text}),
                                )
                                .await;
                        }
                    }
                    _ => {}
                }
            }
            Some("session/request_permission") => {
                let request = Uuid::new_v4().to_string();
                let approval = json!({"requestId":request,"sessionId":id,"agentId":self.bin.id,"createdAt":now(),
                    "toolName":params["toolCall"]["title"].as_str().unwrap_or("CLI 工具")});
                self.approvals.insert(request, (approval.clone(), v));
                self.bus
                    .broadcast_global(&json!({"type":"approval.requested","approval":approval}))
                    .await;
            }
            Some(_) if !v["id"].is_null() => {
                self.write(json!({"jsonrpc":"2.0","id":v["id"],"error":{"code":-32601,"message":"Unsupported"}})).await?;
            }
            None => {
                let Some(id) = v["id"].as_u64().and_then(|n| self.prompts.remove(&n)) else {
                    return Ok(());
                };
                self.bus
                    .broadcast_session(
                        self.bin.id,
                        &id,
                        &json!({"type":"message.stream_end","agentId":self.bin.id,"sessionId":id}),
                    )
                    .await;
                if let Some(log) = self.history.get_mut(&id) {
                    if let Some(msg) = log.flush() {
                        self.message(&id, msg).await;
                    }
                }
                if let Some(err) = v["error"]["message"].as_str() {
                    self.bus.broadcast_global(&json!({"type":"session.error","agentId":self.bin.id,"sessionId":id,"message":err.chars().take(300).collect::<String>()})).await;
                }
                if let Some(s) = self.sessions.get_mut(&id) {
                    s["running"] = json!(false);
                    s["updatedAt"] = json!(now());
                }
                self.publish(&id).await;
                let done: Vec<_> = self
                    .approvals
                    .iter()
                    .filter(|(_, (a, _))| a["sessionId"] == id)
                    .map(|(k, _)| k.clone())
                    .collect();
                for k in done {
                    self.resolved(&k).await;
                }
            }
            _ => {}
        }
        Ok(())
    }

    async fn resolved(&mut self, request: &str) {
        self.approvals.remove(request);
        self.bus
            .broadcast_global(&json!({"type":"approval.resolved","requestId":request}))
            .await;
    }
    async fn approve(&mut self, p: &Value) -> Reply {
        let k = p["requestId"].as_str().ok_or("缺少请求 ID")?;
        let (_, r) = self.approvals.get(k).ok_or("请求已过期")?;
        let kind = match p["decision"].as_str() {
            Some("allow") => "allow_once",
            Some("reject") => "reject_once",
            _ => return Err("无效决定".into()),
        };
        let option = r["params"]["options"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|v| v["kind"] == kind);
        let outcome = match option {
            Some(v) => json!({"outcome":"selected","optionId":v["optionId"]}),
            None if kind == "reject_once" => json!({"outcome":"cancelled"}),
            None => return Err("该工具不支持单次授权".into()),
        };
        self.write(json!({"jsonrpc":"2.0","id":r["id"],"result":{"outcome":outcome}}))
            .await?;
        self.resolved(k).await;
        Ok(json!(true))
    }
    fn summary(&mut self, id: &str, cwd: &str, title: &str, updated: i64) -> Value {
        let wid = workspace(self.bin.id, cwd);
        self.folders.insert(wid.clone(), cwd.to_string());
        json!({"id":id,"agentId":self.bin.id,"workspaceId":wid,"cwd":cwd,"title":title,
            "updatedAt":updated,"running":false,"blank":title=="新对话","archived":false,"pinned":false})
    }
    async fn refresh(&mut self, initial: bool) -> Result<(), String> {
        let mut rows = Vec::new();
        let mut params = json!({});
        let mut cursors = HashSet::new();
        loop {
            let mut response = self
                .call_with_deadline("session/list", params, initial && cursors.is_empty())
                .await?;
            rows.append(
                response["sessions"]
                    .as_array_mut()
                    .ok_or("无法读取 CLI 对话")?,
            );
            let Some(cursor) = response["nextCursor"].as_str().filter(|s| !s.is_empty()) else {
                break;
            };
            if !cursors.insert(cursor.to_string()) || cursors.len() > 100 {
                break;
            }
            params = json!({"cursor":cursor});
        }
        for r in rows {
            let (Some(sid), Some(cwd)) = (r["sessionId"].as_str(), r["cwd"].as_str()) else {
                continue;
            };
            let id = key(self.bin.id, sid);
            if raw(self.bin.id, &id).is_err() || !std::path::Path::new(cwd).is_absolute() {
                continue;
            }
            let updated = parse_iso_to_ms(r["updatedAt"].as_str().unwrap_or_default());
            if let Some(old) = self.sessions.get(&id) {
                if old["running"] == true || old["updatedAt"].as_i64().unwrap_or(0) >= updated {
                    continue;
                }
            }
            let title = r["title"]
                .as_str()
                .filter(|s| !s.is_empty())
                .unwrap_or("新对话");
            let s = self.summary(&id, cwd, title, updated);
            self.sessions.insert(id.clone(), s);
            if !initial {
                self.publish(&id).await;
            }
            if self.settings.contains_key(&id) {
                if self.bin.id != CURSOR {
                    self.call("session/close", json!({"sessionId":sid})).await?;
                }
                self.settings.remove(&id);
            }
            if self.following.contains(&id) {
                let previous = self.history.get(&id).map_or(0, |h| h.messages.len());
                self.load(&id).await?;
                for msg in self.history[&id].messages.iter().skip(previous) {
                    self.message(&id, msg.clone()).await;
                }
            }
        }
        Ok(())
    }
    async fn load(&mut self, id: &str) -> Result<(), String> {
        if self.settings.contains_key(id) {
            return Ok(());
        }
        let cwd = self.sessions.get(id).ok_or("CLI 对话不存在")?["cwd"].clone();
        self.history.insert(id.into(), Transcript::default());
        let r = self
            .call(
                "session/load",
                json!({"sessionId":raw(self.bin.id, id)?,"cwd":cwd,"mcpServers":[]}),
            )
            .await?;
        self.history.get_mut(id).unwrap().flush();
        self.settings.insert(id.into(), options(self.bin.id, &r));
        Ok(())
    }

    fn folders(&self) -> Value {
        Value::Array(self.folders.iter().map(|(wid,cwd)|{
            let ids:Vec<_>=self.sessions.values().filter(|s|s["workspaceId"]==*wid).map(|s|&s["id"]).collect();
            let name=std::path::Path::new(cwd).file_name().and_then(|s|s.to_str()).unwrap_or(cwd);
            json!({"id":wid,"agentId":self.bin.id,"title":name,"path":cwd,"sessionIds":ids,"createdAt":"","updatedAt":""})
        }).collect())
    }

    async fn select(&mut self, id: &str, kind: &str, value: &Value) -> Result<(), String> {
        let sid = raw(self.bin.id, id)?;
        let config = self.settings[id][if kind == "model" {
            "modelKey"
        } else {
            "modeKey"
        }]
        .clone();
        if config.is_string() {
            let response = self
                .call(
                    "session/set_config_option",
                    json!({"sessionId":sid,"configId":config,"value":value}),
                )
                .await?;
            let updated = options(self.bin.id, &response);
            let selected = if kind == "model" {
                &updated["current"]["model"]
            } else {
                &updated["permission"]
            };
            if selected != value {
                return Err("CLI 未确认该选项，请刷新核对".into());
            }
            self.settings.insert(id.into(), updated);
        } else if kind == "model" {
            self.call(
                "session/set_model",
                json!({"sessionId":sid,"modelId":value}),
            )
            .await?;
        } else {
            self.call("session/set_mode", json!({"sessionId":sid,"modeId":value}))
                .await?;
        }
        Ok(())
    }
    async fn handle(&mut self, method: &str, p: Value) -> Reply {
        match method {
            "listWorkspaces" => return Ok(self.folders()),
            "listSessions" => return Ok(Value::Array(self.sessions.values().cloned().collect())),
            "listPendingApprovals" => {
                return Ok(Value::Array(
                    self.approvals.values().map(|(v, _)| v.clone()).collect(),
                ))
            }
            "respondApproval" => return self.approve(&p).await,
            "createWorkspace" => {
                let path = p["path"].as_str().ok_or("缺少项目路径")?;
                if !std::path::Path::new(path).is_absolute() || !std::path::Path::new(path).is_dir()
                {
                    return Err("请选择已有的电脑目录".into());
                }
                let wid = workspace(self.bin.id, path);
                self.folders.insert(wid.clone(), path.into());
                return self
                    .folders()
                    .as_array()
                    .unwrap()
                    .iter()
                    .find(|v| v["id"] == wid)
                    .cloned()
                    .ok_or("无效项目".into());
            }
            "createSession" => {
                let dir = if let Some(wid) = p["workspaceId"].as_str() {
                    PathBuf::from(self.folders.get(wid).ok_or("项目不存在")?)
                } else if let Some(cwd) = p["cwd"].as_str() {
                    PathBuf::from(cwd)
                } else {
                    let home = std::env::var_os("USERPROFILE")
                        .or_else(|| std::env::var_os("HOME"))
                        .ok_or("无主目录")?;
                    let d = PathBuf::from(home).join("RoamAgent-CLI");
                    std::fs::create_dir_all(&d).map_err(|e| e.to_string())?;
                    d
                };
                if !dir.is_absolute() || !dir.is_dir() {
                    return Err("请指定有效项目".into());
                }
                let response = self
                    .call("session/new", json!({"cwd":dir,"mcpServers":[]}))
                    .await?;
                let id = key(
                    self.bin.id,
                    response["sessionId"].as_str().ok_or("未返回会话 ID")?,
                );
                raw(self.bin.id, &id)?;
                self.settings
                    .insert(id.clone(), options(self.bin.id, &response));
                self.history.insert(id.clone(), Transcript::default());
                let s = self.summary(&id, &dir.to_string_lossy(), "新对话", now());
                self.sessions.insert(id.clone(), s.clone());
                self.publish(&id).await;
                return Ok(s);
            }
            "getSessionOptions" if p["sessionId"].is_null() && self.bin.id != AGY => {
                // OpenCode creates a persistent record on session/new. Do not create
                // a phantom conversation when the user only opens the draft picker.
                let mut catalog=self.settings.values().next().cloned().unwrap_or_else(||json!({
                    "models":[], "modelError":"请先在此项目中打开或创建一条对话以读取模型列表",
                    "permissions": if self.bin.id==OC {json!([{"value":"plan","name":"Plan"},{"value":"build","name":"Build"}])} else {json!([])}
                }));
                catalog["current"] = Value::Null;
                catalog["permission"] = Value::Null;
                return Ok(catalog);
            }
            "getSessionOptions" if p["sessionId"].is_null() => {
                // agy returns the model/mode catalog on session/new. Closing before
                // the first prompt leaves no conversation in its saved list.
                let draft = self
                    .call(
                        "session/new",
                        json!({
                            "cwd":std::env::temp_dir(), "mcpServers":[]
                        }),
                    )
                    .await?;
                let sid = draft["sessionId"].as_str().ok_or("未返回会话 ID")?;
                self.call("session/close", json!({"sessionId":sid})).await?;
                return Ok(options(self.bin.id, &draft));
            }
            _ => {}
        }
        let id = p["sessionId"].as_str().ok_or("缺少对话 ID")?;
        let sid = raw(self.bin.id, id)?;
        let s = self.sessions.get(id).ok_or("CLI 对话不存在")?;
        let running = s["running"] == true;
        if method == "cancelSession" {
            if !running {
                return Err("对话未运行".into());
            }
            self.write(
                json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":sid}}),
            )
            .await?;
            return Ok(json!({"cancelled":true}));
        }
        if running
            && !matches!(
                method,
                "getMessagesPage" | "getMessageDetail" | "getSessionOptions"
            )
        {
            return Err("请先等待当前回复结束".into());
        }
        if method == "deleteSession" {
            // On Windows agy keeps the SQLite handle even after session/close.
            // Only recycle our own idle transport; never stop a user's terminal.
            if self.bin.id == CURSOR {
                return Err("Cursor CLI 未提供单条删除接口".into());
            }
            if self.bin.id == AGY && cfg!(windows) && self.history.contains_key(id) {
                if !self.prompts.is_empty() || !self.approvals.is_empty() {
                    return Err("请等待其他 CLI 对话结束再删除".into());
                }
                let mut fresh = connect(self.bus.clone(), self.bin.clone()).await?;
                fresh.sessions = std::mem::take(&mut self.sessions);
                fresh.folders = std::mem::take(&mut self.folders);
                fresh.following = std::mem::take(&mut self.following);
                fresh.history = std::mem::take(&mut self.history);
                let mut old = std::mem::replace(self, fresh);
                drop(old.input);
                tokio::time::timeout(Duration::from_secs(3), old.child.wait())
                    .await
                    .map_err(|_| "agy 尚未退出，请稍后重试")?
                    .map_err(|e| e.to_string())?;
            } else if self.settings.contains_key(id) {
                self.call("session/close", json!({"sessionId":sid})).await?;
                self.settings.remove(id);
            }
            // Pass exactly one registered, canonical UUID. Never use bulk filters.
            let mut cmd = self.bin.command();
            if self.bin.id == OC {
                cmd.args(["session", "delete", sid])
                    .env("OPENCODE_DISABLE_AUTOUPDATE", "true")
                    .env("OPENCODE_DISABLE_MODELS_FETCH", "true")
                    .current_dir(std::env::temp_dir());
            } else {
                cmd.args(["conversations", "clean", "--yes", sid]);
            }
            cmd.stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .kill_on_drop(true);
            #[cfg(windows)]
            cmd.creation_flags(0x08000000);
            let result = tokio::time::timeout(Duration::from_secs(12), cmd.status())
                .await
                .map_err(|_| "删除超时，请刷新核实结果")?
                .map_err(|e| e.to_string())?;
            if !result.success() {
                return Err("CLI 未能删除该对话，请检查版本或对话是否仍被占用".into());
            }
            self.sessions.remove(id);
            self.history.remove(id);
            self.following.remove(id);
            self.bus
                .broadcast_global(
                    &json!({"type":"session.remove","agentId":self.bin.id,"sessionId":id}),
                )
                .await;
            return Ok(json!({"deleted":true}));
        }
        self.load(id).await?;
        match method {
            "getMessagesPage" => Ok(self.history[id].page(id, &p)),
            "getMessageDetail" => Ok(self.history[id]
                .messages
                .iter()
                .find(|m| m["seq"] == p["seq"])
                .cloned()
                .unwrap_or_default()),
            "getSessionOptions" => Ok(self.settings[id].clone()),
            "selectPermission" => {
                let preset = &p["preset"];
                if !self.settings[id]["permissions"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|v| v["value"] == *preset)
                {
                    return Err("权限选项无效".into());
                }
                self.select(id, "mode", preset).await?;
                self.settings.get_mut(id).unwrap()["permission"] = preset.clone();
                Ok(json!({"preset":preset}))
            }
            "selectModel" => {
                let model = &p["model"];
                if p["provider"] != self.bin.id
                    || !self.settings[id]["models"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .any(|m| m["model"] == *model)
                {
                    return Err("模型不可用".into());
                }
                self.select(id, "model", model).await?;
                let selected = json!({"provider":self.bin.id,"model":model});
                self.settings.get_mut(id).unwrap()["current"] = selected.clone();
                Ok(json!({"selected":selected}))
            }
            "sendMessage" | "sendAttachments" => {
                let text = p["text"]
                    .as_str()
                    .filter(|t| !t.trim().is_empty())
                    .ok_or("消息内容不能为空")?;
                let mut prompt = vec![json!({"type":"text","text":text})];
                if method == "sendAttachments" {
                    for file in p["files"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter(|f| f["mediaType"].is_string())
                    {
                        prompt.push(json!({"type":"image","data":file["data"],"mimeType":file["mediaType"]}));
                    }
                }
                let req = self
                    .request("session/prompt", json!({"sessionId":sid,"prompt":prompt}))
                    .await?;
                self.prompts.insert(req, id.to_owned());
                let s = self.sessions.get_mut(id).unwrap();
                s["running"] = json!(true);
                if s["blank"] == true {
                    s["title"] = json!(text
                        .lines()
                        .next()
                        .unwrap_or_default()
                        .chars()
                        .take(64)
                        .collect::<String>());
                }
                s["blank"] = json!(false);
                s["updatedAt"] = json!(now());
                self.publish(id).await;
                let log = self.history.get_mut(id).unwrap();
                log.append("user", text);
                if let Some(msg) = log.flush() {
                    self.message(id, msg).await;
                }
                Ok(json!({"accepted":true}))
            }
            _ => Err("CLI 不支持该操作".into()),
        }
    }
}
async fn connect(bus: Arc<HubBus>, bin: Program) -> Result<Client, String> {
    let mut cmd = bin.command();
    cmd.arg("acp");
    if bin.id == AGY {
        cmd.arg("--stdio");
    } else if bin.id == OC {
        cmd.env("OPENCODE_DISABLE_AUTOUPDATE", "true")
            .env("OPENCODE_DISABLE_MODELS_FETCH", "true");
    }
    if let Some(home) = std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME")) {
        if bin.id == OC {
            // The ACP launcher treats its cwd as a project. Keep it away from
            // the whole home tree. session/new and session/load supply the real cwd.
            let base = std::env::var_os("LOCALAPPDATA")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(home).join(".cache"));
            let dir = base.join("RoamAgent/opencode-acp");
            std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
            cmd.current_dir(dir);
        } else {
            cmd.current_dir(home);
        }
    }
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    #[cfg(windows)]
    cmd.creation_flags(0x08000000);
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let mut client = Client {
        bus: bus.clone(),
        input: child.stdin.take().unwrap(),
        output: BufReader::new(child.stdout.take().unwrap()).lines(),
        child,
        next: 0,
        sessions: Default::default(),
        folders: Default::default(),
        history: Default::default(),
        settings: Default::default(),
        prompts: Default::default(),
        approvals: Default::default(),
        bin,
        following: Default::default(),
    };
    let init = client
        .call_with_deadline(
            "initialize",
            json!({"protocolVersion":1,"clientCapabilities":{},
        "clientInfo":{"name":"RoamAgent","version":env!("CARGO_PKG_VERSION")}}),
            true,
        )
        .await?;
    if init["agentCapabilities"]["loadSession"] != true {
        return Err("当前 CLI 不支持加载对话，请更新 CLI".into());
    }
    Ok(client)
}

async fn serve(
    bus: Arc<HubBus>,
    bin: Program,
    tx: mpsc::UnboundedSender<String>,
    mut rx: mpsc::UnboundedReceiver<String>,
) -> Result<(), String> {
    let agent = bin.id;
    let mut client = connect(bus.clone(), bin).await?;
    client.refresh(true).await?;
    let descriptor = AgentDescriptor {
        id: agent.into(),
        kind: agent.into(),
        display_name: label(agent).into(),
        available: true,
        capabilities: AgentCapabilities {
            create_workspace: true,
            delete_workspace: false,
            create_session: true,
            delete_session: agent != CURSOR,
            rename_session: false,
            pin_session: false,
            stream_delta: true,
            approvals: true,
            model_selection: true,
        },
    };
    if !bus.register_adapter(descriptor, tx).await {
        return Ok(());
    }
    let mut interval = tokio::time::interval(Duration::from_secs(6));
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    interval.tick().await;
    let mut missed_list = false;
    loop {
        tokio::select! {
            cmd=rx.recv()=>{
                let Some(cmd)=cmd else{break};
                let Ok(frame)=serde_json::from_str::<HubToAdapterFrame>(&cmd) else{continue};
                match frame{
                    HubToAdapterFrame::RpcRequest{rpc_id,method,params}=>{
                        let r=client.handle(&method,params).await;
                        bus.handle_adapter_frame(agent,AdapterToHubFrame::RpcResponse{
                            rpc_id,ok:r.is_ok(),result:r.as_ref().ok().cloned(),error:r.err()}).await;
                    }
                    HubToAdapterFrame::SessionFollow{session_id}=>{client.following.insert(session_id);}
                    HubToAdapterFrame::SessionUnfollow{session_id}=>{client.following.remove(&session_id);}
                }
            }
            item=client.output.next_line()=>{
                let Some(line)=item.map_err(|e|e.to_string())? else{return Err("CLI 已退出，请检查登录状态并重新连接".into())};
                if let Ok(v)=serde_json::from_str(&line){client.event(v).await?;}
            }
            _=interval.tick(), if client.prompts.is_empty()=>{
                match client.refresh(false).await {
                    Ok(()) => missed_list = false,
                    Err(e) if agent == OC && !missed_list && e == LIST_TIMEOUT => {
                        // Preserve the cached list across one missed poll. Never retry a send.
                        missed_list = true;
                        interval.reset();
                    }
                    Err(e) => return Err(e),
                }
            }
        }
    }
    Ok(())
}

pub fn spawn(bus: Arc<HubBus>, bin: Program) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let (tx, rx) = mpsc::unbounded_channel();
        let agent = bin.id;
        if let Err(e) = serve(bus.clone(), bin, tx.clone(), rx).await {
            let msg = if agent == CURSOR && e.to_lowercase().contains("auth") {
                "Cursor CLI 未登录，请在电脑上运行 cursor-agent login 后重连".into()
            } else {
                e
            };
            bus.connections.failed(agent, msg);
            bus.detach(agent, Some(&tx)).await;
            bus.refresh_clients();
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cli_ids_and_history_are_separate_from_desktop() {
        let sid = Uuid::new_v4().to_string();
        assert_eq!(raw(AGY, &key(AGY, &sid)).unwrap(), sid);
        assert!(raw(AGY, &sid).is_err());
        assert!(raw(AGY, "agy_--yes").is_err());
        assert!(raw(AGY, &key(AGY, &sid[..8])).is_err());
        let mut log = Transcript::default();
        log.append("user", "test");
        log.append("assistant", "hel");
        log.append("assistant", "lo");
        log.flush();
        assert_eq!(
            log.page(&sid, &json!({"limit":1}))["messages"][0]["blocks"][0]["text"],
            "hello"
        );
        assert_eq!(
            log.page(&sid, &json!({"beforeSeq":2}))["messages"][0]["role"],
            "user"
        );
    }
    #[test]
    fn acp_ids_and_config_options_are_provider_specific() {
        let sid = "ses_abc1234567";
        assert_eq!(raw(OC, &key(OC, sid)).unwrap(), sid);
        assert!(raw(AGY, &key(OC, sid)).is_err());
        assert!(raw(OC, "oc_ses_../secrets").is_err());
        let cfg = options(
            OC,
            &json!({"configOptions":[
                {"id":"model","currentValue":"p/m","options":[{"options":[{"name":"M","value":"p/m"}]}]},
                {"id":"mode","currentValue":"plan","options":[{"value":"plan","name":"Plan"},{"value":"bypass"}]}
            ]}),
        );
        assert_eq!(cfg["current"]["model"], "p/m");
        assert_eq!(cfg["models"][0]["provider"], OC);
        assert_eq!(cfg["permissions"].as_array().unwrap().len(), 1);
    }
    #[test]
    fn acp_permissions_exclude_unrestricted_modes() {
        let v = options(
            AGY,
            &json!({"modes":{"currentModeId":"plan","availableModes":[{"id":"plan"},{"id":"bypass"}]}}),
        );
        assert_eq!(v["permissions"].as_array().unwrap().len(), 1);
        assert_eq!(v["permission"], "plan");
    }
}
