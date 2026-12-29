//! Personal Dot is a ChatGPT messaging room, separate from local Codex threads.
use super::*;
use crate::antigravity_adapter::parse_iso_to_ms;
use crate::connections::DOT;
use reqwest::{Client, RequestBuilder};
use std::collections::BTreeMap;

const PRIMARY: &str = "https://chatgpt.com/backend-api/tbo/primary";
const PAGE_SIZE: usize = 20;
const CHANGED: &str = "个人 Dot 已变化，请重新连接 Dot";
const LOGIN: &str = "请在电脑的 ChatGPT 桌面端登录后重新连接 Dot";
const UNKNOWN: &str = "Dot 未确认发送，请先查看原对话，避免重复发送";

#[derive(PartialEq, Eq)]
struct PersonalRoom {
    room: String,
    owner: String,
    profile: String,
}

fn field<'a>(value: &'a Value, key: &str) -> Result<&'a str, String> {
    value[key].as_str().filter(|v| !v.is_empty()).ok_or_else(|| "Dot 返回的数据不完整".into())
}

impl PersonalRoom {
    fn parse(data: &Value) -> Result<Self, String> {
        let p = &data["profile"];
        let s = &data["selection"];
        if p["scope"] != "personal" || p["status"] != "active" || s["available"] != true {
            return Err("请先在 ChatGPT 中启用个人 Dot".into());
        }
        let room = field(p, "messaging_room_id")?;
        if !room.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
            || s["messaging_room_id"] != room || s["aeon_id"] != p["id"]
        {
            return Err(CHANGED.into());
        }
        Ok(Self {
            room: room.into(),
            owner: field(p, "owner_account_user_id")?.into(),
            profile: field(p, "id")?.into(),
        })
    }

    fn url(&self) -> String {
        format!("https://chatgpt.com/backend-api/messaging/rooms/{}/messages", self.room)
    }

    fn session(&self) -> String {
        format!("dot-{}", self.room)
    }

    fn message(&self, item: &Value, seq: i64) -> Option<BridgeMessage> {
        if !item["deleted_at"].is_null() {
            return None;
        }
        // In personal DMs both participants can have role=user.
        let role = match item["account_user_id"].as_str() {
            Some(id) if id == self.owner => "user",
            Some(id) if !id.is_empty() => "assistant",
            _ if item["role"] == "assistant" || item["raw_messages"].is_array() => "assistant",
            _ => return None,
        };
        let content = &item["content"];
        let text = content["text"].as_str().filter(|s| !s.trim().is_empty())
            .or_else(|| item["preview"].as_str().filter(|s| !s.trim().is_empty()))
            .unwrap_or("（非文本消息，请在 Dot 中查看）");
        Some(BridgeMessage {
            seq, time: seq / 1000, role: role.into(),
            blocks: vec![MessageBlock::Text { text: text.to_owned() }],
            interrupted: None, streaming: None,
        })
    }
}

// Preserve the service's microsecond precision in the numeric mobile cursor.
fn sequence(item: &Value) -> Result<i64, String> {
    let date = field(item, "created_at")?;
    let ms = parse_iso_to_ms(date);
    if ms <= 0 || !date.ends_with('Z') {
        return Err("Dot 时间格式异常".into());
    }
    let fraction = date.split_once('.').map_or("", |(_, value)| value.trim_end_matches('Z'));
    let mut us = 0;
    for digit in fraction.bytes().chain(std::iter::repeat(b'0')).take(6) {
        if !digit.is_ascii_digit() { return Err("Dot 时间格式异常".into()); }
        us = us * 10 + i64::from(digit - b'0');
    }
    Ok(ms * 1000 + us)
}

async fn read(req: RequestBuilder) -> Result<Value, String> {
    decode_read(req.send().await).await
}

// A cold connection can time out before the adapter registers. Only the two
// initial GETs may retry, never a submission or an HTTP rejection.
async fn initial_get(http: &Client, url: &str, token: &str, timeout: Duration) -> Result<Value, String> {
    let get = || http.get(url).bearer_auth(token);
    match get().timeout(timeout).send().await {
        Err(e) if e.is_timeout() || e.is_connect() => read(get()).await,
        result => decode_read(result).await,
    }
}

async fn decode_read(result: reqwest::Result<reqwest::Response>) -> Result<Value, String> {
    let response = result.map_err(|e| {
        if e.is_timeout() { "读取 Dot 超时，请检查电脑网络" } else { "无法连接 Dot，请检查电脑网络" }
    })?;
    match response.status().as_u16() {
        200 => response.json().await.map_err(|_| "Dot 响应格式异常".into()),
        401 => Err(LOGIN.into()),
        403 => Err("当前账号无法访问 Dot".into()),
        status => Err(format!("读取 Dot 失败（HTTP {status}）")),
    }
}

