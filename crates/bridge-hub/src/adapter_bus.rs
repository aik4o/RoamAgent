use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use bridge_protocol::{
    AdapterToHubFrame, AgentDescriptor, BridgeSessionSummary, BridgeWorkspace, HubSnapshot,
    HubToAdapterFrame, PendingApproval,
};
use futures_util::future::join_all;
use serde_json::{json, Value};
use tokio::sync::{mpsc, oneshot, RwLock};
use uuid::Uuid;

pub struct AdapterConnection {
    pub descriptor: AgentDescriptor,
    pub tx: mpsc::UnboundedSender<String>,
}

pub struct MobileClientHandle {
    pub id: String,
    pub device_id: String,
    pub tx: mpsc::UnboundedSender<String>,
    pub subscriptions: HashSet<(String, String)>,
}

pub struct HubBus {
    pub connections: crate::connections::Connections,
    pub(crate) files: crate::files::FileIndex,
    host_name: String,
    adapters: RwLock<HashMap<String, AdapterConnection>>,
    pending_rpcs: RwLock<HashMap<String, oneshot::Sender<Result<Value, String>>>>,
    clients: RwLock<HashMap<String, MobileClientHandle>>,
    follow_counts: RwLock<HashMap<(String, String), usize>>,
    snapshot_serial: tokio::sync::Mutex<()>,
}

impl HubBus {
    pub fn new(host_name: String) -> Arc<Self> {
        Self::with_connections(host_name, Default::default())
    }

    pub(crate) fn with_connections(host_name: String, connections: crate::connections::Connections) -> Arc<Self> {
        Arc::new(Self {
            connections,
            host_name,
            files: Default::default(),
            adapters: RwLock::new(HashMap::new()),
            pending_rpcs: RwLock::new(HashMap::new()),
            clients: RwLock::new(HashMap::new()),
            follow_counts: RwLock::new(HashMap::new()),
            snapshot_serial: Default::default(),
        })
    }

    pub fn host_name(&self) -> &str {
        &self.host_name
    }

    pub async fn agent_names(&self) -> Vec<String> {
        self.adapters
            .read()
            .await
            .values()
            .map(|a| a.descriptor.display_name.clone())
            .collect()
    }

    pub async fn agent_ids(&self) -> Vec<String> {
        self.adapters.read().await.keys().cloned().collect()
    }

    pub async fn active_client_count(&self) -> usize {
        self.clients.read().await.len()
    }

    pub async fn register_adapter(
        self: &Arc<Self>,
        descriptor: AgentDescriptor,
        tx: mpsc::UnboundedSender<String>,
    ) -> bool {
        self.attach(descriptor, tx, None).await
    }

    pub(crate) async fn attach(
        self: &Arc<Self>,
        descriptor: AgentDescriptor,
        tx: mpsc::UnboundedSender<String>,
        plugin: Option<bool>,
    ) -> bool {
        let id = descriptor.id.clone();
        {
            let mut adapters = self.adapters.write().await;
            if adapters.contains_key(&id) || !self.connections.accepts(&id, plugin) {
                return false;
            }
            adapters.insert(id.clone(), AdapterConnection { descriptor, tx });
        }

        // Re-attach any active mobile session follows for this agent.
        let active_sessions: Vec<String> = self
            .follow_counts
            .read()
            .await
            .iter()
            .filter_map(|((aid, sid), count)| {
                if aid == &id && *count > 0 {
                    Some(sid.clone())
                } else {
                    None
                }
            })
            .collect();
        for sid in active_sessions {
            self.send_to_adapter(&id, &HubToAdapterFrame::SessionFollow { session_id: sid })
                .await;
        }

        self.refresh_clients();
        true
    }

    pub(crate) async fn owns(&self, id: &str, tx: &mpsc::UnboundedSender<String>) -> bool {
        self.adapters.read().await.get(id).is_some_and(|a| a.tx.same_channel(tx))
    }

