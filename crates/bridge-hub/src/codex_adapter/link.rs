use std::fs::File;
use std::path::PathBuf;

// This directory belongs to RoamAgent. The link launcher gives only the current
// Windows user access. Never discover an executable or address from the marker.
pub fn directory() -> Option<PathBuf> {
    Some(PathBuf::from(std::env::var_os("USERPROFILE")?).join(".agent-bridge").join("codex-link"))
}

pub fn active_socket() -> Option<PathBuf> {
    active_in(&directory()?)
}

fn active_in(dir: &std::path::Path) -> Option<PathBuf> {
    let lock = File::open(dir.join("owner")).ok()?;
    if !matches!(lock.try_lock_shared(), Err(std::fs::TryLockError::WouldBlock)) {
        return None;
    }
    let name = std::fs::read_to_string(dir.join("active")).ok()?;
    if name.len() != 16 || !name.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let socket = dir.join(name);
    socket.exists().then_some(socket)
}

#[test]
fn require_live_owner_and_local_socket_name() {
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    std::fs::create_dir(&dir).unwrap();
    let name = "01abcd6789abcdef";
    let marker = dir.join("active");
    let socket = dir.join(name);
    let owner = dir.join("owner");
    let file = File::create(&owner).unwrap();
    file.lock().unwrap();
    std::fs::write(&marker, "../not-an-address").unwrap();
    assert!(active_in(&dir).is_none());
    std::fs::write(&marker, name).unwrap();
    assert!(active_in(&dir).is_none());
    File::create(&socket).unwrap();
    assert_eq!(active_in(&dir), Some(socket.clone()));
    drop(file);
    assert!(active_in(&dir).is_none());
    for path in [socket, owner, marker] { std::fs::remove_file(path).unwrap(); }
    std::fs::remove_dir(dir).unwrap();
}