async fn login(rpc: &CodexRpcClient) -> Result<String, String> {
    let auth = tokio::time::timeout(Duration::from_secs(3),
        rpc.call("getAuthStatus", json!({"includeToken":true, "refreshToken":false})))
        .await.map_err(|_| LOGIN)?.map_err(|_| LOGIN)?;
    if auth["authMethod"] != "chatgpt" { return Err(LOGIN.into()); }
    field(&auth, "authToken").map(str::to_owned).map_err(|_| LOGIN.into())
}

struct Dot {
    http: Client,
    rpc: Arc<CodexRpcClient>,
    room: PersonalRoom,
    session: BridgeSessionSummary,
    // Never accept a remote cursor or room address from a phone.
    before: BTreeMap<i64, String>,
    latest: Option<(i64, String)>,
}

impl Dot {
    async fn connect() -> Result<Self, String> {
        let http = Client::builder().https_only(true)
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .timeout(Duration::from_secs(5))
            .user_agent("RoamAgent/0.1")
            .build().map_err(|_| "Dot 连接初始化失败")?;
        let rpc = CodexRpcClient::spawn(mpsc::unbounded_channel().0).await
            .map_err(|_| "请先在电脑安装 ChatGPT 桌面端或 Codex")?;
        let token = login(&rpc).await?;
        // The initial TLS connection happens before registration, outside the snapshot deadline.
        let info = initial_get(&http, PRIMARY, &token, Duration::from_secs(12)).await?;
        let room = PersonalRoom::parse(&info)?;
        let session = BridgeSessionSummary {
            id: room.session(), agent_id: DOT.into(), workspace_id: None,
            title: info["profile"]["display_name"].as_str().filter(|s| !s.trim().is_empty())
                .unwrap_or("Dot").to_owned(),
            updated_at: parse_iso_to_ms(info["profile"]["updated_at"].as_str().unwrap_or("")),
            cwd: None, running: false, blank: false, archived: false, pinned: false, model: None,
        };
        let mut dot = Self { http, rpc, room, session, before: BTreeMap::new(), latest: None };
        let url = format!("{}?limit=1", dot.room.url());
        let data = initial_get(&dot.http, &url, &token, Duration::from_secs(5)).await?;
        dot.page(&data, 1, true)?;
        Ok(dot)
    }

    async fn checked_login(&self) -> Result<String, String> {
        let token = login(&self.rpc).await?;
        let info = read(self.http.get(PRIMARY).bearer_auth(&token)).await?;
        if PersonalRoom::parse(&info)? != self.room { return Err(CHANGED.into()); }
        Ok(token)
    }

    fn page(&mut self, data: &Value, limit: usize, recent: bool) -> Result<MessagesPage, String> {
        let rows = data["items"].as_array().ok_or("Dot 消息列表格式异常")?;
        let mut messages = Vec::new();
        let mut first = None;
        let mut last = None;
        for item in rows {
            let id = field(item, "id")?;
            let seq = sequence(item)?;
            if first.is_none() { first = Some((seq, id.to_owned())); }
            last = Some((seq, id.to_owned()));
            if let Some(message) = self.room.message(item, seq) { messages.push(message); }
        }
        if recent {
            if let Some((seq, id)) = last {
                self.latest = Some((seq, id));
                self.session.updated_at = seq / 1000;
            }
        }
        let next = first.filter(|_| rows.len() == limit && limit > 0).map(|(seq, id)| {
            if self.before.len() >= 1024 { self.before.clear(); }
            self.before.insert(seq, id);
            seq
        });
        Ok(MessagesPage {
            session_id: self.session.id.clone(),
            cursor: self.latest.as_ref().map_or(0, |(seq, _)| *seq),
            messages, has_more: next.is_some(), next_before_seq: next,
        })
    }

    async fn handle(&mut self, method: &str, params: Value) -> Result<Value, String> {
        match method {
            "listWorkspaces" | "listPendingApprovals" => return Ok(json!([])),
            "listSessions" => return Ok(json!([self.session])),
            _ if params["sessionId"] != self.session.id => return Err(CHANGED.into()),
            "getMessagesPage" => {
                let limit = params["limit"].as_u64().unwrap_or(20).clamp(1, PAGE_SIZE as u64) as usize;
                let before = params["beforeSeq"].as_i64();
                let mut req = self.http.get(self.room.url()).query(&[("limit", limit)]);
                if let Some(seq) = before {
                    let id = self.before.get(&seq).ok_or("请重新打开 Dot 加载历史")?;
                    req = req.query(&[("before", id)]);
                }
                let data = read(req.bearer_auth(self.checked_login().await?)).await?;
                Ok(json!(self.page(&data, limit, before.is_none())?))
            }
            "sendMessage" => {
                let text = field(&params, "text")?;
                if text.trim().is_empty() { return Err("请输入消息".into()); }
                let token = self.checked_login().await?;
                post_text(self.http.post(self.room.url()).bearer_auth(token), text).await
            }
            _ => Err("Dot 仅支持查看个人主对话和发送文本".into()),
        }
    }

