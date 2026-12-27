//! Unified Multi-Agent Control Protocol shared across the Rust Hub,
//! native Agent adapters (DeepSeek Harness, Antigravity, Codex),
//! Tauri 2 desktop/mobile apps, and Flutter Android clients.

use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AgentCapabilities {
    pub create_workspace: bool,
    pub delete_workspace: bool,
    pub create_session: bool,
    pub delete_session: bool,
    pub rename_session: bool,
    pub pin_session: bool,
    pub stream_delta: bool,
    pub approvals: bool,
    pub model_selection: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AgentDescriptor {
    pub id: String,
    pub kind: String,
    pub display_name: String,
    pub available: bool,
    pub capabilities: AgentCapabilities,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BridgeWorkspace {
    pub id: String,
    pub agent_id: String,
    pub title: String,
    pub path: String,
    pub session_ids: Vec<String>,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BridgeSessionSummary {
    pub id: String,
    pub agent_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    pub updated_at: i64,
    pub running: bool,
    pub blank: bool,
    pub archived: bool,
    pub pinned: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum MessageBlock {
    Text {
        text: String,
    },
    Reasoning {
        text: String,
    },
    #[serde(rename = "tool_call")]
    ToolCall {
        #[serde(rename = "callId")]
        call_id: String,
        name: String,
        #[serde(rename = "argumentsPreview")]
        arguments_preview: String,
        #[serde(rename = "argumentsTruncated")]
        arguments_truncated: bool,
    },
    #[serde(rename = "tool_result")]
    ToolResult {
        #[serde(rename = "callId")]
        call_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        name: Option<String>,
        #[serde(rename = "isError")]
        is_error: bool,
        #[serde(rename = "outputPreview")]
        output_preview: String,
        #[serde(rename = "outputTruncated")]
        output_truncated: bool,
        #[serde(rename = "totalChars")]
        total_chars: usize,
    },
    #[serde(rename = "user_question")]
    UserQuestion {
        #[serde(rename = "callId")]
        call_id: String,
        questions: Value,
        #[serde(default)]
        answered: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[serde(rename = "answerSummary")]
        answer_summary: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BridgeMessage {
    pub seq: i64,
    pub time: i64,
    pub role: String,
    pub blocks: Vec<MessageBlock>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interrupted: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub streaming: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MessagesPage {
    pub session_id: String,
    pub cursor: i64,
    pub messages: Vec<BridgeMessage>,
    pub has_more: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_before_seq: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PendingApproval {
    pub request_id: String,
    pub agent_id: String,
    pub session_id: String,
    pub tool_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub call_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HubSnapshot {
    pub host_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hub_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub features: Option<Vec<String>>,
    pub agents: Vec<AgentDescriptor>,
    pub workspaces: Vec<BridgeWorkspace>,
    pub sessions: Vec<BridgeSessionSummary>,
    pub pending_approvals: Vec<PendingApproval>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct QrPairingPayload {
    pub v: u8,
    pub host_name: String,
    pub endpoints: Vec<String>,
    pub pair_token: String,
}

/// Client -> Hub WebSocket commands (from Android / Tauri / Web UI).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum HubClientCommand {
    #[serde(rename = "ping")]
    Ping { ts: i64 },
    #[serde(rename = "session.subscribe")]
    SessionSubscribe {
        #[serde(rename = "agentId")]
        agent_id: String,
        #[serde(rename = "sessionId")]
        session_id: String,
    },
    #[serde(rename = "session.unsubscribe")]
    SessionUnsubscribe {
        #[serde(rename = "agentId")]
        agent_id: String,
        #[serde(rename = "sessionId")]
        session_id: String,
    },
}

/// Hub -> Adapter local WebSocket frames (`/ws/v1/adapter`).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum HubToAdapterFrame {
    #[serde(rename = "rpc.request")]
    RpcRequest {
        #[serde(rename = "rpcId")]
        rpc_id: String,
        method: String,
        params: Value,
    },
    #[serde(rename = "session.follow")]
    SessionFollow {
        #[serde(rename = "sessionId")]
        session_id: String,
    },
    #[serde(rename = "session.unfollow")]
    SessionUnfollow {
        #[serde(rename = "sessionId")]
        session_id: String,
    },
}

/// Adapter -> Hub local WebSocket frames (`/ws/v1/adapter`).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum AdapterToHubFrame {
    #[serde(rename = "adapter.register")]
    Register { descriptor: AgentDescriptor },
    #[serde(rename = "rpc.response")]
    RpcResponse {
        #[serde(rename = "rpcId")]
        rpc_id: String,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        result: Option<Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    #[serde(rename = "event.global")]
    GlobalEvent { event: Value },
    #[serde(rename = "event.session")]
    SessionEvent {
        #[serde(rename = "sessionId")]
        session_id: String,
        event: Value,
    },
}