    pub(crate) async fn detach(self: &Arc<Self>, id: &str, owner: Option<&mpsc::UnboundedSender<String>>) {
        let mut adapters = self.adapters.write().await;
        if let Some(tx) = owner {
            if !adapters.get(id).is_some_and(|a| a.tx.same_channel(tx)) { return; }
        }
        adapters.remove(id);
        drop(adapters);
        self.refresh_clients();
    }

    pub(crate) fn refresh_clients(self: &Arc<Self>) {
        let this = Arc::clone(self);
        tokio::spawn(async move {
            let _serial = this.snapshot_serial.lock().await;
            if this.clients.read().await.is_empty() {
                return;
            }
            let mode = this.connections.changes.subscribe();
            if let Ok(snap) = this.build_snapshot().await {
                if mode.has_changed().unwrap_or(true) {
                    return;
                }
                this.broadcast_global(&json!({ "type": "snapshot", "snapshot": snap }))
                    .await;
            }
        });
    }

    pub async fn handle_adapter_frame(&self, agent_id: &str, frame: AdapterToHubFrame) {
        match frame {
            AdapterToHubFrame::Register { .. } => {}
            AdapterToHubFrame::RpcResponse {
                rpc_id,
                ok,
                result,
                error,
            } => {
                if let Some(waiter) = self.pending_rpcs.write().await.remove(&rpc_id) {
                    if ok {
                        let _ = waiter.send(Ok(result.unwrap_or(Value::Null)));
                    } else {
                        let _ = waiter.send(Err(error.unwrap_or_else(|| "Adapter RPC error".into())));
                    }
                }
            }
            AdapterToHubFrame::GlobalEvent { event } => {
                self.broadcast_global(&event).await;
            }
            AdapterToHubFrame::SessionEvent { session_id, mut event } => {
                if let Some(message) = event.get_mut("message") {
                    self.files.decorate(agent_id, &session_id, message);
                }
                self.broadcast_session(agent_id, &session_id, &event).await;
            }
        }
    }

