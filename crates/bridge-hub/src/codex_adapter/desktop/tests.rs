use super::*;

const ID: &str = "00000000-0000-0000-0000-000000000001";

#[test]
fn wake_only_accepts_a_single_canonical_conversation_id() {
    assert_eq!(wake_link(ID).unwrap(), format!("codex://threads/wake/{ID}"));
    for other in ["new", "../other", "", &format!("{ID}?prompt=other"), &format!("{ID}/more")] {
        assert!(wake_link(other).is_none());
    }
}

#[test]
fn only_an_idle_local_writer_or_unloaded_desktop_thread_can_move() {
    let mut row = json!({"id":ID,"source":"vscode","historyMode":"paginated","status":{"type":"notLoaded"}});
    assert!(eligible(ID, &row, false));
    assert!(!eligible(ID, &row, true));
    assert!(!eligible("other", &row, false));
    row["historyMode"] = json!("legacy");
    row["status"]["type"] = json!("idle");
    assert!(eligible(ID, &row, true));
    assert!(!eligible(ID, &row, false));
    for (key, value) in [
        ("source", json!("cli")), ("source", json!("exec")), ("archived", json!(true)),
        ("ephemeral", json!(true)), ("parentThreadId", json!("parent")),
        ("status", json!({"type":"active"})), ("status", Value::Null),
    ] {
        let mut bad = row.clone();
        bad[key] = value;
        assert!(!eligible(ID, &bad, true));
        assert!(!eligible(ID, &bad, false));
    }
}

#[test]
fn persist_only_a_new_unnamed_phone_conversation() {
    let row = json!({"originator":"agent-bridge","preview":"","name":null});
    assert!(needs_title(&row));
    for key in ["preview", "name", "attachedToThreadId", "forkedFromId", "originator"] {
        let mut existing = row.clone();
        existing[key] = json!("existing");
        assert!(!needs_title(&existing));
    }
}

#[cfg(windows)]
#[test]
fn alternate_profiles_and_unverified_runtimes_cannot_wake_the_desktop() {
    let init = json!({"userAgent":"agent-bridge/0.180.0","codexHome":"alternate"});
    assert!(wake_target(std::ffi::OsStr::new("codex.exe"), &init).is_none());
    if let Some(home) = codex_home_dir() {
        let fake = home.join(r"app\resources\codex.exe");
        assert!(wake_target(fake.as_os_str(), &init).is_none());
        let old = json!({"userAgent":"agent-bridge/0.166.0","codexHome":home});
        assert!(wake_target(fake.as_os_str(), &old).is_none());
    }
}
