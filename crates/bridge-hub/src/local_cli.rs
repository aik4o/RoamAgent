//! Native local chat logs and print-mode transports for Pi and Claude Code.
mod history;
use crate::{
    adapter_bus::HubBus,
    cli::{label, Program, CC, PI},
};
use bridge_protocol::{AdapterToHubFrame, AgentCapabilities, AgentDescriptor, HubToAdapterFrame};
use history::Entry;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
use tokio::sync::mpsc;
use tokio::task::{AbortHandle, JoinSet};

fn home() -> Result<PathBuf, String> {
    std::env::var_os("USERPROFILE")
        .or_else(|| std::env::var_os("HOME"))
        .map(PathBuf::from)
        .ok_or_else(|| "无用户目录".into())
}
fn key(agent: &str, sid: &str) -> String {
    format!("{agent}_{sid}")
}
fn folder(agent: &str, cwd: &str) -> String {
    format!(
        "{agent}-dir:{}",
        hex::encode(<sha2::Sha256 as sha2::Digest>::digest(cwd.as_bytes()))
    )
}
fn blank(agent: &str, sid: &str, cwd: &str) -> Entry {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64;
    Entry {
        path: None,
        size: 0,
        count: 0,
        summary: json!({"id":key(agent,sid),"agentId":agent,"workspaceId":folder(agent,cwd),"cwd":cwd,"title":"新对话","running":false,"updatedAt":now,"blank":true,"pinned":false,"archived":false}),
    }
}
type Reply = Result<Value, String>;
type Channel = mpsc::Sender<(String, tokio::task::Id, Event)>;
enum Event {
    Delta(String),
    Done(Result<(), String>),
}
#[derive(Clone, Default)]
struct Choice {
    model: Option<String>,
    permission: Option<String>,
}
fn presets(agent: &str) -> Value {
    if agent == CC {
        json!([
           {"value":"chat","name":"纯对话","description":"禁用内置工具和 MCP。"},
           {"value":"plan","name":"计划模式","description":"仅使用 Claude Code 计划模式允许的操作。"},
           {"value":"default","name":"默认审批","description":"使用本机 Claude Code 的权限设置。需要交互授权的操作可能被拒绝。"},
           {"value":"acceptEdits","name":"允许编辑","description":"允许 Claude Code 自动接受文件编辑。"}
        ])
    } else {
        json!([
           {"value":"chat","name":"纯对话","description":"禁用工具、扩展和 MCP。"},
           {"value":"read","name":"只读工具","description":"仅允许读取、搜索和列出文件。"},
           {"value":"edit","name":"允许编辑","description":"允许读写文件，禁用 Shell、扩展和 MCP。"},
           {"value":"native","name":"本机 Pi","description":"使用本机原生工具及扩展，可能执行命令和修改文件，无额外审批。"}
        ])
    }
}

