use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{ConnectInfo, DefaultBodyLimit, Path, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use bridge_protocol::{AdapterToHubFrame, HubClientCommand, QrPairingPayload};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tower_http::cors::CorsLayer;

use crate::adapter_bus::HubBus;
use crate::auth::PairingAuthStore;
use crate::network::{discover_detailed_endpoints, discover_endpoints};
use crate::pairing::{encode_pairing_uri, render_pairing_page_html, render_terminal_qr};
use crate::voice::{VoiceAsrService, VoiceTranscribeRequest};

#[derive(Clone)]
pub struct AppState {
    pub bus: Arc<HubBus>,
    pub auth: Arc<PairingAuthStore>,
    pub voice: Arc<VoiceAsrService>,
    pub port: u16,
    pub public_url: Option<String>,
}

pub struct HubConfig {
    pub host: String,
    pub port: u16,
    pub public_url: Option<String>,
    pub auth_store_path: Option<PathBuf>,
    pub host_name: Option<String>,
}

impl Default for HubConfig {
    fn default() -> Self {
        Self {
            host: "0.0.0.0".into(),
            port: 19527,
            public_url: None,
            auth_store_path: None,
            host_name: None,
        }
    }
}

pub struct RunningHub {
    pub addr: SocketAddr,
    pub state: AppState,
    shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
    join_handle: tokio::task::JoinHandle<()>,
}

impl RunningHub {
    pub fn bus(&self) -> Arc<HubBus> {
        Arc::clone(&self.state.bus)
    }

    pub fn pairing_payload(&self) -> QrPairingPayload {
        QrPairingPayload {
            v: 1,
            host_name: self.state.bus.host_name().to_string(),
            endpoints: discover_endpoints(self.addr.port(), self.state.public_url.as_deref()),
            pair_token: self.state.auth.pair_token(),
        }
    }

    pub fn pairing_uri(&self) -> String {
        encode_pairing_uri(&self.pairing_payload())
    }

    pub fn terminal_qr(&self) -> String {
        render_terminal_qr(&self.pairing_payload())
    }

    pub async fn shutdown(mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        let _ = self.join_handle.await;
    }
}

pub async fn start_hub(config: HubConfig) -> std::io::Result<RunningHub> {
    let bind_addr = format!("{}:{}", config.host, config.port);
    let listener = TcpListener::bind(&bind_addr).await?;
    let addr = listener.local_addr()?;

    let host_name = config.host_name.unwrap_or_else(|| {
        hostname::get()
            .ok()
            .and_then(|s| s.into_string().ok())
            .unwrap_or_else(|| "PC".to_string())
    });

    let state = AppState {
        bus: HubBus::new(host_name),
        auth: Arc::new(PairingAuthStore::new(config.auth_store_path)),
        voice: Arc::new(VoiceAsrService::new()),
        port: addr.port(),
        public_url: config.public_url,
    };

    let router = build_router(state.clone());
    let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();

    let join_handle = tokio::spawn(async move {
        let _ = axum::serve(
            listener,
            router.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .with_graceful_shutdown(async move {
            let _ = shutdown_rx.await;
        })
        .await;
    });

    Ok(RunningHub {
        addr,
        state,
        shutdown_tx: Some(shutdown_tx),
        join_handle,
    })
}

fn build_router(state: AppState) -> Router {
    Router::new()
        .route("/", get(get_pair_page))
        .route("/pair", get(get_pair_page))
        .route("/api/v1/local/rotate-pair", post(post_rotate_pair))
        .route("/api/v1/local/devices/{device_id}", delete(delete_device))
        .route("/api/v1/health", get(get_health))
        .route("/api/v1/pair", post(post_pair))
        .route("/api/v1/snapshot", get(get_snapshot))
        .route("/api/v1/host/dirs", get(get_host_dirs))
        .route("/api/v1/host/agents", get(get_host_agents))
        .route("/api/v1/host/agents/{agent_id}/launch", post(post_launch_host_agent))
        .route(
            "/api/v1/voice/transcribe",
            post(post_voice_transcribe).layer(DefaultBodyLimit::max(16 * 1024 * 1024)),
        )
        .route(
            "/api/v1/agents/{agent_id}/workspaces",
            post(post_create_workspace),
        )
        .route(
            "/api/v1/agents/{agent_id}/workspaces/{workspace_id}",
            delete(delete_workspace),
        )
        .route(
            "/api/v1/agents/{agent_id}/sessions",
            post(post_create_session),
        )
        .route(
            "/api/v1/agents/{agent_id}/sessions/{session_id}",
            delete(delete_session).patch(patch_session),
        )
        .route(
            "/api/v1/agents/{agent_id}/sessions/{session_id}/messages",
            get(get_messages_page).post(post_send_message),
        )
        .route(
            "/api/v1/agents/{agent_id}/sessions/{session_id}/messages/{seq}",
            get(get_message_detail),
        )
        .route(
            "/api/v1/agents/{agent_id}/sessions/{session_id}/cancel",
            post(post_cancel_session),
        )
        .route("/api/v1/agents/{agent_id}/models", get(get_models))
        .route(
            "/api/v1/agents/{agent_id}/sessions/{session_id}/model",
            post(post_select_model),
        )
        .route(
            "/api/v1/agents/{agent_id}/approvals/{request_id}",
            post(post_approval),
        )
        .route("/ws/v1/stream", get(ws_mobile_stream))
        .route("/ws/v1/adapter", get(ws_adapter_bridge))
        .layer(CorsLayer::permissive())
        .with_state(state)
}

fn err_response(code: u16, msg: impl Into<String>) -> Response {
    let status = StatusCode::from_u16(code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    (status, Json(json!({ "error": msg.into() }))).into_response()
}

fn require_loopback(addr: SocketAddr) -> Result<(), Response> {
    if addr.ip().is_loopback() {
        Ok(())
    } else {
        Err(err_response(
            403,
            "This endpoint is only accessible from localhost on the host PC",
        ))
    }
}

fn extract_bearer(headers: &HeaderMap) -> Option<String> {
    let val = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    let trimmed = val.trim();
    trimmed
        .strip_prefix("Bearer ")
        .or_else(|| trimmed.strip_prefix("bearer "))
        .map(|s| s.trim().to_string())
}

fn require_auth(state: &AppState, headers: &HeaderMap) -> Result<String, Response> {
    let token = extract_bearer(headers);
    state
        .auth
        .verify_access_token(token.as_deref())
        .ok_or_else(|| err_response(401, "Unauthorized: invalid or missing Bearer token"))
}

async fn get_pair_page(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<AppState>,
) -> Response {
    if let Err(e) = require_loopback(addr) {
        return e;
    }
    let detailed = discover_detailed_endpoints(state.port, state.public_url.as_deref());
    let payload = QrPairingPayload {
        v: 1,
        host_name: state.bus.host_name().to_string(),
        endpoints: detailed.iter().map(|e| e.url.clone()).collect(),
        pair_token: state.auth.pair_token(),
    };
    let devices = state.auth.list_devices();
    let active_clients = state.bus.active_client_count().await;
    let agent_names = state.bus.agent_names().await;
    Html(render_pairing_page_html(
        &payload,
        &detailed,
        &devices,
        active_clients,
        &agent_names,
    ))
    .into_response()
}

async fn post_rotate_pair(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<AppState>,
) -> Response {
    if let Err(e) = require_loopback(addr) {
        return e;
    }
    state.auth.rotate_pair_token();
    let payload = QrPairingPayload {
        v: 1,
        host_name: state.bus.host_name().to_string(),
        endpoints: discover_endpoints(state.port, state.public_url.as_deref()),
        pair_token: state.auth.pair_token(),
    };
    Json(json!({ "ok": true, "pairingUri": encode_pairing_uri(&payload) })).into_response()
}

async fn delete_device(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<AppState>,
    Path(device_id): Path<String>,
) -> Response {
    if let Err(e) = require_loopback(addr) {
        return e;
    }
    let removed = state.auth.revoke_device(&device_id);
    if removed {
        state.bus.disconnect_device(&device_id).await;
    }
    Json(json!({ "removed": removed })).into_response()
}

async fn get_health(State(state): State<AppState>) -> Response {
    let agents = state.bus.agent_ids().await;
    Json(json!({
        "ok": true,
        "runtime": "rust",
        "hostName": state.bus.host_name(),
        "protocolVersion": 1,
        "agents": agents,
    }))
    .into_response()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PairBody {
    pair_token: Option<String>,
    device_name: Option<String>,
}

async fn post_pair(State(state): State<AppState>, Json(body): Json<PairBody>) -> Response {
    let pair_token = body.pair_token.unwrap_or_default();
    let device_name = body.device_name.unwrap_or_else(|| "Android".into());
    match state.auth.pair_with_token(&pair_token, &device_name) {
        Some((device_id, token)) => Json(json!({
            "deviceId": device_id,
            "token": token,
            "hostName": state.bus.host_name(),
            "endpoints": discover_endpoints(state.port, state.public_url.as_deref()),
        }))
        .into_response(),
        None => err_response(401, "Invalid or expired QR pairing token"),
    }
}

async fn get_snapshot(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state.bus.build_snapshot().await {
        Ok(snap) => Json(snap).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

#[derive(Deserialize)]
struct HostDirsQuery {
    path: Option<String>,
}

async fn get_host_dirs(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<HostDirsQuery>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    let raw_path = query.path.unwrap_or_default().trim().to_string();
    let result = tokio::task::spawn_blocking(move || list_host_directories(&raw_path)).await;
    match result {
        Ok(Ok(payload)) => Json(payload).into_response(),
        Ok(Err(msg)) => err_response(400, msg),
        Err(e) => err_response(500, e.to_string()),
    }
}

fn list_host_directories(raw_path: &str) -> Result<Value, String> {
    if raw_path.is_empty() {
        let mut dirs = Vec::new();
        if cfg!(windows) {
            for letter in b'C'..=b'Z' {
                let drive = format!("{}:\\", letter as char);
                if std::path::Path::new(&drive).exists() {
                    dirs.push(json!({ "name": drive, "path": drive }));
                }
            }
        } else {
            dirs.push(json!({ "name": "/", "path": "/" }));
        }
        return Ok(json!({
            "currentPath": "",
            "parentPath": Value::Null,
            "dirs": dirs,
        }));
    }

    let p = std::path::PathBuf::from(raw_path);
    if !p.exists() || !p.is_dir() {
        return Err(format!("目录不存在: {raw_path}"));
    }

    let mut dirs: Vec<(String, String)> = Vec::new();
    let entries = std::fs::read_dir(&p).map_err(|e| format!("无法读取目录: {e}"))?;
    for entry in entries.flatten() {
        let ep = entry.path();
        if ep.is_dir() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with('$') || name == "System Volume Information" {
                continue;
            }
            dirs.push((name, ep.to_string_lossy().to_string()));
        }
    }
    dirs.sort_by(|a, b| a.0.to_lowercase().cmp(&b.0.to_lowercase()));
    dirs.truncate(200);

    let parent = p
        .parent()
        .map(|pp| pp.to_string_lossy().to_string())
        .filter(|s| !s.is_empty() && s != raw_path);

    let dir_items: Vec<Value> = dirs
        .into_iter()
        .map(|(name, path)| json!({ "name": name, "path": path }))
        .collect();

    Ok(json!({
        "currentPath": p.to_string_lossy().to_string(),
        "parentPath": parent,
        "dirs": dir_items,
    }))
}

async fn get_host_agents(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    let agents = crate::launcher::list_host_agents(&state.bus).await;
    Json(json!({ "agents": agents })).into_response()
}

async fn post_launch_host_agent(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(agent_id): Path<String>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match crate::launcher::launch_host_agent(&state.bus, &agent_id).await {
        Ok(msg) => Json(json!({ "launched": true, "message": msg })).into_response(),
        Err((code, msg)) => err_response(code, msg),
    }
}

async fn post_voice_transcribe(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<VoiceTranscribeRequest>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state.voice.transcribe(body).await {
        Ok(res) => Json(res).into_response(),
        Err((code, msg)) => err_response(code, msg),
    }
}

async fn post_create_workspace(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(agent_id): Path<String>,
    Json(body): Json<Value>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state.bus.call_rpc(&agent_id, "createWorkspace", body).await {
        Ok(ws) => (StatusCode::CREATED, Json(json!({ "workspace": ws }))).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn delete_workspace(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, workspace_id)): Path<(String, String)>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state
        .bus
        .call_rpc(
            &agent_id,
            "deleteWorkspace",
            json!({ "workspaceId": workspace_id }),
        )
        .await
    {
        Ok(_) => Json(json!({ "deleted": true })).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn post_create_session(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(agent_id): Path<String>,
    Json(body): Json<Value>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state.bus.call_rpc(&agent_id, "createSession", body).await {
        Ok(session) => (StatusCode::CREATED, Json(json!({ "session": session }))).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn delete_session(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, session_id)): Path<(String, String)>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state
        .bus
        .call_rpc(&agent_id, "deleteSession", json!({ "sessionId": session_id }))
        .await
    {
        Ok(_) => Json(json!({ "deleted": true })).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

#[derive(Deserialize)]
struct PatchSessionBody {
    title: Option<String>,
    pinned: Option<bool>,
}

async fn patch_session(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, session_id)): Path<(String, String)>,
    Json(body): Json<PatchSessionBody>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    let mut out = serde_json::Map::new();
    if let Some(title) = body.title {
        match state
            .bus
            .call_rpc(
                &agent_id,
                "renameSession",
                json!({ "sessionId": session_id, "title": title }),
            )
            .await
        {
            Ok(v) => {
                if let Some(t) = v.get("title") {
                    out.insert("title".into(), t.clone());
                }
            }
            Err((c, m)) => return err_response(c, m),
        }
    }
    if let Some(pinned) = body.pinned {
        match state
            .bus
            .call_rpc(
                &agent_id,
                "setPinSession",
                json!({ "sessionId": session_id, "pinned": pinned }),
            )
            .await
        {
            Ok(_) => {
                out.insert("pinned".into(), json!(pinned));
            }
            Err((c, m)) => return err_response(c, m),
        }
    }
    Json(Value::Object(out)).into_response()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PageQuery {
    before_seq: Option<i64>,
    limit: Option<usize>,
}

async fn get_messages_page(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, session_id)): Path<(String, String)>,
    Query(query): Query<PageQuery>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    let limit = query.limit.unwrap_or(25).clamp(1, 100);
    match state
        .bus
        .call_rpc(
            &agent_id,
            "getMessagesPage",
            json!({
                "sessionId": session_id,
                "beforeSeq": query.before_seq,
                "limit": limit,
            }),
        )
        .await
    {
        Ok(page) => Json(page).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn get_message_detail(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, session_id, seq)): Path<(String, String, i64)>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state
        .bus
        .call_rpc(
            &agent_id,
            "getMessageDetail",
            json!({ "sessionId": session_id, "seq": seq }),
        )
        .await
    {
        Ok(Value::Null) => err_response(404, "Message not found"),
        Ok(msg) => Json(json!({ "message": msg })).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn post_send_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, session_id)): Path<(String, String)>,
    Json(mut body): Json<Value>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    if let Some(obj) = body.as_object_mut() {
        obj.insert("sessionId".into(), json!(session_id));
    }
    match state.bus.call_rpc(&agent_id, "sendMessage", body).await {
        Ok(ack) => Json(ack).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn post_cancel_session(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, session_id)): Path<(String, String)>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state
        .bus
        .call_rpc(&agent_id, "cancelSession", json!({ "sessionId": session_id }))
        .await
    {
        Ok(_) => Json(json!({ "cancelled": true })).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn get_models(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(agent_id): Path<String>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state.bus.call_rpc(&agent_id, "getModelCatalog", json!({})).await {
        Ok(cat) => Json(cat).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn post_select_model(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, session_id)): Path<(String, String)>,
    Json(mut body): Json<Value>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    if let Some(obj) = body.as_object_mut() {
        obj.insert("sessionId".into(), json!(session_id));
    }
    match state.bus.call_rpc(&agent_id, "selectModel", body).await {
        Ok(v) => Json(v).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

async fn post_approval(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((agent_id, request_id)): Path<(String, String)>,
    Json(mut body): Json<Value>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    if let Some(obj) = body.as_object_mut() {
        obj.insert("requestId".into(), json!(request_id));
    }
    match state.bus.call_rpc(&agent_id, "respondApproval", body).await {
        Ok(resolved) => Json(json!({ "resolved": resolved })).into_response(),
        Err((c, m)) => err_response(c, m),
    }
}

#[derive(Deserialize)]
struct WsTokenQuery {
    token: Option<String>,
}

async fn ws_mobile_stream(
    ws: WebSocketUpgrade,
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<WsTokenQuery>,
) -> Response {
    let token = query.token.or_else(|| extract_bearer(&headers));
    let Some(device_id) = state.auth.verify_access_token(token.as_deref()) else {
        return err_response(401, "Unauthorized WebSocket");
    };
    ws.on_upgrade(move |socket| handle_mobile_ws(socket, state, device_id))
}

async fn handle_mobile_ws(socket: WebSocket, state: AppState, device_id: String) {
    let (mut sink, mut stream) = socket.split();
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();

    let client_id = state.bus.register_client(device_id, tx.clone()).await;

    let writer = tokio::spawn(async move {
        while let Some(text) = rx.recv().await {
            if sink.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
    });

    // Send hello (with fresh host endpoints so paired clients auto-learn new LAN/Tailscale IPs) + snapshot
    let endpoints = discover_endpoints(state.port, state.public_url.as_deref());
    let _ = tx.send(
        json!({
            "type": "hello",
            "hostName": state.bus.host_name(),
            "protocolVersion": 1,
            "endpoints": endpoints,
        })
        .to_string(),
    );
    if let Ok(snap) = state.bus.build_snapshot().await {
        let _ = tx.send(json!({ "type": "snapshot", "snapshot": snap }).to_string());
    }

    while let Some(Ok(msg)) = stream.next().await {
        if let Message::Text(text) = msg {
            if let Ok(cmd) = serde_json::from_str::<HubClientCommand>(text.as_str()) {
                match cmd {
                    HubClientCommand::Ping { ts } => {
                        let _ = tx.send(json!({ "type": "pong", "ts": ts }).to_string());
                    }
                    HubClientCommand::SessionSubscribe {
                        agent_id,
                        session_id,
                    } => {
                        state
                            .bus
                            .subscribe_client(&client_id, &agent_id, &session_id)
                            .await;
                    }
                    HubClientCommand::SessionUnsubscribe {
                        agent_id,
                        session_id,
                    } => {
                        state
                            .bus
                            .unsubscribe_client(&client_id, &agent_id, &session_id)
                            .await;
                    }
                }
            }
        }
    }

    state.bus.unregister_client(&client_id).await;
    writer.abort();
}

/// Loopback-only WebSocket endpoint where native desktop Agent plugins
/// (DeepSeek Harness Cordis plugin, future Antigravity/Codex adapters) attach.
async fn ws_adapter_bridge(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    ws: WebSocketUpgrade,
    State(state): State<AppState>,
) -> Response {
    if let Err(e) = require_loopback(addr) {
        return e;
    }
    ws.on_upgrade(move |socket| handle_adapter_ws(socket, state))
}

async fn handle_adapter_ws(socket: WebSocket, state: AppState) {
    let (mut sink, mut stream) = socket.split();
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();

    let writer = tokio::spawn(async move {
        while let Some(text) = rx.recv().await {
            if sink.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
    });

    let mut registered_agent_id: Option<String> = None;

    while let Some(Ok(msg)) = stream.next().await {
        if let Message::Text(text) = msg {
            if let Ok(frame) = serde_json::from_str::<AdapterToHubFrame>(text.as_str()) {
                match frame {
                    AdapterToHubFrame::Register { descriptor } => {
                        let id = state.bus.register_adapter(descriptor, tx.clone()).await;
                        registered_agent_id = Some(id);
                    }
                    other => {
                        if let Some(ref aid) = registered_agent_id {
                            state.bus.handle_adapter_frame(aid, other).await;
                        }
                    }
                }
            }
        }
    }

    if let Some(aid) = registered_agent_id {
        state.bus.unregister_adapter(&aid).await;
    }
    writer.abort();
}
