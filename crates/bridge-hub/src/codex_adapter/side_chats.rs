use super::*;

mod local_fork;

pub(super) fn version(init: &Value) -> Option<&str> {
    Some(init["userAgent"].as_str()?.split_whitespace().next()?.split_once('/')?.1)
}

pub(super) fn local_fork_supported(init: &Value) -> bool {
    version(init).is_some_and(|v| v.starts_with("0.180."))
}

// Older runtimes can silently ignore attachToSource and create an ordinary fork.
pub(super) fn supported(init: &Value) -> bool {
    let Some(version) = version(init) else { return false };
    let mut parts = version.split('.');
    let (Some(major), Some(minor), Some(patch)) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    if patch.split('-').next().and_then(|s| s.parse::<u32>().ok()).is_none() { return false; }
    match (major, minor.parse::<u32>().ok()) {
        ("0", Some(166)) => !version.starts_with("0.166.0-alpha.0"),
        ("0", Some(minor)) => minor > 166,
        (major, Some(_)) => major.parse::<u32>().is_ok_and(|n| n > 0),
        _ => false,
    }
}

fn attached(parent: &str, row: &Value, mode: &str) -> bool {
    row["attachedToThreadId"] == parent
        && row["id"].as_str().is_some_and(|id| id != parent && uuid::Uuid::try_parse(id).is_ok())
        && row["archived"] != true
        && thread_visible(mode, row)
}

impl CodexAdapterState {
    // Side chats are visible only through their connected parent, never in listSessions.
    pub(super) async fn connected_session(&self, id: &str) -> Option<BridgeSessionSummary> {
        let main = self.last_sessions.read().await;
        if let Some(session) = main.get(id) {
            return Some(session.clone());
        }
        let sides = self.side_chats.read().await;
        let (parent, session) = sides.get(id)?;
        main.contains_key(parent).then(|| session.clone())
    }

    pub(super) async fn remove_side_link(&self, id: &str) {
        self.side_chats.write().await.retain(|sid, (parent, _)| sid != id && parent != id);
    }

    pub(super) async fn side_chats_for(&self, parent: &str, create: bool) -> Result<Value, String> {
        let root = self.last_sessions.read().await.get(parent).cloned().ok_or("请从主对话打开侧边聊天")?;
        let client = self.ensure_rpc().await?;
        if !client.persistent_side_chats {
            return Err("请更新电脑上的 Codex 以使用侧边聊天".into());
        }
        let mode = self.bus.connections.mode(AGENT_ID);
        let mut rows = Vec::new();
        let mut loaded = false;
        if create {
            let meta = client.call("thread/read", json!({"threadId":parent,"includeTurns":false})).await?;
            let t = &meta["thread"];
            if t["id"] != parent || t["archived"] == true || !t["attachedToThreadId"].is_null()
                || t["historyMode"] != "paginated" || !thread_visible(&mode, t)
            {
                return Err("此对话不支持新建侧边聊天，请选择支持分页历史的 Codex 主对话".into());
            }
            let mut args = json!({"threadId":parent,"attachToSource":true,"excludeTurns":true,
                "config":{"thread_unload_delay_secs":0}});
            if let Some(model) = t["model"].as_str() {
                args["model"] = json!(model);
            }
            if let Some(effort) = t["reasoningEffort"].as_str() {
                args["config"]["model_reasoning_effort"] = json!(effort);
            }
            // Never retry a fork after losing its receipt.
            let fork = match client.call("thread/fork", args.clone()).await {
                Ok(fork) => {
                    loaded = true;
                    fork
                }
                Err(e) if local_fork::rejected(parent, &e) => {
                    let _creating = self.side_creation.write().await;
                    local_fork::create(&client, t, args, &mode).await?
                }
                Err(_) => return Err("未确认新建结果，请先刷新侧边聊天，避免重复创建".into()),
            };
            if !attached(parent, &fork["thread"], &mode) {
                return Err("无法核对新建侧边聊天的归属，请刷新".into());
            }
            rows.push(fork["thread"].clone());
        } else {
            let mut cursor = Value::Null;
            let mut cursors = HashSet::new();
            loop {
                let page = client.call("thread/list", json!({
                    "attachedToThreadId":parent, "archived":false, "limit":100, "cursor":cursor
                })).await?;
                let data = page["data"].as_array().ok_or("无法读取侧边聊天")?;
                rows.extend(data.iter().filter(|row| attached(parent, row, &mode)).cloned());
                let Some(next) = page["nextCursor"].as_str().filter(|v| !v.is_empty()) else { break };
                if !cursors.insert(next.to_string()) || cursors.len() >= 100 {
                    return Err("侧边聊天分页异常，请刷新".into());
                }
                cursor = json!(next);
            }
        }

        let state = load_codex_global_state();
        let overrides = self.workspace_overrides.read().await;
        let running = self.running_threads.read().await;
        let mut sessions = Vec::new();
        let mut seen = HashSet::new();
        for row in &rows {
            let Some(mut s) = thread_value_to_summary(row, &state, &overrides, &running) else { continue };
            if !seen.insert(s.id.clone()) { continue; }
            s.workspace_id = root.workspace_id.clone();
            // The native preview starts with the parent's prompt even after the first side turn.
            if row["name"].as_str().is_none_or(|n| n.trim().is_empty()) {
                s.title = format!("侧边聊天 · {}", &s.id[s.id.len()-4..]);
            }
            sessions.push(s);
        }
        drop(running);
        drop(overrides);
        if create {
            let side = sessions.first().ok_or("未收到侧边聊天")?;
            if loaded {
                self.loaded_threads.lock().await.insert(side.id.clone());
            }
        }
        let main = self.last_sessions.read().await;
        if !main.contains_key(parent) || mode != self.bus.connections.mode(AGENT_ID) {
            return Err("主对话连接已变化，请刷新".into());
        }
        let mut cache = self.side_chats.write().await;
        if !create {
            cache.retain(|_, (p, _)| p != parent);
        }
        for s in &sessions {
            cache.insert(s.id.clone(), (parent.to_owned(), s.clone()));
        }
        Ok(json!({"attachedToThreadId":parent, "sessions":sessions}))
    }
}

#[test]
fn guard_native_side_chat_support_and_parent() {
    for (agent, expected) in [
        ("codex/0.165.0", false), ("codex/0.166.0-alpha.0", false),
        ("codex/0.166.0-alpha.1", true), ("agent-bridge/0.180.0-alpha.5.1 (Windows)", true),
        ("unknown", false),
    ] {
        assert_eq!(supported(&json!({"userAgent":agent})), expected);
    }
    let id = "00000000-0000-0000-0000-000000000001";
    let side = json!({"id":id,"attachedToThreadId":"root","source":"vscode"});
    assert!(attached("root", &side, "desktop"));
    assert!(!attached("other", &side, "desktop"));
    assert!(!attached("root", &side, "cli"));
    assert!(!attached("root", &json!({"id":id,"forkedFromId":"root","parentThreadId":"root"}), "both"));
    assert!(!attached(id, &json!({"id":id,"attachedToThreadId":id}), "both"));
}
