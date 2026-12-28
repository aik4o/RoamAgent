use super::*;

const PARENT: &str = "00000000-0000-0000-0000-000000000001";
const CHILD: &str = "00000000-0000-0000-0000-000000000002";

fn header() -> Value {
    json!({"type":"session_meta","payload":{
        "id":CHILD, "session_id":CHILD, "forked_from_id":PARENT,
        "history_mode":"paginated", "forked_from_ordinal_exclusive":9,
        "history_base":{"thread_id":PARENT,"end_ordinal_exclusive":9}
    }})
}

fn empty(meta: Value) -> Vec<u8> {
    let settings = json!({"type":"event_msg","payload":{"type":"thread_settings_applied"}});
    format!("{meta}\n{settings}\n").into_bytes()
}

#[test]
fn only_an_explicit_refusal_can_start_one_local_fork() {
    let refusal = format!("thread {PARENT} already has an active writer");
    assert!(rejected(PARENT, &refusal));
    assert!(!rejected(CHILD, &refusal));
    assert!(!rejected(PARENT, &format!("uncertain: {refusal}")));
    assert!(!rejected(PARENT, "Codex RPC timeout: thread/fork"));
    assert!(!rejected("bad", "thread bad already has an active writer"));
    assert!(local_fork_supported(&json!({"userAgent":"agent-bridge/0.180.0-alpha.5.1 (Windows)"})));
    assert!(!local_fork_supported(&json!({"userAgent":"agent-bridge/0.181.0"})));
    let root = json!({"id":PARENT,"source":"vscode"});
    let child = json!({"id":CHILD, "forkedFromId":PARENT, "source":"vscode",
        "status":{"type":"idle"},"historyMode":"paginated"});
    assert!(fresh_child(&root, &child, "desktop"));
    for (field, value) in [
        ("id", json!(PARENT)), ("forkedFromId", json!(CHILD)),
        ("attachedToThreadId", json!(PARENT)), ("archived", json!(true)),
        ("status", json!({"type":"active"})), ("source", json!("cli")),
    ] {
        let mut invalid = child.clone();
        invalid[field] = value;
        assert!(!fresh_child(&root, &invalid, "desktop"));
    }
}