async fn models(bin: &Program) -> Vec<String> {
    if bin.id == CC {
        return vec!["sonnet".into(), "opus".into(), "haiku".into()];
    }
    let mut cmd = bin.command();
    cmd.args(["--list-models", "--no-extensions", "--no-mcp"])
        .env("NO_COLOR", "1")
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    let Ok(Ok(out)) = tokio::time::timeout(Duration::from_secs(9), cmd.output()).await else {
        return vec![];
    };
    if !out.status.success() {
        return vec![];
    }
    let mut found = Vec::new();
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        let mut cols = line.split_whitespace();
        let (Some(provider), Some(model)) = (cols.next(), cols.next()) else {
            continue;
        };
        if provider == "provider"
            || cols.next().is_none()
            || !provider
                .chars()
                .chain(model.chars())
                .all(|c| c.is_ascii_alphanumeric() || "-._/:".contains(c))
        {
            continue;
        }
        let id = format!("{provider}/{model}");
        if !found.contains(&id) {
            found.push(id)
        }
    }
    found
}
fn prompt(
    bin: &Program,
    entry: &Entry,
    choice: &Choice,
    params: &Value,
) -> Result<(tokio::process::Command, Vec<u8>), String> {
    let text = params["text"]
        .as_str()
        .filter(|v| !v.trim().is_empty())
        .ok_or("请输入消息")?;
    let cwd = entry.summary["cwd"].as_str().ok_or("项目不存在")?;
    if !std::path::Path::new(cwd).is_dir() {
        return Err("原项目目录已不存在，请选择其他项目".into());
    }
    let sid = entry.summary["id"]
        .as_str()
        .and_then(|v| v.split_once('_'))
        .ok_or("无效的对话 ID")?
        .1;
    let mut cmd = bin.command();
    cmd.current_dir(cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    if let Some(model) = &choice.model {
        cmd.arg("--model").arg(model);
    }
    if bin.id == CC {
        // Old Claude builds prune every project's old transcripts at startup.
        // Keep the override process-local, including for read-only chat turns.
        cmd.args([
            "--settings",
            r#"{"cleanupPeriodDays":36500}"#,
            "-p",
            "--verbose",
            "--output-format",
            "stream-json",
            "--input-format",
            "stream-json",
            "--include-partial-messages",
        ]);
        cmd.arg(if entry.path.is_some() {
            "--resume"
        } else {
            "--session-id"
        })
        .arg(sid);
        match choice.permission.as_deref().unwrap_or("default") {
            "chat" => {
                cmd.args(["--tools", "", "--strict-mcp-config"]);
            }
            mode @ ("plan" | "default" | "acceptEdits") => {
                cmd.args(["--permission-mode", mode]);
            }
            _ => return Err("未知的权限预设".into()),
        }
        let mut content = vec![json!({"type":"text","text":text})];
        for f in params["files"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|f| f["mediaType"].is_string())
        {
            content.push(json!({"type":"image","source":{"type":"base64","media_type":f["mediaType"],"data":f["data"]}}));
        }
        let input = json!({"type":"user","message":{"role":"user","content":content}});
        Ok((cmd, format!("{input}\n").into_bytes()))
    } else {
        cmd.args(["--mode", "json", "--print"]);
        if let Some(file) = &entry.path {
            cmd.arg("--session").arg(file);
        } else {
            cmd.args(["--session-id", sid]);
        }
        let permission = choice.permission.as_deref().unwrap_or("chat");
        if permission != "native" {
            cmd.args(["--no-extensions", "--no-mcp"]);
        }
        match permission {
            "chat" => {
                cmd.arg("--no-tools");
            }
            "read" => {
                cmd.args(["--tools", "read,grep,find,ls"]);
            }
            "edit" => {
                cmd.args(["--tools", "read,grep,find,ls,edit,write"]);
            }
            "native" => {}
            _ => return Err("未知的权限预设".into()),
        }
        for img in params["files"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|f| f["mediaType"].is_string())
        {
            if let Some(path) = img["path"].as_str() {
                cmd.arg(format!("@{path}"));
            }
        }
        Ok((cmd, text.as_bytes().to_vec()))
    }
}
async fn run(
    mut child: tokio::process::Child,
    bytes: Vec<u8>,
    id: &str,
    sender: &Channel,
) -> Result<(), String> {
    let mut input = child.stdin.take().ok_or("输入管道不可用")?;
    let mut lines = tokio::io::BufReader::new(child.stdout.take().ok_or("输出管道不可用")?).lines();
    let write = async move {
        input
            .write_all(&bytes)
            .await
            .map_err(|_| "CLI 拒绝输入".to_string())
    };
    let read = async {
        let mut failed = false;
        let mut problem = None;
        while let Some(line) = lines.next_line().await.map_err(|e| e.to_string())? {
            let Ok(v) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let delta = match v["type"].as_str() {
                Some("stream_event") => v.pointer("/event/delta/text"),
                Some("message_update") if v["assistantMessageEvent"]["type"] == "text_delta" => {
                    v.pointer("/assistantMessageEvent/delta")
                }
                _ => None,
            };
            if let Some(t) = delta.and_then(Value::as_str) {
                sender
                    .send((id.into(), tokio::task::id(), Event::Delta(t.into())))
                    .await
                    .map_err(|_| "连接已关闭".to_string())?;
            }
            if v["is_error"] == true
                || v["type"] == "error"
                || v["message"]["stopReason"] == "error"
            {
                failed = true;
                let detail = v["message"]["errorMessage"]
                    .as_str()
                    .or_else(|| v["result"].as_str())
                    .unwrap_or_default()
                    .to_lowercase();
                problem = if detail.contains("余额不足") || detail.contains("insufficient balance")
                {
                    Some("服务商余额不足或没有可用资源包，请更换模型或检查账户")
                } else if detail.contains("429") {
                    Some("服务商限流或额度不足，请稍后重试")
                } else if detail.contains("connection error") || detail.contains("fetch failed") {
                    Some("无法连接模型服务，请检查电脑的 API 地址和代理")
                } else if detail.contains("authentication") || detail.contains("401") {
                    Some("模型服务未登录或凭证失效，请在电脑端确认")
                } else {
                    None
                };
            }
            if v["type"] == "message_end"
                && v["message"]["role"] == "assistant"
                && v["message"]["stopReason"] == "stop"
            {
                failed = false;
            }
        }
        let status = child.wait().await.map_err(|e| e.to_string())?;
        if failed || !status.success() {
            Err(problem
                .unwrap_or("CLI 未完成回复，请检查登录、当前模型与项目权限")
                .to_string())
        } else {
            Ok(())
        }
    };
    tokio::try_join!(write, read)?;
    Ok(())
}

struct Local {
    bus: Arc<HubBus>,
    bin: Program,
    entries: HashMap<String, Entry>,
    folders: BTreeMap<String, String>,
    choices: HashMap<String, Choice>,
    models: Vec<String>,
    tasks: JoinSet<()>,
    running: HashMap<String, AbortHandle>,
    following: HashSet<String>,
    events: Channel,
}
impl Local {
    fn workspaces(&self) -> Vec<Value> {
        let agent = self.bin.id;
        self.folders.iter().map(|(id,cwd)|{
    let title=std::path::Path::new(cwd).file_name().and_then(|v|v.to_str()).unwrap_or(cwd);
    let sids:Vec<_>=self.entries.values().filter(|e|e.summary["workspaceId"]==*id).map(|e|&e.summary["id"]).collect();
    json!({"id":id,"agentId":agent,"path":cwd,"title":title,"sessionIds":sids,"createdAt":"","updatedAt":""})
  }).collect()
    }
    async fn publish(&self, id: &str) {
        if let Some(e) = self.entries.get(id) {
            self.bus
                .broadcast_global(&json!({"type":"session.upsert","session":e.summary}))
                .await;
        }
    }
    async fn remove(&mut self, id: &str) {
        self.entries.remove(id);
        self.choices.remove(id);
        self.following.remove(id);
        self.bus
            .broadcast_global(
                &json!({"type":"session.remove","agentId":self.bin.id,"sessionId":id}),
            )
            .await;
    }
    async fn refresh(&mut self, initial: bool) -> Result<(), String> {
        let agent = self.bin.id;
        let prev = self.entries.clone();
        let mut fresh = tokio::task::spawn_blocking(move || history::scan(agent, &prev))
            .await
            .map_err(|e| e.to_string())??;
        let removed: Vec<_> = self
            .entries
            .iter()
            .filter(|(k, v)| {
                v.path.is_some() && !fresh.contains_key(*k) && !self.running.contains_key(*k)
            })
            .map(|(k, _)| k.clone())
            .collect();
        for id in removed {
            self.remove(&id).await;
        }
        let mut added_folder = false;
        for (id, e) in fresh.drain() {
            if self.running.contains_key(&id) {
                continue;
            }
            let previous = self.entries.get(&id);
            if previous.is_some_and(|v| v.summary == e.summary && v.size == e.size) {
                continue;
            }
            let count = previous.map_or(0, |e| e.count);
            if let Some(cwd) = e.summary["cwd"].as_str() {
                added_folder |= self
                    .folders
                    .insert(folder(agent, cwd), cwd.to_owned())
                    .is_none();
            }
            self.entries.insert(id.clone(), e);
            if initial {
                continue;
            }
            self.publish(&id).await;
            if self.following.contains(&id) && self.entries[&id].count > count {
                if let Ok(msgs) = self.read(&id).await {
                    for m in msgs.into_iter().skip(count) {
                        self.bus.handle_adapter_frame(agent,AdapterToHubFrame::SessionEvent{session_id:id.clone(),event:json!({"type":"message.committed","message":m,"agentId":agent,"sessionId":id})}).await;
                    }
                }
            }
        }
        if added_folder && !initial {
            self.bus.refresh_clients();
        }
        Ok(())
    }
    async fn read(&self, id: &str) -> Result<Vec<Value>, String> {
        let agent = self.bin.id;
        let entry = self.entries.get(id).ok_or("对话不存在")?.clone();
        tokio::task::spawn_blocking(move || history::messages(agent, &entry))
            .await
            .map_err(|e| e.to_string())?
    }
    async fn handle(&mut self, method: &str, p: Value) -> Reply {
        let agent = self.bin.id;
        let id = p["sessionId"].as_str().unwrap_or_default();
        if !id.is_empty() && !self.entries.contains_key(id) {
            return Err("原对话不存在，请刷新".into());
        }
        match method {
            "listWorkspaces" => return Ok(json!(self.workspaces())),
            "listSessions" => {
                return Ok(Value::Array(
                    self.entries.values().map(|e| e.summary.clone()).collect(),
                ))
            }
            "listPendingApprovals" => return Ok(json!([])),
            "createWorkspace" | "createSession" => {
                let cwd = if let Some(wid) = p["workspaceId"].as_str() {
                    self.folders.get(wid).ok_or("原项目不存在")?.clone()
                } else if let Some(c) = p[if method == "createWorkspace" {
                    "path"
                } else {
                    "cwd"
                }]
                .as_str()
                {
                    c.to_owned()
                } else if method == "createSession" {
                    let d = home()?.join("RoamAgent-CLI").join(agent);
                    std::fs::create_dir_all(&d).map_err(|e| e.to_string())?;
                    d.to_string_lossy().into_owned()
                } else {
                    return Err("请指定项目目录".into());
                };
                let path = std::path::Path::new(&cwd);
                if !path.is_absolute() || !path.is_dir() {
                    return Err("请选择已有电脑目录".into());
                }
                let wid = folder(agent, &cwd);
                self.folders.insert(wid.clone(), cwd.clone());
                if method == "createWorkspace" {
                    let w = self
                        .workspaces()
                        .into_iter()
                        .find(|v| v["id"] == wid)
                        .ok_or("未找到项目")?;
                    self.bus
                        .broadcast_global(&json!({"type":"workspace.upsert","workspace":w}))
                        .await;
                    return Ok(w);
                }
                let e = blank(agent, &uuid::Uuid::new_v4().to_string(), &cwd);
                let result = e.summary.clone();
                let id = result["id"].as_str().unwrap();
                self.entries.insert(id.to_owned(), e);
                self.publish(id).await;
                return Ok(result);
            }
            "getSessionOptions" => {
                if self.models.is_empty() {
                    self.models = models(&self.bin).await;
                }
                let selected = self.choices.get(id).cloned().unwrap_or_default();
                let current = selected.model.or_else(|| {
                    self.entries.get(id)?.summary["model"]
                        .as_str()
                        .map(String::from)
                });
                let opts: Vec<_> = self
                    .models
                    .iter()
                    .map(|m| json!({"provider":agent,"model":m,"label":m}))
                    .collect();
                return Ok(
                    json!({"models":opts,"current":current.map(|m|json!({"provider":agent,"model":m})),
       "permissions":presets(agent),"permission":selected.permission.as_deref().unwrap_or(if agent==PI{"chat"}else{"default"}),
       "modelDeferred":true,"permissionDeferred":true}),
                );
            }
            "getMessagesPage" | "getMessageDetail" => {
                let messages = self.read(id).await?;
                if method == "getMessageDetail" {
                    return messages
                        .into_iter()
                        .find(|m| m["seq"] == p["seq"])
                        .ok_or_else(|| "消息不存在".into());
                }
                let end = (p["beforeSeq"]
                    .as_u64()
                    .unwrap_or(u64::MAX)
                    .saturating_sub(1) as usize)
                    .min(messages.len());
                let start =
                    end.saturating_sub(p["limit"].as_u64().unwrap_or(25).clamp(1, 100) as usize);
                return Ok(
                    json!({"sessionId":id,"messages":&messages[start..end],"cursor":messages.len(),"hasMore":start>0,"nextBeforeSeq":start+1}),
                );
            }
            "cancelSession" => {
                let task = self.running.get(id).ok_or("当前无运行中的回复")?;
                task.abort();
                self.finish(id, Ok(())).await;
                return Ok(json!({"cancelled":true}));
            }
            _ => {}
        }
        if id.is_empty() {
            return Err("缺少对话标识".into());
        }
        if self.running.contains_key(id) {
            return Err("请等待当前回复结束".into());
        }
        match method {
            "selectModel" => {
                if self.models.is_empty() {
                    self.models = models(&self.bin).await;
                }
                let Some(model) = self
                    .models
                    .iter()
                    .find(|m| p["model"] == m.as_str() && p["provider"] == agent)
                else {
                    return Err("模型不可用".into());
                };
                self.choices.entry(id.into()).or_default().model = Some(model.clone());
                Ok(json!({"selected":{"provider":agent,"model":model},"deferred":true}))
            }
            "selectPermission" => {
                let mode = p["preset"].as_str().ok_or("缺少权限")?;
                if !presets(agent)
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|v| v["value"] == mode)
                {
                    return Err("未知的权限预设".into());
                }
                self.choices.entry(id.into()).or_default().permission = Some(mode.into());
                Ok(json!({"preset":mode,"deferred":true}))
            }
            "deleteSession" => {
                history::trash(agent, &self.entries[id])?;
                self.remove(id).await;
                Ok(json!({"deleted":true}))
            }
            "sendMessage" | "sendAttachments" => {
                let e = self.entries.get_mut(id).unwrap();
                if let Some(path) = &e.path {
                    if history::stamp(path)
                        != (e.summary["updatedAt"].as_i64().unwrap_or(0), e.size)
                    {
                        return Err("原对话已变化，请刷新后发送".into());
                    }
                }
                let choice = self.choices.get(id).cloned().unwrap_or_default();
                let (mut cmd, bytes) = prompt(&self.bin, e, &choice, &p)?;
                let child = cmd.spawn().map_err(|e| format!("启动 CLI 失败：{e}"))?;
                let tx = self.events.clone();
                let sid = id.to_owned();
                let worker = self.tasks.spawn(async move {
                    let status = run(child, bytes, &sid, &tx).await;
                    let _ = tx.send((sid, tokio::task::id(), Event::Done(status))).await;
                });
                self.running.insert(id.to_owned(), worker);
                e.summary["running"] = json!(true);
                self.publish(id).await;
                self.bus.broadcast_session(agent,id,&json!({"type":"message.stream_start","sessionId":id,"agentId":agent,"attemptId":uuid::Uuid::new_v4().to_string()})).await;
                Ok(json!({"accepted":true}))
            }
            _ => Err("此 CLI 不支持该操作".into()),
        }
    }
    async fn finish(&mut self, id: &str, result: Result<(), String>) {
        let agent = self.bin.id;
        self.running.remove(id);
        self.bus
            .broadcast_session(
                agent,
                id,
                &json!({"type":"message.stream_end","agentId":agent,"sessionId":id}),
            )
            .await;
        if let Some(e) = self.entries.get_mut(id) {
            e.summary["running"] = json!(false);
        }
        let refreshed = self.refresh(false).await;
        self.publish(id).await;
        if let Err(msg) = result.and(refreshed) {
            self.bus
                .broadcast_global(
                    &json!({"type":"session.error","agentId":agent,"sessionId":id,"message":msg}),
                )
                .await;
        }
    }
}
pub fn spawn(bus: Arc<HubBus>, bin: Program) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let agent = bin.id;
        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
        let (events, mut updates) = mpsc::channel(256);
        let mut state = Local {
            bus: bus.clone(),
            bin,
            entries: HashMap::new(),
            folders: BTreeMap::new(),
            choices: HashMap::new(),
            models: vec![],
            tasks: JoinSet::new(),
            running: HashMap::new(),
            following: HashSet::new(),
            events,
        };
        if let Err(err) = state.refresh(true).await {
            bus.connections.failed(agent, err);
            bus.refresh_clients();
            return;
        }
        let descriptor = AgentDescriptor {
            id: agent.into(),
            kind: agent.into(),
            display_name: label(agent).into(),
            available: true,
            capabilities: AgentCapabilities {
                create_workspace: true,
                delete_workspace: false,
                create_session: true,
                delete_session: true,
                rename_session: false,
                pin_session: false,
                stream_delta: true,
                approvals: false,
                model_selection: true,
            },
        };
        if !bus.register_adapter(descriptor, tx).await {
            return;
        }
        let mut tick = tokio::time::interval(Duration::from_secs(6));
        loop {
            tokio::select! {
              item=rx.recv()=>{
                 let Some(raw)=item else{break};
                 let Ok(frame)=serde_json::from_str::<HubToAdapterFrame>(&raw)else{continue};
                 match frame{
                    HubToAdapterFrame::SessionFollow{session_id}=>{state.following.insert(session_id);}
                    HubToAdapterFrame::SessionUnfollow{session_id}=>{state.following.remove(&session_id);}
                    HubToAdapterFrame::RpcRequest{rpc_id,method,params}=>{
                       let result=state.handle(&method,params).await;
                       bus.handle_adapter_frame(agent,AdapterToHubFrame::RpcResponse{rpc_id,ok:result.is_ok(),result:result.as_ref().ok().cloned(),error:result.err()}).await;
                    }
                 }
              }
              Some((id,owner,event))=updates.recv()=>{
                if !state.running.get(&id).is_some_and(|t| t.id()==owner){continue}
                match event{
                  Event::Done(r)=>state.finish(&id,r).await,
                  Event::Delta(text)=>bus.broadcast_session(agent,&id,&json!({"type":"message.stream_delta","agentId":agent,"sessionId":id,"channel":"text","delta":text})).await,
                }
              }
              _=tick.tick()=>{while state.tasks.try_join_next().is_some(){} let _=state.refresh(false).await;}
            }
        }
    })
}
