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
use tokio::sync::{mpsc, RwLock};
use tower_http::cors::CorsLayer;

use crate::adapter_bus::HubBus;
use crate::auth::PairingAuthStore;
mod rtc;
use crate::e2ee::{
    aead_open, aead_seal, derive_pair_keys, derive_rpc_req_key, derive_rpc_resp_key,
    derive_ws_auth_key, derive_ws_session_keys, ephemeral_x25519_exchange, open_ws_frame,
    seal_ws_frame, sign_ws_server_hs_v2, verify_ws_auth_v2, ReplayGuard,
};
use crate::network::{discover_detailed_endpoints, discover_endpoints};
use crate::pairing::{encode_pairing_uri, render_pairing_page_html, render_terminal_qr};
use crate::tunnel::{TunnelConfig, TunnelController};
use crate::voice::{
    load_voice_asr_config, load_voice_polish_config, save_voice_asr_config,
    save_voice_polish_config, voice_asr_info_json, voice_polish_public_json, VoiceAsrConfig,
    VoiceAsrService, VoicePolishConfig, VoiceTranscribeRequest,
};

#[derive(Clone)]
pub struct AppState {
    pub bus: Arc<HubBus>,
    pub auth: Arc<PairingAuthStore>,
    pub voice: Arc<VoiceAsrService>,
    pub replay: Arc<ReplayGuard>,
    pub tunnel: Arc<TunnelController>,
    pub port: u16,
    pub public_url: Arc<RwLock<Option<String>>>,
}

pub struct HubConfig {
    pub host: String,
    pub port: u16,
    pub public_url: Option<String>,
    pub auth_store_path: Option<PathBuf>,
    pub tunnel_config_path: Option<PathBuf>,
    pub tunnel_subdomain: Option<String>,
    pub disable_tunnel: bool,
    pub host_name: Option<String>,
}

impl Default for HubConfig {
    fn default() -> Self {
        Self {
            host: "0.0.0.0".into(),
            port: 19527,
            public_url: None,
            auth_store_path: None,
            tunnel_config_path: None,
            tunnel_subdomain: None,
            disable_tunnel: false,
            host_name: None,
        }
    }
}

pub struct RunningHub {
    pub addr: SocketAddr,
    pub tunnel_addr: SocketAddr,
    pub state: AppState,
    shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
    tunnel_shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
    join_handle: tokio::task::JoinHandle<()>,
    tunnel_join_handle: tokio::task::JoinHandle<()>,
}

impl RunningHub {
    pub fn bus(&self) -> Arc<HubBus> {
        Arc::clone(&self.state.bus)
    }

