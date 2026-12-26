use bridge_hub::{start_hub, HubConfig};
use bridge_protocol::{
    AdapterToHubFrame, AgentCapabilities, AgentDescriptor, BridgeMessage, BridgeSessionSummary,
    BridgeWorkspace, HubToAdapterFrame, MessageBlock, MessagesPage,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio_tungstenite::tungstenite::Message;

#[tokio::test]
async fn rust_hub_end_to_end_adapter_and_mobile_sync() {
    let hub = start_hub(HubConfig {
        host: "127.0.0.1".into(),
        port: 0,
        public_url: None,
        auth_store_path: None,
        host_name: Some("RUST-TEST-PC".into()),
        ..HubConfig::default()
    })
    .await
    .expect("start rust hub");

    let port = hub.addr.port();
    let base = format!("http://127.0.0.1:{port}");

    // 1. Attach a simulated DeepSeek Harness native adapter over loopback /ws/v1/adapter
    let (adapter_ws, _) =
        tokio_tungstenite::connect_async(format!("ws://127.0.0.1:{port}/ws/v1/adapter"))
            .await
            .expect("adapter connect");
    let (mut adapter_tx, mut adapter_rx) = adapter_ws.split();

    let register_frame = AdapterToHubFrame::Register {
        descriptor: AgentDescriptor {
            id: "deepseek-harness".into(),
            kind: "deepseek-harness".into(),
            display_name: "DeepSeek Harness".into(),
            available: true,
            capabilities: AgentCapabilities {
                create_workspace: true,
                delete_workspace: true,
                create_session: true,
                delete_session: true,
                rename_session: true,
                pin_session: true,
                stream_delta: true,
                approvals: true,
                model_selection: true,
            },
        },
    };
    adapter_tx
        .send(Message::Text(
            serde_json::to_string(&register_frame).unwrap().into(),
        ))
        .await
        .unwrap();

    // Spawn mock desktop adapter loop answering RPCs and emitting real-time desktop sync events
    let adapter_task = tokio::spawn(async move {
        let mut sessions = vec![BridgeSessionSummary {
            id: "sess-1".into(),
            agent_id: "deepseek-harness".into(),
            workspace_id: Some("ws-1".into()),
            title: "历史长会话".into(),
            cwd: Some("E:/demo".into()),
            updated_at: 1000,
            running: false,
            blank: false,
            archived: false,
            pinned: false,
            model: None,
        }];
        while let Some(Ok(Message::Text(txt))) = adapter_rx.next().await {
            let Ok(frame) = serde_json::from_str::<HubToAdapterFrame>(txt.as_str()) else {
                continue;
            };
            match frame {
                HubToAdapterFrame::RpcRequest {
                    rpc_id,
                    method,
                    params,
                } => {
                    let result = match method.as_str() {
                        "listWorkspaces" => json!([BridgeWorkspace {
                            id: "ws-1".into(),
                            agent_id: "deepseek-harness".into(),
                            title: "demo".into(),
                            path: "E:/demo".into(),
                            session_ids: sessions.iter().map(|s| s.id.clone()).collect(),
                            created_at: "2026-12-24T00:00:00Z".into(),
                            updated_at: "2026-12-24T00:00:00Z".into(),
                        }]),
                        "listSessions" => json!(sessions),
                        "listPendingApprovals" => json!([]),
                        "createSession" => {
                            let created = BridgeSessionSummary {
                                id: "sess-2".into(),
                                agent_id: "deepseek-harness".into(),
                                workspace_id: params
                                    .get("workspaceId")
                                    .and_then(|v| v.as_str())
                                    .map(|s| s.to_string()),
                                title: "新建会话".into(),
                                cwd: Some("E:/demo".into()),
                                updated_at: 2000,
                                running: false,
                                blank: true,
                                archived: false,
                                pinned: false,
                                model: None,
                            };
                            sessions.push(created.clone());
                            let evt = AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "session.upsert",
                                    "session": created,
                                }),
                            };
                            let _ = adapter_tx
                                .send(Message::Text(serde_json::to_string(&evt).unwrap().into()))
                                .await;
                            json!(created)
                        }
                        "deleteSession" => {
                            let sid = params["sessionId"].as_str().unwrap_or_default().to_string();
                            sessions.retain(|s| s.id != sid);
                            let evt = AdapterToHubFrame::GlobalEvent {
                                event: json!({
                                    "type": "session.remove",
                                    "agentId": "deepseek-harness",
                                    "sessionId": sid,
                                }),
                            };
                            let _ = adapter_tx
                                .send(Message::Text(serde_json::to_string(&evt).unwrap().into()))
                                .await;
                            json!({ "deleted": true })
                        }
                        "getMessagesPage" => json!(MessagesPage {
                            session_id: params["sessionId"].as_str().unwrap().into(),
                            cursor: 10,
                            messages: vec![BridgeMessage {
                                seq: 10,
                                time: 1500,
                                role: "assistant".into(),
                                blocks: vec![MessageBlock::Text {
                                    text: "Rust Hub 返回的分页消息".into()
                                }],
                                interrupted: None,
                                streaming: None,
                            }],
                            has_more: true,
                            next_before_seq: Some(10),
                        }),
                        "sendMessage" => {
                            let sid = params["sessionId"].as_str().unwrap().to_string();
                            let text = params["text"].as_str().unwrap().to_string();
                            let delta_evt = AdapterToHubFrame::SessionEvent {
                                session_id: sid.clone(),
                                event: json!({
                                    "type": "message.stream_delta",
                                    "agentId": "deepseek-harness",
                                    "sessionId": sid,
                                    "attemptId": "att-1",
                                    "channel": "text",
                                    "delta": format!("Rust实时流: {text}"),
                                }),
                            };
                            let _ = adapter_tx
                                .send(Message::Text(
                                    serde_json::to_string(&delta_evt).unwrap().into(),
                                ))
                                .await;
                            json!({ "accepted": true })
                        }
                        _ => json!({}),
                    };
                    let resp = AdapterToHubFrame::RpcResponse {
                        rpc_id,
                        ok: true,
                        result: Some(result),
                        error: None,
                    };
                    let _ = adapter_tx
                        .send(Message::Text(serde_json::to_string(&resp).unwrap().into()))
                        .await;
                }
                HubToAdapterFrame::SessionFollow { .. }
                | HubToAdapterFrame::SessionUnfollow { .. } => {}
            }
        }
    });

    tokio::time::sleep(std::time::Duration::from_millis(80)).await;

    let http = reqwest::Client::new();

    // 2. Verify localhost pairing HTML renders SVG QR code
    let html = http
        .get(format!("{base}/pair"))
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert!(html.contains("<svg"));

    // 3. Pair mobile device using QR pairToken
    let payload = hub.pairing_payload();
    let pair_json: Value = http
        .post(format!("{base}/api/v1/pair"))
        .json(&json!({ "pairToken": payload.pair_token, "deviceName": "Android-Rust-Test" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let token = pair_json["token"].as_str().unwrap().to_string();

    // 4. Connect mobile WebSocket and read initial snapshot
    let (mobile_ws, _) = tokio_tungstenite::connect_async(format!(
        "ws://127.0.0.1:{port}/ws/v1/stream?token={token}"
    ))
    .await
    .unwrap();
    let (mut mob_tx, mut mob_rx) = mobile_ws.split();

    let mut saw_snapshot = false;
    for _ in 0..5 {
        if let Some(Ok(Message::Text(txt))) = mob_rx.next().await {
            let v: Value = serde_json::from_str(txt.as_str()).unwrap();
            if v["type"] == "snapshot" {
                assert_eq!(v["snapshot"]["sessions"][0]["title"], "历史长会话");
                saw_snapshot = true;
                break;
            }
        }
    }
    assert!(saw_snapshot);

    // 5. Mobile creates session -> Desktop adapter receives RPC & mobile receives session.upsert
    let create_res: Value = http
        .post(format!("{base}/api/v1/agents/deepseek-harness/sessions"))
        .bearer_auth(&token)
        .json(&json!({ "workspaceId": "ws-1" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(create_res["session"]["id"], "sess-2");

    let mut saw_created = false;
    for _ in 0..5 {
        if let Some(Ok(Message::Text(txt))) = mob_rx.next().await {
            let v: Value = serde_json::from_str(txt.as_str()).unwrap();
            if v["type"] == "session.upsert" && v["session"]["id"] == "sess-2" {
                saw_created = true;
                break;
            }
        }
    }
    assert!(saw_created);

    // 6. Subscribe to sess-2 -> send message -> receive real-time stream delta
    mob_tx
        .send(Message::Text(
            json!({
                "type": "session.subscribe",
                "agentId": "deepseek-harness",
                "sessionId": "sess-2",
            })
            .to_string()
            .into(),
        ))
        .await
        .unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;

    let send_status = http
        .post(format!(
            "{base}/api/v1/agents/deepseek-harness/sessions/sess-2/messages"
        ))
        .bearer_auth(&token)
        .json(&json!({ "text": "你好 Rust" }))
        .send()
        .await
        .unwrap()
        .status();
    assert!(send_status.is_success());

    let mut saw_delta = false;
    for _ in 0..5 {
        if let Some(Ok(Message::Text(txt))) = mob_rx.next().await {
            let v: Value = serde_json::from_str(txt.as_str()).unwrap();
            if v["type"] == "message.stream_delta" && v["delta"] == "Rust实时流: 你好 Rust" {
                saw_delta = true;
                break;
            }
        }
    }
    assert!(saw_delta);

    // 7. Mobile deletes session -> Desktop adapter removes it & mobile receives session.remove
    let del_status = http
        .delete(format!(
            "{base}/api/v1/agents/deepseek-harness/sessions/sess-2"
        ))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap()
        .status();
    assert!(del_status.is_success());

    let mut saw_removed = false;
    for _ in 0..5 {
        if let Some(Ok(Message::Text(txt))) = mob_rx.next().await {
            let v: Value = serde_json::from_str(txt.as_str()).unwrap();
            if v["type"] == "session.remove" && v["sessionId"] == "sess-2" {
                saw_removed = true;
                break;
            }
        }
    }
    assert!(saw_removed);

    adapter_task.abort();
    hub.shutdown().await;
}

#[tokio::test]
async fn rust_hub_supports_multiple_concurrent_terminals() {
    let hub = start_hub(HubConfig {
        host: "127.0.0.1".into(),
        port: 0,
        public_url: None,
        auth_store_path: None,
        host_name: Some("MULTI-TERM-PC".into()),
        ..HubConfig::default()
    })
    .await
    .expect("start rust hub");

    let port = hub.addr.port();
    let base = format!("http://127.0.0.1:{port}");
    let http = reqwest::Client::new();

    // Pair two distinct client terminals (e.g. Phone A + Tablet / PC B)
    let pair_token = hub.pairing_payload().pair_token;
    let t1: Value = http
        .post(format!("{base}/api/v1/pair"))
        .json(&json!({ "pairToken": pair_token, "deviceName": "Phone-1" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let pair_token2 = hub.pairing_payload().pair_token;
    let t2: Value = http
        .post(format!("{base}/api/v1/pair"))
        .json(&json!({ "pairToken": pair_token2, "deviceName": "test-Client" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();

    let tok1 = t1["token"].as_str().unwrap();
    let tok2 = t2["token"].as_str().unwrap();
    assert_ne!(tok1, tok2);

    let (ws1, _) = tokio_tungstenite::connect_async(format!(
        "ws://127.0.0.1:{port}/ws/v1/stream?token={tok1}"
    ))
    .await
    .unwrap();
    let (ws2, _) = tokio_tungstenite::connect_async(format!(
        "ws://127.0.0.1:{port}/ws/v1/stream?token={tok2}"
    ))
    .await
    .unwrap();
    let (_tx1, mut rx1) = ws1.split();
    let (_tx2, mut rx2) = ws2.split();

    // Drain initial hello + snapshot on both terminals
    for rx in [&mut rx1, &mut rx2] {
        for _ in 0..2 {
            let _ = rx.next().await;
        }
    }

    assert_eq!(hub.bus().active_client_count().await, 2);

    // Broadcast a global sync event and verify BOTH terminals receive it simultaneously
    hub.bus()
        .broadcast_global(&json!({
            "type": "session.upsert",
            "session": {
                "id": "shared-sess-99",
                "agentId": "codex",
                "title": "多终端同步测试",
                "updatedAt": 9999,
                "running": false,
                "blank": false,
                "archived": false,
                "pinned": false
            }
        }))
        .await;

    for rx in [&mut rx1, &mut rx2] {
        let msg = rx.next().await.unwrap().unwrap();
        let v: Value = serde_json::from_str(msg.to_text().unwrap()).unwrap();
        assert_eq!(v["type"], "session.upsert");
        assert_eq!(v["session"]["id"], "shared-sess-99");
    }

    hub.shutdown().await;
}