    async fn poll(&mut self, bus: &HubBus) -> Result<(), String> {
        let mut req = self.http.get(self.room.url()).query(&[("limit", PAGE_SIZE)]);
        if let Some((_, id)) = &self.latest { req = req.query(&[("after", id)]); }
        let data = read(req.bearer_auth(self.checked_login().await?)).await?;
        let page = self.page(&data, 0, true)?;
        for message in page.messages {
            bus.broadcast_session(DOT, &self.session.id, &json!({
                "type":"message.committed", "agentId":DOT, "sessionId":self.session.id, "message":message,
            })).await;
        }
        Ok(())
    }
}

async fn post_text(req: RequestBuilder, text: &str) -> Result<Value, String> {
    let id = uuid::Uuid::new_v4().to_string();
    let response = req.json(&json!({
        "content":{"text":text}, "message_metadata":{}, "used_dictation":false,
        "request_id":id, "idempotency_token":id,
    })).send().await.map_err(|_| UNKNOWN)?;
    if response.status().is_client_error() {
        return Err(format!("Dot 拒绝发送（HTTP {}）", response.status().as_u16()));
    }
    if !response.status().is_success() { return Err(UNKNOWN.into()); }
    let ack = response.json::<Value>().await.map_err(|_| UNKNOWN)?;
    if field(&ack, "id").is_err() || (!ack["request_id"].is_null() && ack["request_id"] != id) {
        return Err(UNKNOWN.into());
    }
    Ok(json!({"accepted":true}))
}

pub(crate) fn spawn(bus: Arc<HubBus>) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut dot = match Dot::connect().await {
            Ok(dot) => dot,
            Err(error) => {
                bus.connections.failed(DOT, error);
                bus.refresh_clients();
                return;
            }
        };
        let (tx, mut rx) = mpsc::unbounded_channel();
        let descriptor = AgentDescriptor {
            id: DOT.into(), kind: DOT.into(), display_name: "Dot".into(), available: true,
            capabilities: AgentCapabilities {
                create_workspace: false, delete_workspace: false, create_session: false,
                delete_session: false, rename_session: false, pin_session: false,
                stream_delta: false, approvals: false, model_selection: false,
            },
        };
        if !bus.register_adapter(descriptor, tx.clone()).await { return; }
        let mut following = false;
        let mut poll_failed = false;
        let mut tick = tokio::time::interval(Duration::from_secs(4));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                item = rx.recv() => {
                    let Some(raw) = item else { break };
                    let Ok(frame) = serde_json::from_str::<HubToAdapterFrame>(&raw) else { continue };
                    match frame {
                        HubToAdapterFrame::SessionFollow { session_id } if session_id == dot.session.id => {
                            following = true;
                            poll_failed = false;
                            tick.reset();
                        }
                        HubToAdapterFrame::SessionUnfollow { session_id } if session_id == dot.session.id => {
                            following = false;
                        }
                        HubToAdapterFrame::RpcRequest { rpc_id, method, params } => {
                            let result = dot.handle(&method, params).await;
                            if method == "sendMessage" && result.is_ok() { tick.reset_immediately(); }
                            let (result, error) = match result {
                                Ok(value) => (Some(value), None),
                                Err(message) => (None, Some(message)),
                            };
                            bus.handle_adapter_frame(DOT, AdapterToHubFrame::RpcResponse {
                                rpc_id, ok: error.is_none(), result, error,
                            }).await;
                        }
                        _ => {}
                    }
                }
                _ = tick.tick(), if following => {
                    match dot.poll(&bus).await {
                        Ok(()) => poll_failed = false,
                        Err(error) => {
                            if !poll_failed {
                                bus.broadcast_session(DOT, &dot.session.id, &json!({
                                    "type":"session.error", "agentId":DOT, "sessionId":dot.session.id, "message":error,
                                })).await;
                            }
                            poll_failed = true;
                            tick.reset_after(Duration::from_secs(15));
                        }
                    }
                }
            }
        }
    })
}

#[cfg(test)]
mod tests;