    pub async fn call_rpc_with_timeout(
        &self,
        agent_id: &str,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, (u16, String)> {
        // Never queue a send for the replacement adapter if a mode change wins the race.
        let _operation = if matches!(method, "createSession" | "sendMessage" | "sendAttachments") {
            Some(self.connections.edit.try_read().map_err(|_| (409, "正在切换连接，请刷新后重试".to_string()))?)
        } else {
            None
        };
        if !self.connections.enabled(agent_id) {
            return Err((403, "此主机已关闭该 Agent 连接".into()));
        }
        let tx = {
            let guard = self.adapters.read().await;
            guard
                .get(agent_id)
                .map(|a| a.tx.clone())
                .ok_or_else(|| (404, format!("Agent \"{agent_id}\" is not connected")))?
        };

        let rpc_id = Uuid::new_v4().to_string();
        let (resp_tx, resp_rx) = oneshot::channel();
        self.pending_rpcs.write().await.insert(rpc_id.clone(), resp_tx);

        let frame = HubToAdapterFrame::RpcRequest {
            rpc_id: rpc_id.clone(),
            method: method.to_string(),
            params,
        };
        let encoded = serde_json::to_string(&frame).map_err(|e| (500, e.to_string()))?;
        if tx.send(encoded).is_err() {
            self.pending_rpcs.write().await.remove(&rpc_id);
            return Err((503, format!("Agent \"{agent_id}\" channel closed")));
        }

        match tokio::time::timeout(timeout, resp_rx).await {
            Ok(Ok(Ok(val))) => Ok(val),
            Ok(Ok(Err(msg))) if agent_id == "codex" && msg == "CODEX_QUEUE_CONFIRM_SETTINGS" =>
                Err((412, "原 Codex 对话正在使用中，排队发送需确认沿用原客户端的模型、思考强度和权限。".into())),
            Ok(Ok(Err(msg))) if agent_id == "codex" && msg.contains("already has an active writer") =>
                Err((409, "该对话正在由另一个 Codex 客户端使用，请先在原客户端释放此对话再发送。".into())),
            Ok(Ok(Err(msg))) => Err((500, msg)),
            Ok(Err(_)) => Err((503, "Adapter disconnected while processing request".into())),
            Err(_) => {
                self.pending_rpcs.write().await.remove(&rpc_id);
                Err((504, format!("Adapter RPC timeout: {method}")))
            }
        }
    }

    pub async fn call_rpc(
        &self,
        agent_id: &str,
        method: &str,
        params: Value,
    ) -> Result<Value, (u16, String)> {
        self.call_rpc_with_timeout(agent_id, method, params, Duration::from_secs(20))
            .await
    }

    // A partial mobile snapshot is useful. A partial idle check must defer the update.
    pub async fn idle_for_update(&self) -> bool {
        if !self.pending_rpcs.read().await.is_empty() {
            return false;
        }
        let ids = self.agent_ids().await;
        let results = join_all(ids.iter().map(|id| async move {
            let timeout = Duration::from_secs(5);
            let (sessions, approvals) = tokio::join!(
                self.call_rpc_with_timeout(id, "listSessions", json!({}), timeout),
                self.call_rpc_with_timeout(id, "listPendingApprovals", json!({}), timeout)
            );
            matches!((sessions, approvals), (Ok(Value::Array(rows)), Ok(Value::Array(pending)))
                if pending.is_empty() && rows.iter().all(|row| row["running"] == false))
        })).await;
        results.into_iter().all(|idle| idle) && self.pending_rpcs.read().await.is_empty()
    }

    pub async fn build_snapshot(&self) -> Result<HubSnapshot, (u16, String)> {
        let descriptors: Vec<AgentDescriptor> = self
            .adapters
            .read()
            .await
            .values()
            .map(|a| a.descriptor.clone())
            .collect();

        let snap_timeout = Duration::from_secs(6);
        let per_agent = join_all(descriptors.iter().map(|desc| async move {
            let (ws_res, ss_res, ap_res) = tokio::join!(
                self.call_rpc_with_timeout(&desc.id, "listWorkspaces", json!({}), snap_timeout),
                self.call_rpc_with_timeout(&desc.id, "listSessions", json!({}), snap_timeout),
                self.call_rpc_with_timeout(&desc.id, "listPendingApprovals", json!({}), snap_timeout),
            );
            let ws = ws_res
                .ok()
                .and_then(|v| serde_json::from_value::<Vec<BridgeWorkspace>>(v).ok())
                .unwrap_or_default();
            let ss = ss_res
                .ok()
                .and_then(|v| serde_json::from_value::<Vec<BridgeSessionSummary>>(v).ok())
                .unwrap_or_default();
            let ap = ap_res
                .ok()
                .and_then(|v| serde_json::from_value::<Vec<PendingApproval>>(v).ok())
                .unwrap_or_default();
            (ws, ss, ap)
        }))
        .await;

        let mut workspaces: Vec<BridgeWorkspace> = Vec::new();
        let mut sessions: Vec<BridgeSessionSummary> = Vec::new();
        let mut pending_approvals: Vec<PendingApproval> = Vec::new();

        for (mut ws, mut ss, mut ap) in per_agent {
            workspaces.append(&mut ws);
            sessions.append(&mut ss);
            pending_approvals.append(&mut ap);
        }

        sessions.sort_by(|a, b| {
            b.pinned
                .cmp(&a.pinned)
                .then_with(|| b.updated_at.cmp(&a.updated_at))
        });

        Ok(HubSnapshot {
            host_name: self.host_name.clone(),
            hub_version: Some(crate::HUB_VERSION.to_owned()),
            features: Some(vec!["session-options".into(), "attachments".into(), "agent-connections".into(), "codex-side-chats".into(), "antigravity-side-chats".into()]),
            agents: descriptors,
            workspaces,
            sessions,
            pending_approvals,
        })
    }

    pub async fn register_client(
        &self,
        device_id: String,
        tx: mpsc::UnboundedSender<String>,
    ) -> String {
        let id = Uuid::new_v4().to_string();
        self.clients.write().await.insert(
            id.clone(),
            MobileClientHandle {
                id: id.clone(),
                device_id,
                tx,
                subscriptions: HashSet::new(),
            },
        );
        id
    }

    pub async fn unregister_client(&self, client_id: &str) {
        let subs = {
            let mut guard = self.clients.write().await;
            guard
                .remove(client_id)
                .map(|c| c.subscriptions)
                .unwrap_or_default()
        };
        for (agent_id, session_id) in subs {
            self.release_follow(&agent_id, &session_id).await;
        }
    }

    pub async fn disconnect_device(&self, device_id: &str) {
        let mut to_remove = Vec::new();
        {
            let guard = self.clients.read().await;
            for (cid, handle) in guard.iter() {
                if handle.device_id == device_id {
                    to_remove.push(cid.clone());
                }
            }
        }
        for cid in to_remove {
            self.unregister_client(&cid).await;
        }
    }

    pub async fn subscribe_client(&self, client_id: &str, agent_id: &str, session_id: &str) {
        let added = {
            let mut guard = self.clients.write().await;
            if let Some(client) = guard.get_mut(client_id) {
                client
                    .subscriptions
                    .insert((agent_id.to_string(), session_id.to_string()))
            } else {
                false
            }
        };
        if added {
            self.retain_follow(agent_id, session_id).await;
        }
    }

    pub async fn unsubscribe_client(&self, client_id: &str, agent_id: &str, session_id: &str) {
        let removed = {
            let mut guard = self.clients.write().await;
            if let Some(client) = guard.get_mut(client_id) {
                client
                    .subscriptions
                    .remove(&(agent_id.to_string(), session_id.to_string()))
            } else {
                false
            }
        };
        if removed {
            self.release_follow(agent_id, session_id).await;
        }
    }

    async fn retain_follow(&self, agent_id: &str, session_id: &str) {
        let should_open = {
            let mut counts = self.follow_counts.write().await;
            let entry = counts
                .entry((agent_id.to_string(), session_id.to_string()))
                .or_insert(0);
            *entry += 1;
            *entry == 1
        };
        if should_open {
            self.send_to_adapter(
                agent_id,
                &HubToAdapterFrame::SessionFollow {
                    session_id: session_id.to_string(),
                },
            )
            .await;
        }
    }

    async fn release_follow(&self, agent_id: &str, session_id: &str) {
        let should_close = {
            let mut counts = self.follow_counts.write().await;
            let key = (agent_id.to_string(), session_id.to_string());
            if let Some(c) = counts.get_mut(&key) {
                if *c <= 1 {
                    counts.remove(&key);
                    true
                } else {
                    *c -= 1;
                    false
                }
            } else {
                false
            }
        };
        if should_close {
            self.send_to_adapter(
                agent_id,
                &HubToAdapterFrame::SessionUnfollow {
                    session_id: session_id.to_string(),
                },
            )
            .await;
        }
    }

    async fn send_to_adapter(&self, agent_id: &str, frame: &HubToAdapterFrame) {
        if let Ok(encoded) = serde_json::to_string(frame) {
            let guard = self.adapters.read().await;
            if let Some(adapter) = guard.get(agent_id) {
                let _ = adapter.tx.send(encoded);
            }
        }
    }

    pub async fn broadcast_global(&self, event: &Value) {
        if let Ok(encoded) = serde_json::to_string(event) {
            let guard = self.clients.read().await;
            for client in guard.values() {
                let _ = client.tx.send(encoded.clone());
            }
        }
    }

    pub async fn broadcast_session(&self, agent_id: &str, session_id: &str, event: &Value) {
        if let Ok(encoded) = serde_json::to_string(event) {
            let key = (agent_id.to_string(), session_id.to_string());
            let guard = self.clients.read().await;
            for client in guard.values() {
                if client.subscriptions.contains(&key) {
                    let _ = client.tx.send(encoded.clone());
                }
            }
        }
    }
}
