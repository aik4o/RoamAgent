use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use serde_json::{json, Value};

use crate::adapter_bus::HubBus;

const MAX_DELTA: u64 = 512 * 1024;

// The desktop owner can finish a turn without notifying the Hub's own RPC client.
// Follow only append offsets of listed conversations. Never replay the existing log.
#[derive(Default)]
pub(crate) struct AlertLog {
    offsets: HashMap<PathBuf, u64>,
}

impl AlertLog {
    pub async fn poll(
        &mut self, bus: &HubBus, root: PathBuf, paths: Vec<(String, PathBuf)>,
        parse: fn(&str, &str) -> Vec<Value>,
    ) {
        let listening = bus.active_client_count().await != 0;
        let mut offsets = std::mem::take(&mut self.offsets);
        let result = tokio::task::spawn_blocking(move || {
            let mut events = Vec::new();
            let mut next = HashMap::new();
            if let Ok(base) = root.canonicalize() {
                for (id, path) in paths {
                    if !path.starts_with(&root) || path.components().any(|c| c == std::path::Component::ParentDir) {
                        continue;
                    }
                    let previous = offsets.remove(&path).filter(|_| listening);
                    if let Some((end, extra)) = delta(&base, &path, previous) {
                        next.insert(path, end);
                        if !extra.is_empty() {
                            events.extend(parse(&id, &extra));
                        }
                    }
                }
            }
            (next, events)
        }).await;
        if let Ok((offsets, events)) = result {
            self.offsets = offsets;
            for event in events {
                bus.broadcast_global(&event).await;
            }
        }
    }
}

fn delta(root: &Path, path: &Path, previous: Option<u64>) -> Option<(u64, String)> {
    let end = match path.metadata() {
        Ok(meta) if meta.is_file() => meta.len(),
        _ => return None,
    };
    let Some(start) = previous.filter(|start| *start < end) else {
        return Some((end, String::new()));
    };
    let actual = path.canonicalize().ok()?;
    if !actual.starts_with(root) { return None; }
    let mut file = std::fs::File::open(actual).ok()?;
    let from = start.max(end.saturating_sub(MAX_DELTA));
    file.seek(SeekFrom::Start(from)).ok()?;
    let mut bytes = Vec::new();
    file.take(end - from).read_to_end(&mut bytes).ok()?;
    let Some(last) = bytes.iter().rposition(|&b| b == b'\n') else {
        return Some((from, String::new()));
    };
    let first = if from == start { 0 } else { bytes.iter().position(|&b| b == b'\n')? + 1 };
    Some((from + last as u64 + 1, String::from_utf8_lossy(&bytes[first..=last]).into_owned()))
}

pub(crate) fn codex_events(id: &str, lines: &str) -> Vec<Value> {
    let mut events = Vec::new();
    for row in lines.lines().filter_map(|line| serde_json::from_str::<Value>(line).ok()) {
        let p = &row["payload"];
        match (row["type"].as_str(), p["type"].as_str()) {
            (Some("event_msg"), Some("task_complete" | "turn_aborted")) if p["turn_id"].is_string() => {
                events.push(json!({"type":"session.result","agentId":"codex","sessionId":id,
                    "turnId":p["turn_id"],"interrupted":p["type"] == "turn_aborted"}));
            }
            (Some("response_item"), Some("function_call")) if p["name"] == "request_user_input" => {
                events.push(json!({"type":"session.question","agentId":"codex",
                    "sessionId":id,"callId":p["call_id"]}));
            }
            _ => {}
        }
    }
    events
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codex_reports_only_routing_and_status() {
        let events = codex_events("test", r#"{"type":"event_msg","payload":{"type":"task_started"}}
{"type":"response_item","payload":{"type":"function_call","name":"request_user_input","call_id":"c","arguments":"private"}}
{"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"a"}}
{"type":"event_msg","payload":{"type":"task_complete","turn_id":"b","last_agent_message":"private"}}"#);
        assert_eq!(events.len(), 3);
        assert_eq!(events[0]["type"], "session.question");
        assert_eq!(events[1]["interrupted"], true);
        assert_eq!(events[2]["interrupted"], false);
        assert!(!json!(events).to_string().contains("private"));
    }

    #[test]
    fn ignores_history_partial_lines_and_files_outside_root() {
        let root = std::env::temp_dir().canonicalize().unwrap();
        let path = root.join(format!("roam-alert-{}.jsonl", uuid::Uuid::new_v4()));
        std::fs::write(&path, "old\n").unwrap();
        assert_eq!(delta(&root, &path, None), Some((4, String::new())));
        std::fs::write(&path, "old\nnew\npar").unwrap();
        assert_eq!(delta(&root, &path, Some(4)), Some((8, "new\n".into())));
        assert!(delta(&root.join("other"), &path, Some(4)).is_none());
        std::fs::remove_file(path).unwrap();
    }
}
