use super::*;
use rusqlite::{Connection, OpenFlags, TransactionBehavior};
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::Path;

const UNSUPPORTED: &str = "当前 Codex 的本地存储不支持在主对话占用时创建侧边聊天";
const UNCONFIRMED: &str = "无法确认侧边聊天是否已关联，请刷新侧边聊天和普通对话，避免重复创建";

pub(super) fn rejected(parent: &str, error: &str) -> bool {
    uuid::Uuid::try_parse(parent).is_ok()
        && error == format!("thread {parent} already has an active writer")
}

fn fresh_child(parent: &Value, child: &Value, mode: &str) -> bool {
    child["id"].as_str().is_some_and(|id| uuid::Uuid::try_parse(id).is_ok())
        && child["id"] != parent["id"]
        && child["forkedFromId"] == parent["id"]
        && child["attachedToThreadId"].is_null()
        && child["historyMode"] == "paginated"
        && child["status"]["type"] == "idle"
        && child["archived"] != true
        && child["source"] == parent["source"]
        && thread_visible(mode, child)
}

pub(super) async fn create(
    client: &CodexRpcClient,
    parent: &Value,
    mut args: Value,
    mode: &str,
) -> Result<Value, String> {
    if !client.local_side_fork {
        return Err(UNSUPPORTED.into());
    }
    let home = codex_home_dir().ok_or(UNSUPPORTED)?;
    let root = parent.clone();
    let store = tokio::task::spawn_blocking(move || Store::open(&home, &root))
        .await.ok().flatten().ok_or(UNSUPPORTED)?;

    // Avoid any autonomous turn. Unload only this fork so the next resume reads
    // its persisted metadata, never an in-memory ordinary thread.
    args["attachToSource"] = json!(false);
    args["deferGoalContinuation"] = json!(true);
    args["config"]["thread_unload_delay_secs"] = json!(0);
    let since = now_ms();
    let fork = client.call("thread/fork", args).await.map_err(|_| UNCONFIRMED)?;
    let child = &fork["thread"];
    if !fresh_child(parent, child, mode) {
        return Err(UNCONFIRMED.into());
    }
    let id = &child["id"];
    let ack = client.call("thread/unsubscribe", json!({"threadId":id})).await.map_err(|_| UNCONFIRMED)?;
    if ack["status"] != "unsubscribed" {
        return Err(UNCONFIRMED.into());
    }
    let read = || client.call("thread/read", json!({"threadId":id,"includeTurns":false}));
    for _ in 0..25 {
        let state = read().await.map_err(|_| UNCONFIRMED)?;
        let row = &state["thread"];
        if row["id"] != *id || row["path"] != child["path"] || row["forkedFromId"] != parent["id"]
            || !row["attachedToThreadId"].is_null() || row["archived"] == true
        {
            break;
        }
        if row["status"]["type"] == "notLoaded" {
            let receipt = child.clone();
            tokio::task::spawn_blocking(move || store.attach(&receipt, since))
                .await.ok().flatten().ok_or(UNCONFIRMED)?;
            let result = read().await.map_err(|_| UNCONFIRMED)?;
            if result["thread"]["id"] == *id {
                return Ok(result);
            }
            break;
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    Err(UNCONFIRMED.into())
}

struct Store {
    db: Connection,
    home: PathBuf,
    parent: String,
    parent_path: String,
}

fn rollout(home: &Path, row: &Value) -> Option<String> {
    let path = row["path"].as_str()?;
    let id = row["id"].as_str()?;
    let file = Path::new(path);
    let sessions = home.join("sessions").canonicalize().ok()?;
    if !file.is_absolute() || !file.file_name()?.to_str()?.ends_with(&format!("-{id}.jsonl"))
        || !sessions.starts_with(home) || !file.canonicalize().ok()?.starts_with(sessions)
        || !file.symlink_metadata().ok()?.is_file()
    {
        return None;
    }
    Some(path.to_owned())
}

impl Store {
    // Check the local layout before requesting a fork. Never create a database
    // or accept a remote thread path as a database location.
    fn open(home: &Path, root: &Value) -> Option<Self> {
        let home = home.canonicalize().ok()?;
        let parent = root["id"].as_str()?.to_owned();
        let parent_path = rollout(&home, root)?;
        let path = home.join("state_5.sqlite");
        if !path.symlink_metadata().ok()?.is_file() || path.canonicalize().ok()?.parent()? != home {
            return None;
        }
        let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_WRITE).ok()?;
        db.busy_timeout(Duration::from_secs(2)).ok()?;
        db.query_row(
            "SELECT creator_user_id, creator_account_id, created_at_ms, has_user_event FROM threads
             WHERE id=?1 AND rollout_path=?2 AND history_mode='paginated'
             AND archived=0 AND attached_thread_parent_id IS NULL",
            [&parent, &parent_path], |_| Ok(()),
        ).ok()?;
        Some(Self { db, home, parent, parent_path })
    }

    fn attach(mut self, child: &Value, since: i64) -> Option<()> {
        let id = child["id"].as_str()?;
        let path = rollout(&self.home, child)?;
        if id == self.parent || path == self.parent_path {
            return None;
        }
        let tx = self.db.transaction_with_behavior(TransactionBehavior::Immediate).ok()?;
        let changed = tx.execute(
            "UPDATE threads SET attached_thread_parent_id=?1
             WHERE id=?2 AND rollout_path=?3 AND created_at_ms>=?4 AND has_user_event=0
             AND archived=0 AND history_mode='paginated' AND attached_thread_parent_id IS NULL
             AND EXISTS (SELECT 1 FROM threads p WHERE p.id=?1 AND p.rollout_path=?5
                 AND p.archived=0 AND p.history_mode='paginated' AND p.attached_thread_parent_id IS NULL
                 AND p.creator_user_id IS threads.creator_user_id
                 AND p.creator_account_id IS threads.creator_account_id)",
            rusqlite::params![self.parent, id, path, since, self.parent_path],
        ).ok()?;
        if changed != 1 {
            return None;
        }
        let lock = self.home.join("thread-writer-locks").join(format!("{id}.lock"));
        let path = Path::new(&path);
        let mut options = OpenOptions::new();
        options.read(true);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            options.share_mode(windows_sys::Win32::Storage::FileSystem::FILE_SHARE_DELETE);
        }
        let file = options.open(path).ok()?;
        let mut original = Vec::new();
        const MAX_BYTES: u64 = 4 * 1024 * 1024;
        (&file).take(MAX_BYTES + 1).read_to_end(&mut original).ok()?;
        if original.len() as u64 > MAX_BYTES || lock.try_exists().ok()? {
            return None;
        }
        let linked = mark_empty_fork(&original, &self.parent, id)?;
        replace(path, &linked, &lock).ok()?;
        if tx.commit().is_err() {
            if !lock.try_exists().ok()? && fs::read(path).ok()? == linked {
                replace(path, &original, &lock).ok()?;
            }
            return None;
        }
        Some(())
    }
}

