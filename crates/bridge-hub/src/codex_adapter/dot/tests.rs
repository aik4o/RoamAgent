use super::*;

#[test]
fn requires_an_active_matching_personal_room() {
    let mut info = json!({
        "selection":{"available":true,"messaging_room_id":"dm","aeon_id":"profile"},
        "profile":{"id":"profile","scope":"personal","status":"active",
            "messaging_room_id":"dm","owner_account_user_id":"owner"},
    });
    let room = PersonalRoom::parse(&info).unwrap();
    assert_eq!(room.session(), "dot-dm");
    info["profile"]["scope"] = json!("shared");
    assert!(PersonalRoom::parse(&info).is_err());
    info["profile"]["scope"] = json!("personal");
    info["selection"]["messaging_room_id"] = json!("changed");
    assert!(PersonalRoom::parse(&info).is_err());
    info["selection"]["messaging_room_id"] = json!("../other");
    info["profile"]["messaging_room_id"] = json!("../other");
    assert!(PersonalRoom::parse(&info).is_err());
}

#[test]
fn both_senders_have_user_role() {
    let room = PersonalRoom { room:"dm".into(), owner:"me".into(), profile:"primary".into() };
    let mut item = json!({"role":"user","account_user_id":"me",
        "content":{"text":"Hello"},"created_at":"2026-01-01T00:00:00.045678Z"});
    let seq = sequence(&item).unwrap();
    assert_eq!(seq % 1_000_000, 45678);
    assert_eq!(room.message(&item, seq).unwrap().role, "user");
    item["account_user_id"] = json!("agent");
    assert_eq!(room.message(&item, seq).unwrap().role, "assistant");
    item["deleted_at"] = json!("2026-01-02");
    assert!(room.message(&item, seq).is_none());
}

#[tokio::test]
async fn initial_get_retries_one_timeout_but_not_an_http_rejection() {
    use axum::{http::StatusCode, routing::get, Json, Router};
    let attempts = Arc::new(AtomicU64::new(0));
    let count = attempts.clone();
    let app = Router::new().route("/", get(move || {
        let n = count.fetch_add(1, Ordering::SeqCst);
        async move {
            if n == 0 || n >= 3 { tokio::time::sleep(Duration::from_secs(3)).await; }
            let status = if n == 2 { StatusCode::UNAUTHORIZED } else { StatusCode::OK };
            (status, Json(json!({"ok": true})))
        }
    }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let timeout = Duration::from_millis(400);
    let http = Client::builder().no_proxy().timeout(timeout).build().unwrap();
    assert_eq!(initial_get(&http, &url, "test", timeout).await.unwrap()["ok"], true);
    assert_eq!(attempts.load(Ordering::SeqCst), 2);
    assert_eq!(initial_get(&http, &url, "test", timeout).await.unwrap_err(), LOGIN);
    assert_eq!(attempts.load(Ordering::SeqCst), 3);
    assert!(initial_get(&http, &url, "test", timeout).await.is_err());
    assert_eq!(attempts.load(Ordering::SeqCst), 5);
    task.abort();
}

#[tokio::test]
async fn text_post_requires_ack_and_never_replays_an_uncertain_send() {
    use axum::{routing::post, Json, Router};
    let (tx, mut rx) = mpsc::unbounded_channel();
    let app = Router::new().route("/", post(move |Json(body): Json<Value>| async move {
        tx.send(body.clone()).unwrap();
        if body["content"]["text"] == "hello" {
            Json(json!({"id":"accepted","request_id":body["request_id"]}))
        } else {
            Json(json!({}))
        }
    }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let http = Client::builder().no_proxy().build().unwrap();
    assert_eq!(post_text(http.post(&url), "hello").await.unwrap()["accepted"], true);
    let sent = rx.recv().await.unwrap();
    assert!(sent["request_id"].is_string());
    assert_eq!(sent["request_id"], sent["idempotency_token"]);
    assert_eq!(post_text(http.post(&url), "maybe").await.unwrap_err(), UNKNOWN);
    assert_eq!(rx.recv().await.unwrap()["content"]["text"], "maybe");
    assert!(rx.try_recv().is_err());
    task.abort();
}

#[tokio::test]
#[ignore = "Requires signed-in ChatGPT with a personal Dot. Reads history only."]
async fn live_personal_dot_read() {
    let mut dot = Dot::connect().await.unwrap();
    let id = dot.session.id.clone();
    let page = dot.handle("getMessagesPage", json!({"sessionId":id,"limit":10})).await.unwrap();
    assert!(!page["messages"].as_array().unwrap().is_empty());
    if let Some(before) = page["nextBeforeSeq"].as_i64() {
        let older = dot.handle("getMessagesPage", json!({
            "sessionId":id,"limit":10,"beforeSeq":before,
        })).await.unwrap();
        assert!(older["messages"].as_array().unwrap().iter().all(|m|
            m["seq"].as_i64().unwrap() < before));
    }
    dot.poll(&HubBus::new("test".into())).await.unwrap();
}

#[tokio::test]
#[ignore = "Uses the signed-in ChatGPT account and in-memory Hub settings. Read-only."]
async fn live_dot_hub_switch() {
    let bus = HubBus::new("test".into());
    assert!(!bus.connections.enabled(DOT));
    crate::connections::change(&bus, DOT, &json!({"previous":"off","mode":"desktop"}))
        .await.unwrap();
    tokio::time::timeout(Duration::from_secs(30), async {
        while bus.agent_ids().await.is_empty() {
            if let Some(err) = bus.connections.error(DOT) { panic!("{err}"); }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }).await.unwrap();
    let snap = bus.build_snapshot().await.unwrap();
    assert_eq!(snap.agents.len(), 1);
    assert_eq!(snap.agents[0].id, DOT);
    assert!(!snap.agents[0].capabilities.create_session);
    assert_eq!(snap.sessions.len(), 1);
    let page = bus.call_rpc(DOT, "getMessagesPage", json!({
        "sessionId":snap.sessions[0].id,"limit":20,
    })).await.unwrap();
    assert!(page["messages"].is_array());
    assert!(bus.call_rpc(DOT, "getMessagesPage", json!({"sessionId":"other"})).await.is_err());
    crate::connections::change(&bus, DOT, &json!({"previous":"desktop","mode":"off"}))
        .await.unwrap();
    assert!(bus.build_snapshot().await.unwrap().agents.is_empty());
}