#[test]
fn only_an_empty_matching_rollout_or_native_interruption_is_allowed() {
    let raw = empty(header());
    let mark = |bytes: &[u8]| mark_empty_fork(bytes, PARENT, CHILD);
    let linked = mark(&raw).unwrap();
    assert!(mark(&linked).is_none());
    assert!(mark_empty_fork(&raw, CHILD, PARENT).is_none());
    for (field, value) in [
        ("id", json!(PARENT)), ("session_id", json!(PARENT)),
        ("forked_from_id", json!(CHILD)), ("forked_from_ordinal_exclusive", json!(8)),
        ("history_mode", json!("full")), ("history_base", json!({"thread_id":CHILD})),
    ] {
        let mut meta = header();
        meta["payload"][field] = value;
        assert!(mark(&empty(meta)).is_none());
    }
    let mut records = raw;
    let mut message = json!({"type":"response_item","payload":{
        "type":"message","role":"user","content":[{"type":"input_text","text":"<turn_aborted>\n..."}]
    }});
    let aborted = json!({"type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}});
    let append = |msg: &Value| format!("{msg}\n{aborted}\n");
    let mut user = records.clone();
    user.extend(append(&message).as_bytes());
    assert!(mark(&user).is_none());
    message["payload"]["internal_chat_message_metadata_passthrough"] = json!({"content_item_kinds":["generic.turn_aborted"]});
    records.extend(append(&message).as_bytes());
    assert!(mark(&records).unwrap().ends_with(append(&message).as_bytes()));
    records.extend(b"{\"type\":\"response_item\"}\n");
    assert!(mark(&records).is_none());
}

#[test]
fn attach_is_conditional_and_restores_the_rollout_on_commit_failure() {
    let home = env::temp_dir().join(format!("roam-side-{}", uuid::Uuid::new_v4()));
    let sessions = home.join("sessions");
    fs::create_dir_all(&sessions).unwrap();
    let parent_file = sessions.join(format!("rollout-{PARENT}.jsonl"));
    let child_file = sessions.join(format!("rollout-{CHILD}.jsonl"));
    let root = json!({"id":PARENT,"path":parent_file});
    let child = json!({"id":CHILD,"path":child_file});
    let raw = empty(header());
    fs::write(&parent_file, "unchanged").unwrap();
    fs::write(&child_file, &raw).unwrap();
    let db = Connection::open(home.join("state_5.sqlite")).unwrap();
    db.execute_batch("CREATE TABLE threads(
        id TEXT PRIMARY KEY, rollout_path TEXT, created_at_ms INTEGER DEFAULT 10,
        archived INTEGER DEFAULT 0, has_user_event INTEGER DEFAULT 0,
        history_mode TEXT DEFAULT 'paginated', attached_thread_parent_id TEXT,
        creator_user_id TEXT, creator_account_id TEXT);").unwrap();
    for row in [&root, &child] {
        db.execute("INSERT INTO threads(id, rollout_path) VALUES(?1, ?2)",
            [row["id"].as_str().unwrap(), row["path"].as_str().unwrap()]).unwrap();
    }
    let link = || db.query_row("SELECT attached_thread_parent_id FROM threads WHERE id=?1",
        [CHILD], |row| row.get::<_, Option<String>>(0)).unwrap();
    let open = || Store::open(&home, &root).unwrap();
    assert!(open().attach(&child, 11).is_none());
    assert!(open().attach(&root, 10).is_none());
    let outside = home.join(format!("rollout-{CHILD}.jsonl"));
    fs::write(&outside, &raw).unwrap();
    assert!(rollout(&home, &json!({"path":outside,"id":CHILD})).is_none());
    for column in ["creator_account_id", "creator_user_id", "archived", "has_user_event"] {
        db.execute(&format!("UPDATE threads SET {column}=1 WHERE id=?1"), [CHILD]).unwrap();
        assert!(open().attach(&child, 10).is_none());
        let reset = if column.starts_with("creator") { "NULL" } else { "0" };
        db.execute(&format!("UPDATE threads SET {column}={reset} WHERE id=?1"), [CHILD]).unwrap();
    }
    let locks = home.join("thread-writer-locks");
    fs::create_dir(&locks).unwrap();
    let writer = locks.join(format!("{CHILD}.lock"));
    fs::write(&writer, "busy").unwrap();
    assert!(open().attach(&child, 10).is_none());
    fs::remove_file(writer).unwrap();
    assert_eq!(link(), None);
    assert_eq!(fs::read(&child_file).unwrap(), raw);

    // Force a deferred constraint failure only after replacing the header.
    db.execute_batch("CREATE TABLE checks(id TEXT REFERENCES threads(id) DEFERRABLE INITIALLY DEFERRED);
        CREATE TRIGGER refuse AFTER UPDATE ON threads BEGIN INSERT INTO checks VALUES('missing'); END;").unwrap();
    let store = open();
    store.db.execute_batch("PRAGMA foreign_keys=ON").unwrap();
    assert!(store.attach(&child, 10).is_none());
    assert_eq!(link(), None);
    assert_eq!(fs::read(&child_file).unwrap(), raw);
    db.execute_batch("DROP TRIGGER refuse").unwrap();
    open().attach(&child, 10).unwrap();
    assert_eq!(link().as_deref(), Some(PARENT));
    assert_eq!(fs::read(&child_file).unwrap(), mark_empty_fork(&raw, PARENT, CHILD).unwrap());
    assert!(open().attach(&child, 10).is_none());
    assert_eq!(fs::read_to_string(&parent_file).unwrap(), "unchanged");
    drop(db);
    fs::remove_dir_all(home).unwrap();
}