// A fork taken during an active turn can contain Codex's synthetic interruption
// pair. No user input, generated reply or tool event may follow the header.
fn mark_empty_fork(raw: &[u8], parent: &str, child: &str) -> Option<Vec<u8>> {
    let split = raw.iter().position(|b| *b == b'\n')?;
    let header: Value = serde_json::from_slice(&raw[..split]).ok()?;
    let meta = &header["payload"];
    let base = &meta["history_base"];
    if header["type"] != "session_meta" || meta["id"] != child || meta["session_id"] != child
        || meta["forked_from_id"] != parent || meta["history_mode"] != "paginated"
        || meta.get("attached_thread").is_some() || base["thread_id"] != parent
        || !base["end_ordinal_exclusive"].is_u64()
        || base["end_ordinal_exclusive"] != meta["forked_from_ordinal_exclusive"]
    {
        return None;
    }
    let mut tail = raw[split + 1..].split(|b| *b == b'\n').filter(|s| !s.is_empty());
    let settings: Value = serde_json::from_slice(tail.next()?).ok()?;
    if settings["type"] != "event_msg" || settings["payload"]["type"] != "thread_settings_applied" {
        return None;
    }
    if let Some(line) = tail.next() {
        let item: Value = serde_json::from_slice(line).ok()?;
        let msg = &item["payload"];
        let end: Value = serde_json::from_slice(tail.next()?).ok()?;
        if item["type"] != "response_item" || msg["type"] != "message" || msg["role"] != "user"
            || msg["internal_chat_message_metadata_passthrough"]["content_item_kinds"] != json!(["generic.turn_aborted"])
            || msg["content"].as_array()?.len() != 1 || msg["content"][0]["type"] != "input_text"
            || !msg["content"][0]["text"].as_str()?.starts_with("<turn_aborted>\n")
            || end["type"] != "event_msg" || end["payload"]["type"] != "turn_aborted"
            || end["payload"]["reason"] != "interrupted" || tail.next().is_some()
        {
            return None;
        }
    }
    // Preserve all unrelated bytes, including the settings and history pointer.
    let line = std::str::from_utf8(&raw[..split]).ok()?;
    let key = "\"payload\":{";
    let offset = line.find(key)? + key.len();
    let mut linked = raw.to_vec();
    linked.splice(offset..offset, b"\"attached_thread\":true,".iter().copied());
    let check: Value = serde_json::from_slice(&linked[..linked.iter().position(|b| *b == b'\n')?]).ok()?;
    (check["payload"]["attached_thread"] == true).then_some(linked)
}

fn replace(path: &Path, bytes: &[u8], lock: &Path) -> std::io::Result<()> {
    let tmp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    let mut options = OpenOptions::new();
    options.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&tmp)?;
    let result = file.write_all(bytes).and_then(|_| file.sync_all());
    drop(file);
    let result = result.and_then(|_| {
        if lock.try_exists()? {
            return Err(std::io::ErrorKind::WouldBlock.into());
        }
        fs::rename(&tmp, path)
    });
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

#[cfg(test)]
mod tests;