    pub fn pairing_payload(&self) -> QrPairingPayload {
        let pub_url = self
            .state
            .public_url
            .try_read()
            .ok()
            .and_then(|g| g.clone());
        QrPairingPayload {
            v: 1,
            host_name: self.state.bus.host_name().to_string(),
            endpoints: discover_endpoints(self.addr.port(), pub_url.as_deref()),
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
        for id in ["codex", "dot", "antigravity", "antigravity-cli", "deepseek-harness"].into_iter().chain(crate::cli::ADDED) {
            self.state.bus.connections.stop(id).await;
        }
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        if let Some(tx) = self.tunnel_shutdown_tx.take() {
            let _ = tx.send(());
        }
        let _ = self.join_handle.await;
        let _ = self.tunnel_join_handle.await;
    }
}

pub async fn start_hub(config: HubConfig) -> std::io::Result<RunningHub> {
    let bind_addr = format!("{}:{}", config.host, config.port);
    let listener = TcpListener::bind(&bind_addr).await?;
    let addr = listener.local_addr()?;

    // Dedicated loopback-only E2EE listener for external SSH reverse tunnels (physical port isolation)
    let preferred_tunnel_port = if config.port == 0 {
        0
    } else {
        addr.port().saturating_add(1)
    };
    let tunnel_listener = match TcpListener::bind(format!("127.0.0.1:{preferred_tunnel_port}")).await {
        Ok(l) => l,
        Err(_) => TcpListener::bind("127.0.0.1:0").await?,
    };
    let tunnel_addr = tunnel_listener.local_addr()?;

    let host_name = config.host_name.unwrap_or_else(|| {
        hostname::get()
            .ok()
            .and_then(|s| s.into_string().ok())
            .unwrap_or_else(|| "PC".to_string())
    });

    let tunnel = Arc::new(TunnelController::new(
        config.tunnel_config_path,
        addr.port(),
        tunnel_addr.port(),
        config.public_url.clone(),
        config.tunnel_subdomain,
        config.disable_tunnel,
    ));

    let state = AppState {
        bus: HubBus::with_connections(host_name, crate::connections::Connections::load(
            config.auth_store_path.as_ref().map(|p| p.with_file_name("agent-connections.json")),
            addr.port(),
        )?),
        auth: Arc::new(PairingAuthStore::new(config.auth_store_path)),
        voice: Arc::new(VoiceAsrService::new()),
        replay: Arc::new(ReplayGuard::new()),
        tunnel,
        port: addr.port(),
        public_url: Arc::new(RwLock::new(config.public_url)),
    };

    let router = build_router(state.clone());
    let tunnel_router = build_public_tunnel_router(state.clone());
    let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();
    let (tunnel_shutdown_tx, tunnel_shutdown_rx) = tokio::sync::oneshot::channel::<()>();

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

    let tunnel_join_handle = tokio::spawn(async move {
        let _ = axum::serve(
            tunnel_listener,
            tunnel_router.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .with_graceful_shutdown(async move {
            let _ = tunnel_shutdown_rx.await;
        })
        .await;
    });

    Ok(RunningHub {
        addr,
        tunnel_addr,
        state,
        shutdown_tx: Some(shutdown_tx),
        tunnel_shutdown_tx: Some(tunnel_shutdown_tx),
        join_handle,
        tunnel_join_handle,
    })
}

/// Strictly isolated router mounted ONLY on the dedicated loopback tunnel port (`127.0.0.1:19528`).
/// Management routes (`/pair`, `/api/v1/local/*`, `/ws/v1/adapter`) and all plaintext APIs
/// physically DO NOT EXIST on this listener, making header-spoofing bypass impossible.
fn build_public_tunnel_router(state: AppState) -> Router {
    Router::new()
        .route("/api/v1/health", get(get_public_health))
        .route("/api/v1/e2ee/pair", post(post_e2ee_pair))
        .route(
            "/api/v1/e2ee/rpc",
            post(post_e2ee_rpc).layer(DefaultBodyLimit::max(24 * 1024 * 1024)),
        )
        .route("/ws/v1/stream", get(ws_mobile_stream_e2ee_only))
        .layer(CorsLayer::permissive())
        .with_state(state)
}

fn build_router(state: AppState) -> Router {
    Router::new()
        .route("/", get(get_pair_page))
        .route("/pair", get(get_pair_page))
        .route("/api/v1/local/pair-uri", get(get_local_pair_uri))
        .route("/api/v1/local/update-status", get(get_local_update_status))
        .route("/api/v1/local/rotate-pair", post(post_rotate_pair))
        .route("/api/v1/local/devices/{device_id}", delete(delete_device))
        .route("/api/v1/health", get(get_health))
        .route("/api/v1/pair", post(post_pair))
        .route("/api/v1/e2ee/pair", post(post_e2ee_pair))
        .route(
            "/api/v1/e2ee/rpc",
            post(post_e2ee_rpc).layer(DefaultBodyLimit::max(24 * 1024 * 1024)),
        )
        .route("/api/v1/snapshot", get(get_snapshot))
        .route("/api/v1/host/dirs", get(get_host_dirs))
        .route("/api/v1/host/agents", get(get_host_agents))
        .route("/api/v1/host/agents/{agent_id}/launch", post(post_launch_host_agent))
        .route("/api/v1/host/tunnel", get(get_host_tunnel).post(post_host_tunnel))
        .route("/api/v1/host/voice-asr", get(get_voice_asr).post(post_voice_asr))
        .route("/api/v1/host/voice-polish", get(get_voice_polish).post(post_voice_polish))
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

fn is_private_or_local_host(host_header: &str) -> bool {
    let raw = host_header.trim().to_ascii_lowercase();
    let host = if raw.starts_with('[') {
        raw.split(']').next().unwrap_or("").trim_start_matches('[')
    } else {
        raw.split(':').next().unwrap_or("")
    };
    if host.is_empty() || host == "localhost" || host == "127.0.0.1" || host == "::1" {
        return true;
    }
    if let Ok(ip) = host.parse::<std::net::Ipv4Addr>() {
        let o = ip.octets();
        return o[0] == 127
            || o[0] == 10
            || (o[0] == 192 && o[1] == 168)
            || (o[0] == 172 && (16..=31).contains(&o[1]))
            || (o[0] == 100 && (64..=127).contains(&o[1]));
    }
    false
}

fn is_strict_loopback_host(host_header: &str) -> bool {
    let raw = host_header.trim().to_ascii_lowercase();
    let host = if raw.starts_with('[') {
        raw.split(']').next().unwrap_or("").trim_start_matches('[')
    } else {
        raw.split(':').next().unwrap_or("")
    };
    host.is_empty() || host == "localhost" || host == "127.0.0.1" || host == "::1"
}

/// Detect whether a request arrived via an external reverse-proxy / SSH tunnel
/// (even though the local TCP peer address is 127.0.0.1).
fn is_proxied_request(headers: &HeaderMap) -> bool {
    for h in [
        "x-forwarded-for",
        "x-forwarded-host",
        "x-forwarded-proto",
        "x-real-ip",
        "forwarded",
        "cf-connecting-ip",
        "via",
    ] {
        if headers.contains_key(h) {
            return true;
        }
    }
    if let Some(host_val) = headers.get(header::HOST).and_then(|v| v.to_str().ok()) {
        if !is_private_or_local_host(host_val) {
            return true;
        }
    }
    false
}

fn require_loopback_direct(addr: SocketAddr, headers: &HeaderMap) -> Result<(), Response> {
    if !addr.ip().is_loopback() || is_proxied_request(headers) {
        return Err(err_response(
            403,
            "This endpoint is only accessible directly from localhost on the host PC",
        ));
    }
    if let Some(host_val) = headers.get(header::HOST).and_then(|v| v.to_str().ok()) {
        if !is_strict_loopback_host(host_val) {
            return Err(err_response(
                403,
                "This endpoint is only accessible directly from localhost on the host PC",
            ));
        }
    }
    Ok(())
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
    if is_proxied_request(headers) {
        return Err(err_response(
            403,
            "Plaintext API is disabled over public tunnels; upgrade client to E2EE",
        ));
    }
    let token = extract_bearer(headers);
    state
        .auth
        .verify_access_token(token.as_deref())
        .ok_or_else(|| err_response(401, "Unauthorized: invalid or missing Bearer token"))
}

async fn get_pair_page(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if let Err(e) = require_loopback_direct(addr, &headers) {
        return e;
    }
    let pub_url = state.public_url.read().await.clone();
    let detailed = discover_detailed_endpoints(state.port, pub_url.as_deref());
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

async fn get_local_update_status(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if let Err(e) = require_loopback_direct(addr, &headers) {
        return e;
    }
    Json(json!({
        "version": crate::HUB_VERSION,
        "pid": std::process::id(),
        "idle": state.bus.idle_for_update().await,
    })).into_response()
}

async fn get_local_pair_uri(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if let Err(e) = require_loopback_direct(addr, &headers) {
        return e;
    }
    let pub_url = state.public_url.read().await.clone();
    let endpoints = discover_endpoints(state.port, pub_url.as_deref());
    let payload = QrPairingPayload {
        v: 1,
        host_name: state.bus.host_name().to_string(),
        endpoints: endpoints.clone(),
        pair_token: state.auth.pair_token(),
    };
    Json(json!({
        "ok": true,
        "hostName": payload.host_name,
        "endpoints": endpoints,
        "pairingUri": encode_pairing_uri(&payload),
    }))
    .into_response()
}

async fn post_rotate_pair(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if let Err(e) = require_loopback_direct(addr, &headers) {
        return e;
    }
    state.auth.rotate_pair_token();
    let pub_url = state.public_url.read().await.clone();
    let payload = QrPairingPayload {
        v: 1,
        host_name: state.bus.host_name().to_string(),
        endpoints: discover_endpoints(state.port, pub_url.as_deref()),
        pair_token: state.auth.pair_token(),
    };
    Json(json!({ "ok": true, "pairingUri": encode_pairing_uri(&payload) })).into_response()
}

async fn delete_device(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(device_id): Path<String>,
) -> Response {
    if let Err(e) = require_loopback_direct(addr, &headers) {
        return e;
    }
    let removed = state.auth.revoke_device(&device_id);
    if removed {
        state.bus.disconnect_device(&device_id).await;
    }
    Json(json!({ "removed": removed })).into_response()
}

async fn get_public_health() -> Response {
    Json(json!({
        "ok": true,
        "runtime": "rust",
        "protocolVersion": 2,
        "e2ee": "v2",
    }))
    .into_response()
}

async fn get_health(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if is_proxied_request(&headers) {
        return get_public_health().await;
    }
    let agents = state.bus.agent_ids().await;
    let public_url = state.public_url.read().await.clone();
    Json(json!({
        "ok": true,
        "runtime": "rust",
        "hostName": state.bus.host_name(),
        "hubVersion": crate::HUB_VERSION,
        "protocolVersion": 2,
        "e2ee": "v2",
        "agents": agents,
        "publicUrl": public_url,
    }))
    .into_response()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PairBody {
    pair_token: Option<String>,
    device_name: Option<String>,
}

async fn post_pair(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<PairBody>,
) -> Response {
    if is_proxied_request(&headers) {
        return err_response(
            403,
            "Plaintext pairing is disabled over public tunnels; use /api/v1/e2ee/pair",
        );
    }
    let pair_token = body.pair_token.unwrap_or_default();
    let device_name = body.device_name.unwrap_or_else(|| "Android".into());
    let pub_url = state.public_url.read().await.clone();
    match state.auth.pair_with_token(&pair_token, &device_name) {
        Some((device_id, token)) => Json(json!({
            "deviceId": device_id,
            "token": token,
            "hostName": state.bus.host_name(),
            "endpoints": discover_endpoints(state.port, pub_url.as_deref()),
            "relaySecret": state.auth.relay_secret(),
        }))
        .into_response(),
        None => err_response(401, "Invalid or expired QR pairing token"),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct E2eePairInner {
    pair_token: String,
    device_name: Option<String>,
    ts: i64,
    nonce: String,
}

async fn post_e2ee_pair(State(state): State<AppState>, body: String) -> Response {
    let current_pair_token = state.auth.pair_token();
    let (k_req, k_resp) = derive_pair_keys(&current_pair_token);
    let Some(plain) = aead_open(&k_req, b"ab2:pair:req", &body) else {
        return err_response(401, "Invalid or expired QR pairing token");
    };
    let Ok(inner) = serde_json::from_slice::<E2eePairInner>(&plain) else {
        return err_response(400, "Invalid encrypted pairing payload");
    };
    if !state.replay.check_and_record("pair", inner.ts, &inner.nonce) {
        return err_response(401, "Expired or replayed pairing request");
    }
    let device_name = inner.device_name.unwrap_or_else(|| "Android".into());
    let pub_url = state.public_url.read().await.clone();
    match state.auth.pair_with_token(&inner.pair_token, &device_name) {
        Some((device_id, token)) => {
            let resp_json = json!({
                "deviceId": device_id,
                "token": token,
                "hostName": state.bus.host_name(),
                "endpoints": discover_endpoints(state.port, pub_url.as_deref()),
                "relaySecret": state.auth.relay_secret(),
            });
            let encoded = serde_json::to_vec(&resp_json).unwrap_or_default();
            let resp_aad = format!("ab2:pair:resp:{}", inner.nonce);
            let cipher = aead_seal(&k_resp, resp_aad.as_bytes(), &encoded);
            (
                StatusCode::OK,
                [(header::CONTENT_TYPE, "text/plain; charset=utf-8")],
                cipher,
            )
                .into_response()
        }
        None => err_response(401, "Invalid or expired QR pairing token"),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct E2eeRpcInner {
    method: String,
    path: String,
    #[serde(default)]
    body: Option<Value>,
    ts: i64,
    nonce: String,
}

fn percent_decode_component(input: &str, plus_as_space: bool) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if plus_as_space && bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hex_str = std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or("");
            if let Ok(b) = u8::from_str_radix(hex_str, 16) {
                out.push(b);
                i += 3;
                continue;
            }
            out.push(bytes[i]);
            i += 1;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

fn parse_query_map(query: &str) -> std::collections::HashMap<String, String> {
    let mut map = std::collections::HashMap::new();
    for pair in query.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = match pair.split_once('=') {
            Some((k, v)) => (
                percent_decode_component(k, true),
                percent_decode_component(v, true),
            ),
            None => (percent_decode_component(pair, true), String::new()),
        };
        map.insert(k, v);
    }
    map
}

async fn dispatch_e2ee_inner(
    state: &AppState,
    method: &str,
    raw_path: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let (path_only, query_str) = raw_path.split_once('?').unwrap_or((raw_path, ""));
    let query = parse_query_map(query_str);
    let segs: Vec<String> = path_only
        .trim_start_matches('/')
        .split('/')
        .filter(|s| !s.is_empty())
        .map(|s| percent_decode_component(s, false))
        .collect();
    let seg_refs: Vec<&str> = segs.iter().map(String::as_str).collect();
    let method_upper = method.trim().to_ascii_uppercase();

    match (method_upper.as_str(), seg_refs.as_slice()) {
        ("GET", ["api", "v1", "rtc", "probe"]) => (200, json!({"ok":true})),
        ("GET", ["api", "v1", "snapshot"]) => match state.bus.build_snapshot().await {
            Ok(snap) => (200, serde_json::to_value(snap).unwrap_or(Value::Null)),
            Err((c, m)) => (c, json!({ "error": m })),
        },
        ("GET", ["api", "v1", "host", "dirs"]) => {
            let raw_p = query.get("path").cloned().unwrap_or_default().trim().to_string();
            match tokio::task::spawn_blocking(move || list_host_directories(&raw_p)).await {
                Ok(Ok(payload)) => (200, payload),
                Ok(Err(m)) => (400, json!({ "error": m })),
                Err(e) => (500, json!({ "error": e.to_string() })),
            }
        }
        ("GET", ["api", "v1", "host", "agents"]) => {
            let agents = crate::launcher::list_host_agents(&state.bus).await;
            (200, json!({ "agents": agents }))
        }
        ("POST", ["api", "v1", "host", "agents", id, "connection"]) => {
            match crate::connections::change(&state.bus, id, &body.unwrap_or_default()).await {
                Ok(value) => (200, value),
                Err((code, error)) => (code, json!({"error":error})),
            }
        }
        ("POST", ["api", "v1", "host", "agents", agent_id, "launch"]) => {
            match crate::launcher::launch_host_agent(&state.bus, agent_id).await {
                Ok(msg) => (200, json!({ "launched": true, "message": msg })),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("GET", ["api", "v1", "host", "tunnel"]) => {
            let live_url = state.public_url.read().await.clone();
            (200, state.tunnel.info_json(live_url).await)
        }
        ("POST", ["api", "v1", "host", "tunnel"]) => {
            let Some(val) = body else {
                return (400, json!({ "error": "Missing tunnel config body" }));
            };
            match serde_json::from_value::<TunnelConfig>(val) {
                Ok(cfg) => match state.tunnel.update_config(cfg).await {
                    Ok(_) => {
                        let live_url = state.public_url.read().await.clone();
                        (200, state.tunnel.info_json(live_url).await)
                    }
                    Err(e) => (400, json!({ "error": e })),
                },
                Err(e) => (400, json!({ "error": format!("Invalid tunnel config: {e}") })),
            }
        }
        ("GET", ["api", "v1", "host", "voice-asr"]) => {
            let cfg = load_voice_asr_config();
            (200, voice_asr_info_json(&cfg))
        }
        ("POST", ["api", "v1", "host", "voice-asr"]) => {
            let Some(val) = body else {
                return (400, json!({ "error": "Missing voice ASR config body" }));
            };
            match serde_json::from_value::<VoiceAsrConfig>(val) {
                Ok(cfg) => match save_voice_asr_config(cfg) {
                    Ok(saved) => {
                        if saved.provider == "local_sensevoice" {
                            state.voice.prewarm();
                        }
                        (200, voice_asr_info_json(&saved))
                    }
                    Err(e) => (400, json!({ "error": e })),
                },
                Err(e) => (400, json!({ "error": format!("Invalid voice ASR config: {e}") })),
            }
        }
        ("GET", ["api", "v1", "host", "voice-polish"]) => {
            let cfg = load_voice_polish_config();
            (200, voice_polish_public_json(&cfg))
        }
        ("POST", ["api", "v1", "host", "voice-polish"]) => {
            let Some(val) = body else {
                return (400, json!({ "error": "Missing voice polish config body" }));
            };
            match serde_json::from_value::<VoicePolishConfig>(val) {
                Ok(cfg) => match save_voice_polish_config(cfg) {
                    Ok(saved) => (200, voice_polish_public_json(&saved)),
                    Err(e) => (400, json!({ "error": e })),
                },
                Err(e) => (400, json!({ "error": format!("Invalid voice polish config: {e}") })),
            }
        }
        ("POST", ["api", "v1", "voice", "transcribe"]) => {
            let Some(val) = body else {
                return (400, json!({ "error": "Missing body" }));
            };
            match serde_json::from_value::<VoiceTranscribeRequest>(val) {
                Ok(req) => match state.voice.transcribe(req).await {
                    Ok(res) => (200, res),
                    Err((c, m)) => (c, json!({ "error": m })),
                },
                Err(e) => (400, json!({ "error": format!("Invalid voice request: {e}") })),
            }
        }
        ("POST", ["api", "v1", "agents", agent_id, "workspaces"]) => {
            match state
                .bus
                .call_rpc(agent_id, "createWorkspace", body.unwrap_or_else(|| json!({})))
                .await
            {
                Ok(ws) => (201, json!({ "workspace": ws })),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("DELETE", ["api", "v1", "agents", agent_id, "workspaces", workspace_id]) => {
            match state
                .bus
                .call_rpc(
                    agent_id,
                    "deleteWorkspace",
                    json!({ "workspaceId": workspace_id }),
                )
                .await
            {
                Ok(_) => (200, json!({ "deleted": true })),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("POST", ["api", "v1", "agents", agent_id, "sessions"]) => {
            match state
                .bus
                .call_rpc(agent_id, "createSession", body.unwrap_or_else(|| json!({})))
                .await
            {
                Ok(session) => (201, json!({ "session": session })),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("DELETE", ["api", "v1", "agents", agent_id, "sessions", session_id]) => {
            match state
                .bus
                .call_rpc(agent_id, "deleteSession", json!({ "sessionId": session_id }))
                .await
            {
                Ok(_) => (200, json!({ "deleted": true })),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("PATCH", ["api", "v1", "agents", agent_id, "sessions", session_id]) => {
            let parsed: PatchSessionBody = body
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or(PatchSessionBody {
                    title: None,
                    pinned: None,
                });
            let mut out = serde_json::Map::new();
            if let Some(title) = parsed.title {
                match state
                    .bus
                    .call_rpc(
                        agent_id,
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
                    Err((c, m)) => return (c, json!({ "error": m })),
                }
            }
            if let Some(pinned) = parsed.pinned {
                match state
                    .bus
                    .call_rpc(
                        agent_id,
                        "setPinSession",
                        json!({ "sessionId": session_id, "pinned": pinned }),
                    )
                    .await
                {
                    Ok(_) => {
                        out.insert("pinned".into(), json!(pinned));
                    }
                    Err((c, m)) => return (c, json!({ "error": m })),
                }
            }
            (200, Value::Object(out))
        }
        ("POST", ["api", "v1", "agents", agent_id, "sessions", session_id, "attachments"]) => {
            match crate::files::send(&state.bus, agent_id, session_id, body.unwrap_or_default()).await {
                Ok(ack) => (200, ack),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("GET", ["api", "v1", "agents", agent_id, "sessions", session_id, "attachments", id]) => {
            match crate::files::download(&state.bus, agent_id, session_id, id).await {
                Ok(file) => (200, file),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("GET", ["api", "v1", "agents", agent_id, "sessions", session_id, "messages"]) => {
            let limit = query
                .get("limit")
                .and_then(|s| s.parse::<usize>().ok())
                .unwrap_or(25)
                .clamp(1, 100);
            let before_seq = query.get("beforeSeq").and_then(|s| s.parse::<i64>().ok());
            match state
                .bus
                .call_rpc(
                    agent_id,
                    "getMessagesPage",
                    json!({
                        "sessionId": session_id,
                        "beforeSeq": before_seq,
                        "limit": limit,
                    }),
                )
                .await
            {
                Ok(mut page) => {
                    if let Some(messages) = page["messages"].as_array_mut() {
                        for msg in messages {
                            state.bus.files.decorate(agent_id, session_id, msg);
                        }
                    }
                    (200, page)
                }
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("POST", ["api", "v1", "agents", agent_id, "sessions", session_id, "messages"]) => {
            let mut payload = body.unwrap_or_else(|| json!({}));
            if let Some(obj) = payload.as_object_mut() {
                obj.insert("sessionId".into(), json!(session_id));
            }
            match state.bus.call_rpc(agent_id, "sendMessage", payload).await {
                Ok(ack) => (200, ack),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("GET", ["api", "v1", "agents", agent_id, "sessions", session_id, "messages", seq_str]) => {
            let Ok(seq) = seq_str.parse::<i64>() else {
                return (400, json!({ "error": "Invalid seq" }));
            };
            match state
                .bus
                .call_rpc(
                    agent_id,
                    "getMessageDetail",
                    json!({ "sessionId": session_id, "seq": seq }),
                )
                .await
            {
                Ok(Value::Null) => (404, json!({ "error": "Message not found" })),
                Ok(mut msg) => {
                    state.bus.files.decorate(agent_id, session_id, &mut msg);
                    (200, json!({ "message": msg }))
                }
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("POST", ["api", "v1", "agents", agent_id, "sessions", session_id, "cancel"]) => {
            match state
                .bus
                .call_rpc(agent_id, "cancelSession", json!({ "sessionId": session_id }))
                .await
            {
                Ok(_) => (200, json!({ "cancelled": true })),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        (verb @ ("GET" | "POST"), ["api", "v1", "agents", agent @ ("codex" | "antigravity"), "sessions", id, "side-chats"]) => {
            let op = if verb == "POST" { "createSideChat" } else { "listSideChats" };
            match state.bus.call_rpc(agent, op, json!({ "sessionId": id })).await {
                Ok(v) => (200, v),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("GET", ["api", "v1", "agents", agent_id, "session-options"]) => {
            let params = json!({ "sessionId": query.get("sessionId") });
            match state.bus.call_rpc(agent_id, "getSessionOptions", params).await {
                Ok(v) => (200, v),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("POST", ["api", "v1", "agents", agent_id, "sessions", session_id, "permission"]) => {
            let payload = body.unwrap_or_default();
            let Some(preset) = payload["preset"].as_str().filter(|s| !s.is_empty()) else {
                return (400, json!({ "error": "缺少权限预设" }));
            };
            if payload["confirmed"] != true {
                return (400, json!({ "error": "请确认此对话的权限更改" }));
            }
            let params = json!({ "sessionId": session_id, "preset": preset });
            match state.bus.call_rpc(agent_id, "selectPermission", params).await {
                Ok(v) => (200, v),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("GET", ["api", "v1", "agents", agent_id, "models"]) => {
            match state.bus.call_rpc(agent_id, "getModelCatalog", json!({})).await {
                Ok(cat) => (200, cat),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("POST", ["api", "v1", "agents", agent_id, "sessions", session_id, "model"]) => {
            let mut payload = body.unwrap_or_else(|| json!({}));
            if let Some(obj) = payload.as_object_mut() {
                obj.insert("sessionId".into(), json!(session_id));
            }
            match state.bus.call_rpc(agent_id, "selectModel", payload).await {
                Ok(v) => (200, v),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        ("POST", ["api", "v1", "agents", agent_id, "approvals", request_id]) => {
            let mut payload = body.unwrap_or_else(|| json!({}));
            if let Some(obj) = payload.as_object_mut() {
                obj.insert("requestId".into(), json!(request_id));
            }
            match state.bus.call_rpc(agent_id, "respondApproval", payload).await {
                Ok(resolved) => (200, json!({ "resolved": resolved })),
                Err((c, m)) => (c, json!({ "error": m })),
            }
        }
        _ => (404, json!({ "error": format!("Unknown RPC route: {method_upper} {path_only}") })),
    }
}

async fn post_e2ee_rpc(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: String,
) -> Response {
    let Some(kid) = headers
        .get("x-ab-key-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    else {
        return err_response(401, "Missing E2EE key identifier");
    };
    let Some(client_epk) = headers
        .get("x-ab-epk")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    else {
        return err_response(401, "Missing ephemeral X25519 key");
    };
    let (server_epk, cipher) = match encrypted_rpc(&state, kid, client_epk, &body).await {
        Ok(reply) => reply,
        Err((status, reason)) => return err_response(status, reason),
    };
    (
        StatusCode::OK,
        [
            (header::CONTENT_TYPE, "text/plain; charset=utf-8".to_string()),
            (header::HeaderName::from_static("x-ab-epk"), server_epk),
        ],
        cipher,
    ).into_response()
}

async fn encrypted_rpc(
    state: &AppState,
    kid: &str,
    client_epk: &str,
    body: &str,
) -> Result<(String, String), (u16, &'static str)> {
    let (_, master_key) = state.auth.resolve_e2ee_device(kid)
        .ok_or((401, "Unknown or revoked E2EE device"))?;
    let k_req = derive_rpc_req_key(&master_key);
    let req_aad = format!("ab2:rpc:req:{kid}:{client_epk}");
    let plain = aead_open(&k_req, req_aad.as_bytes(), body)
        .ok_or((401, "E2EE v2 decryption or AAD/Poly1305 verification failed"))?;
    let inner = serde_json::from_slice::<E2eeRpcInner>(&plain)
        .map_err(|_| (400, "Invalid E2EE RPC payload"))?;
    if !state
        .replay
        .check_and_record(&format!("rpc:{kid}"), inner.ts, &inner.nonce)
    {
        return Err((401, "Expired or replayed E2EE RPC request"));
    }

    let Some((server_epk, dh_shared)) = ephemeral_x25519_exchange(client_epk) else {
        return Err((400, "Invalid client X25519 ephemeral key"));
    };

    let (status_code, resp_body) =
        dispatch_e2ee_inner(state, &inner.method, &inner.path, inner.body).await;
    let envelope = json!({
        "status": status_code,
        "body": resp_body,
    });
    let encoded = serde_json::to_vec(&envelope).unwrap_or_default();
    let k_resp = derive_rpc_resp_key(&dh_shared, &master_key, &inner.nonce);
    let resp_aad = format!("ab2:rpc:resp:{kid}:{}:{server_epk}", inner.nonce);
    let cipher = aead_seal(&k_resp, resp_aad.as_bytes(), &encoded);
    Ok((server_epk, cipher))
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

async fn get_host_tunnel(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    let live_url = state.public_url.read().await.clone();
    Json(state.tunnel.info_json(live_url).await).into_response()
}

async fn post_host_tunnel(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<TunnelConfig>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match state.tunnel.update_config(body).await {
        Ok(_) => {
            let live_url = state.public_url.read().await.clone();
            Json(state.tunnel.info_json(live_url).await).into_response()
        }
        Err(msg) => err_response(400, msg),
    }
}

async fn get_voice_asr(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    let cfg = load_voice_asr_config();
    Json(voice_asr_info_json(&cfg)).into_response()
}

async fn post_voice_asr(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<VoiceAsrConfig>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match save_voice_asr_config(body) {
        Ok(saved) => {
            if saved.provider == "local_sensevoice" {
                state.voice.prewarm();
            }
            Json(voice_asr_info_json(&saved)).into_response()
        }
        Err(msg) => err_response(400, msg),
    }
}

async fn get_voice_polish(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    let cfg = load_voice_polish_config();
    Json(voice_polish_public_json(&cfg)).into_response()
}

async fn post_voice_polish(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<VoicePolishConfig>,
) -> Response {
    if let Err(e) = require_auth(&state, &headers) {
        return e;
    }
    match save_voice_polish_config(body) {
        Ok(saved) => Json(voice_polish_public_json(&saved)).into_response(),
        Err(msg) => err_response(400, msg),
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
    e2ee: Option<String>,
    snapshot: Option<String>,
    kid: Option<String>,
    ts: Option<i64>,
    nonce: Option<String>,
    epk: Option<String>,
    sig: Option<String>,
}

struct E2eeWsSession {
    kid: String,
    k_c2s: [u8; 32],
    k_s2c: [u8; 32],
    handshake_frame: String,
    compress_snapshot: bool,
}

fn negotiate_e2ee_ws(
    state: &AppState,
    query: &WsTokenQuery,
) -> Result<(String, E2eeWsSession), Response> {
    let (Some(kid), Some(ts), Some(nonce), Some(client_epk), Some(sig)) = (
        query.kid.as_deref(),
        query.ts,
        query.nonce.as_deref(),
        query.epk.as_deref(),
        query.sig.as_deref(),
    ) else {
        return Err(err_response(401, "Missing E2EE v2 WebSocket auth parameters"));
    };
    let Some((device_id, master_key)) = state.auth.resolve_e2ee_device(kid) else {
        return Err(err_response(401, "Unknown or revoked E2EE device"));
    };
    if !state.replay.check_and_record(&format!("ws:{kid}"), ts, nonce) {
        return Err(err_response(401, "Expired or replayed E2EE WebSocket handshake"));
    }
    let ws_auth_key = derive_ws_auth_key(&master_key);
    if !verify_ws_auth_v2(&ws_auth_key, kid, ts, nonce, client_epk, sig) {
        return Err(err_response(401, "Invalid E2EE v2 WebSocket signature"));
    }
    let Some((server_epk, dh_shared)) = ephemeral_x25519_exchange(client_epk) else {
        return Err(err_response(400, "Invalid client X25519 ephemeral key"));
    };
    let (k_c2s, k_s2c) = derive_ws_session_keys(&dh_shared, &master_key, kid, ts, nonce);
    let server_sig = sign_ws_server_hs_v2(&ws_auth_key, kid, ts, nonce, client_epk, &server_epk);
    let handshake_frame = json!({
        "ab2_hs": 1,
        "spk": server_epk,
        "sig": server_sig,
    })
    .to_string();
    Ok((
        device_id,
        E2eeWsSession {
            kid: kid.to_string(),
            k_c2s,
            k_s2c,
            handshake_frame,
            compress_snapshot: query.snapshot.as_deref() == Some("zlib"),
        },
    ))
}

async fn ws_mobile_stream_e2ee_only(
    ws: WebSocketUpgrade,
    State(state): State<AppState>,
    Query(query): Query<WsTokenQuery>,
) -> Response {
    if query.e2ee.as_deref() != Some("2") {
        return err_response(403, "E2EE v2 WebSocket is mandatory on tunnel listener");
    }
    match negotiate_e2ee_ws(&state, &query) {
        Ok((device_id, session)) => {
            ws.on_upgrade(move |socket| handle_mobile_ws(socket, state, device_id, Some(session)))
        }
        Err(resp) => resp,
    }
}

async fn ws_mobile_stream(
    ws: WebSocketUpgrade,
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<WsTokenQuery>,
) -> Response {
    if query.e2ee.as_deref() == Some("2") {
        return match negotiate_e2ee_ws(&state, &query) {
            Ok((device_id, session)) => ws.on_upgrade(move |socket| {
                handle_mobile_ws(socket, state, device_id, Some(session))
            }),
            Err(resp) => resp,
        };
    }

    if is_proxied_request(&headers) {
        return err_response(403, "E2EE v2 WebSocket is required over public tunnels");
    }
    let token = query.token.or_else(|| extract_bearer(&headers));
    let Some(device_id) = state.auth.verify_access_token(token.as_deref()) else {
        return err_response(401, "Unauthorized WebSocket");
    };
    ws.on_upgrade(move |socket| handle_mobile_ws(socket, state, device_id, None))
}

// Only the initial list is eligible. Never share a compression context with
// hello (pairing material), approval prompts, messages, or other clients.
fn initial_snapshot_frame(snap: &bridge_protocol::HubSnapshot, compress: bool) -> String {
    use base64::{engine::general_purpose::STANDARD, Engine};

    let body = serde_json::to_string(snap).expect("serializable HubSnapshot");
    if compress
        && snap.pending_approvals.is_empty()
        && (4096..=8 * 1024 * 1024).contains(&body.len())
    {
        let packed = miniz_oxide::deflate::compress_to_vec_zlib(body.as_bytes(), 1);
        if packed.len() * 4 < body.len() * 3 {
            return json!({"type": "snapshot", "snapshotZlib": STANDARD.encode(packed)}).to_string();
        }
    }
    format!(r#"{{"type":"snapshot","snapshot":{body}}}"#)
}

async fn handle_mobile_ws(
    socket: WebSocket,
    state: AppState,
    device_id: String,
    e2ee_session: Option<E2eeWsSession>,
) {
    let (mut sink, mut stream) = socket.split();
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();

    let is_e2ee = e2ee_session.is_some();
    let compress_snapshot = e2ee_session.as_ref().is_some_and(|s| s.compress_snapshot);
    let reader_e2ee = e2ee_session.as_ref().map(|s| (s.kid.clone(), s.k_c2s));
    let writer_e2ee = e2ee_session.map(|s| (s.kid, s.k_s2c, s.handshake_frame));

    let writer = tokio::spawn(async move {
        let mut s2c_seq: u64 = 0;
        let mut crypto_state: Option<(String, [u8; 32])> = None;
        if let Some((kid, k_s2c, hs_frame)) = writer_e2ee {
            if sink.send(Message::Text(hs_frame.into())).await.is_err() {
                return;
            }
            crypto_state = Some((kid, k_s2c));
        }
        while let Some(text) = rx.recv().await {
            let outbound = match &crypto_state {
                Some((kid, k_s2c)) => {
                    s2c_seq += 1;
                    seal_ws_frame(k_s2c, "s2c", kid, s2c_seq, text.as_bytes())
                }
                None => text,
            };
            if sink.send(Message::Text(outbound.into())).await.is_err() {
                break;
            }
        }
    });

    let client_id = state.bus.register_client(device_id, tx.clone()).await;

    // Send hello (with fresh host endpoints + relaySecret so paired clients auto-learn wireless URLs) + snapshot
    let pub_url = state.public_url.read().await.clone();
    let endpoints = discover_endpoints(state.port, pub_url.as_deref());
    let _ = tx.send(
        json!({
            "type": "hello",
            "hostName": state.bus.host_name(),
            "protocolVersion": 2,
            "e2ee": is_e2ee,
            "rtcRpc": is_e2ee,
            "endpoints": endpoints,
            "relaySecret": state.auth.relay_secret(),
        })
        .to_string(),
    );
    // Send initial snapshot asynchronously so ping/pong and subscriptions never stall while snapshot builds
    let snap_bus = Arc::clone(&state.bus);
    let snap_tx = tx.clone();
    tokio::spawn(async move {
        if let Ok(snap) = snap_bus.build_snapshot().await {
            let frame = tokio::task::spawn_blocking(move || {
                initial_snapshot_frame(&snap, compress_snapshot)
            }).await;
            if let Ok(frame) = frame {
                let _ = snap_tx.send(frame);
            }
        }
    });

    let (voice_tx, mut voice_rx) = mpsc::unbounded_channel::<Value>();
    let voice_svc = Arc::clone(&state.voice);
    let tx_voice = tx.clone();
    let voice_worker = tokio::spawn(async move {
        while let Some(val) = voice_rx.recv().await {
            if let Some(reply) = voice_svc.handle_ws_frame(val).await {
                let _ = tx_voice.send(reply.to_string());
            }
        }
    });

    let mut direct = rtc::Signaling::default();
    let mut last_c2s_seq: u64 = 0;
    while let Some(Ok(msg)) = stream.next().await {
        if let Message::Text(text) = msg {
            let plain_str = match &reader_e2ee {
                Some((kid, k_c2s)) => {
                    let Some((seq, bytes)) =
                        open_ws_frame(k_c2s, "c2s", kid, last_c2s_seq, text.as_str())
                    else {
                        // Strict anti-downgrade & anti-replay: reject tampered/replayed/plaintext frames
                        continue;
                    };
                    last_c2s_seq = seq;
                    let Ok(s) = String::from_utf8(bytes) else {
                        continue;
                    };
                    s
                }
                None => text.to_string(),
            };
            if let Ok(cmd) = serde_json::from_str::<HubClientCommand>(plain_str.as_str()) {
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
            } else if let Ok(val) = serde_json::from_str::<Value>(plain_str.as_str()) {
                let kind = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                if kind.starts_with("voice.") {
                    let _ = voice_tx.send(val);
                } else if kind.starts_with("rtc.") {
                    if let Some((kid, _)) = &reader_e2ee {
                        direct.receive(&state, kid, &tx, val);
                    }
                }
            }
        }
    }

    drop(voice_tx);
    voice_worker.abort();
    state.bus.unregister_client(&client_id).await;
    writer.abort();
}

/// Loopback-only WebSocket endpoint where native desktop Agent plugins
/// (DeepSeek Harness Cordis plugin, future Antigravity/Codex adapters) attach.
async fn ws_adapter_bridge(
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    Query(query): Query<std::collections::HashMap<String,String>>,
    ws: WebSocketUpgrade,
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if let Err(e) = require_loopback_direct(addr, &headers) {
        return e;
    }
    let cli = query.get("cli").is_some_and(|v| v == "1");
    if cli && !state.bus.connections.accepts("deepseek-harness", Some(cli)) {
        return err_response(403, "DSH connection disabled");
    }
    ws.on_upgrade(move |socket| handle_adapter_ws(socket, state, cli))
}

async fn handle_adapter_ws(socket: WebSocket, state: AppState, cli: bool) {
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

    let mut mode = state.bus.connections.changes.subscribe();
    loop {
        let msg = tokio::select! {
            _ = mode.changed() => {
                if registered_agent_id.as_deref().is_some_and(|id| !state.bus.connections.accepts(id, Some(cli))) {break;}
                continue;
            }
            msg = stream.next() => match msg { Some(Ok(m)) => m, _ => break },
        };
        if let Message::Text(text) = msg {
            if let Ok(frame) = serde_json::from_str::<AdapterToHubFrame>(text.as_str()) {
                match frame {
                    AdapterToHubFrame::Register { descriptor } => {
                        let id = descriptor.id.clone();
                        if registered_agent_id.is_some() || !state.bus.attach(descriptor,tx.clone(),Some(cli)).await { break; }
                        registered_agent_id = Some(id);
                    }
                    other => {
                        if let Some(ref aid) = registered_agent_id {
                            if !state.bus.owns(aid, &tx).await { break; }
                            state.bus.handle_adapter_frame(aid, other).await;
                        }
                    }
                }
            }
        }
    }

    if let Some(aid) = registered_agent_id {
        state.bus.detach(&aid,Some(&tx)).await;
    }
    writer.abort();
}

#[cfg(test)]
mod snapshot_tests {
    use super::*;
    use base64::{engine::general_purpose::STANDARD, Engine};
    use bridge_protocol::{BridgeSessionSummary, HubSnapshot, PendingApproval};

    #[test]
    fn compressed_initial_list_is_lossless_and_opt_in() {
        let mut snap = HubSnapshot {
            host_name: "PC".into(),
            hub_version: Some("test".into()),
            features: Some(vec!["attachments".into()]),
            agents: vec![],
            workspaces: vec![],
            sessions: vec![],
            pending_approvals: vec![],
        };
        let frame = |s: &HubSnapshot, enabled| {
            serde_json::from_str::<Value>(&initial_snapshot_frame(s, enabled)).unwrap()
        };
        assert_eq!(frame(&snap, true), frame(&snap, false));
        snap.sessions = (0..315).map(|i| BridgeSessionSummary {
            id: i.to_string(),
            agent_id: "codex".into(),
            workspace_id: Some("work".into()),
            title: format!("实时对话 {i}"),
            cwd: None,
            updated_at: i,
            running: i == 1,
            blank: false,
            archived: false,
            pinned: i == 0,
            model: None,
        }).collect();
        let legacy = frame(&snap, false);
        assert_eq!(legacy, json!({"type":"snapshot", "snapshot":snap}));
        let encoded = frame(&snap, true);
        assert_eq!(encoded["type"], "snapshot");
        assert!(encoded.get("snapshot").is_none());
        assert!(encoded.to_string().len() < legacy.to_string().len() / 2);
        let bytes = STANDARD.decode(encoded["snapshotZlib"].as_str().unwrap()).unwrap();
        let raw = miniz_oxide::inflate::decompress_to_vec_zlib(&bytes).unwrap();
        assert_eq!(serde_json::from_slice::<HubSnapshot>(&raw).unwrap(), snap);

        snap.pending_approvals.push(PendingApproval {
            request_id: "one".into(),
            agent_id: "codex".into(),
            session_id: "1".into(),
            tool_name: "example".into(),
            call_id: None,
            reason: Some("confirm".into()),
            created_at: 1,
        });
        assert_eq!(frame(&snap, true), frame(&snap, false));
    }
}
