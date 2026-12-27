use super::*;

pub(super) fn writer_conflict(id: &str, message: &str) -> bool {
    uuid::Uuid::try_parse(id).is_ok()
        && message.contains(&format!("thread {id} already has an active writer"))
}

fn receipt(submitted: &Value, response: &Value) -> Result<Value, String> {
    let queued = &response["queuedSubmission"];
    let id = queued["id"].as_str().filter(|s| !s.is_empty());
    if let Some(id) = id {
        if queued["clientUserMessageId"] == submitted["clientUserMessageId"] {
            return Ok(json!({"accepted":true, "queued":true, "queueId":id}));
        }
    }
    Err("未能确认 Codex 原对话队列回执，请先查看原对话，避免重复发送".into())
}

impl CodexAdapterState {
    pub(super) async fn queue_for_writer(
        &self,
        id: &str,
        input: Vec<Value>,
        confirm_desktop_settings: bool,
    ) -> Result<Value, String> {
        // A queued submission inherits the writer's settings. Never drop a
        // pending model, reasoning effort or permission override silently.
        if !confirm_desktop_settings && self.selections.read().await.contains_key(id) {
            return Err("CODEX_QUEUE_CONFIRM_SETTINGS".into());
        }
        let request = json!({
            "threadId":id, "input":input,
            "clientUserMessageId":uuid::Uuid::new_v4().to_string()
        });
        // The owner drains its own queue. A lost reply must not cause a second add.
        let client = self.ensure_rpc().await?;
        let result = client.call("thread/queue/add", request.clone()).await.map_err(|e| {
            if e.contains("experimentalApi") || e.contains("not found") || e.contains("unknown method") {
                "本机 Codex 不支持原对话排队，请更新 Codex 或在原客户端释放对话".to_owned()
            } else {
                format!("Codex 原对话队列未确认，请先检查原对话，避免重复发送。{e}")
            }
        })?;
        receipt(&request, &result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_requested_writer_conflict_can_queue() {
        let id = uuid::Uuid::new_v4().to_string();
        let error = format!("thread {id} already has an active writer");
        assert!(writer_conflict(&id, &error));
        assert!(!writer_conflict(&uuid::Uuid::new_v4().to_string(), &error));
        assert!(!writer_conflict(&id, "Codex RPC timeout: thread/resume"));
        assert!(!writer_conflict("bad", "thread bad already has an active writer"));
    }

    #[test]
    fn require_our_own_submission_receipt() {
        let req = json!({"clientUserMessageId":"ours"});
        let ack = |client, id| json!({"queuedSubmission":{"clientUserMessageId":client,"id":id}});
        assert!(receipt(&req, &ack("another", "queue-1")).is_err());
        assert!(receipt(&req, &ack("ours", "")).is_err());
        assert!(receipt(&req, &json!({})).is_err());
        assert_eq!(receipt(&req, &ack("ours", "queue-1")).unwrap(),
            json!({"accepted":true,"queued":true,"queueId":"queue-1"}));
    }
}
