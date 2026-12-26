use std::ffi::OsString;
use std::fs;
use std::mem::{offset_of, size_of};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::{Path, PathBuf};
use std::ptr::null_mut;

use serde::Deserialize;
use windows_sys::Win32::Foundation::{ERROR_INSUFFICIENT_BUFFER, ERROR_SUCCESS};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GetExtendedTcpTable, MIB_TCPROW_OWNER_PID, MIB_TCPTABLE_OWNER_PID, TCP_TABLE_OWNER_PID_LISTENER,
};
use windows_sys::Win32::Networking::WinSock::AF_INET;
use windows_sys::Win32::Storage::FileSystem::{
    GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW, VS_FFI_SIGNATURE,
    VS_FIXEDFILEINFO,
};
use windows_sys::Win32::System::Threading::{
    OpenProcess, QueryFullProcessImageNameW, PROCESS_QUERY_LIMITED_INFORMATION,
};

use super::LocalConnection;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Record {
    pid: u32,
    http_port: u16,
    ls_version: String,
    csrf_token: String,
    subclient_type: Option<String>,
}

pub(super) fn discover(dir: &Path) -> Option<LocalConnection> {
    let app = crate::launcher::antigravity_executable()?;
    let server = app.parent()?.join(r"resources\bin\language_server.exe");
    let listeners = loopback_listeners()?;
    select(dir, &listeners, |pid| {
        let process = process_path(pid)?;
        if !process.as_os_str().eq_ignore_ascii_case(server.as_os_str()) {
            return None;
        }
        file_version(&app)
    })
}

fn select(
    dir: &Path,
    listeners: &[(u16, u32)],
    version_for: impl Fn(u32) -> Option<[u16; 3]>,
) -> Option<LocalConnection> {
    fs::read_dir(dir)
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name();
            let port: u16 = name
                .to_str()?
                .strip_prefix("hub_")?
                .strip_suffix(".json")?
                .parse()
                .ok()?;
            let &(_, pid) = listeners.iter().find(|&&(p, _)| p == port)?;
            if name != format!("hub_{port}.json").as_str() || !entry.file_type().ok()?.is_file() {
                return None;
            }
            let meta = entry.metadata().ok()?;
            if meta.len() > 8192 {
                return None;
            }
            let version @ [major, minor, patch] = version_for(pid)?;
            let record: Record = serde_json::from_slice(&fs::read(entry.path()).ok()?).ok()?;
            if record.pid != pid
                || record.http_port != port
                || record.ls_version != format!("{major}.{minor}.{patch}")
                || record
                    .subclient_type
                    .as_deref()
                    .is_some_and(|kind| kind != "hub")
            {
                return None;
            }
            let conn = LocalConnection::new(([127, 0, 0, 1], port).into(), &record.csrf_token)?;
            Some(((version, meta.modified().ok()?, port), conn))
        })
        .max_by_key(|(key, _)| *key)
        .map(|(_, conn)| conn)
}

fn loopback_listeners() -> Option<Vec<(u16, u32)>> {
    // The listener table is a DWORD count followed by DWORD-aligned rows.
    let mut buf = vec![0u32; 1024];
    for _ in 0..3 {
        let mut bytes = (buf.len() * size_of::<u32>()) as u32;
        // SAFETY: buf is writable for exactly the advertised byte count.
        let status = unsafe {
            GetExtendedTcpTable(
                buf.as_mut_ptr().cast(),
                &mut bytes,
                0,
                AF_INET.into(),
                TCP_TABLE_OWNER_PID_LISTENER,
                0,
            )
        };
        match status {
            ERROR_INSUFFICIENT_BUFFER => buf.resize((bytes as usize).div_ceil(4), 0),
            ERROR_SUCCESS => {
                let start = offset_of!(MIB_TCPTABLE_OWNER_PID, table);
                let count = buf[0] as usize;
                if count > (buf.len() * 4 - start) / size_of::<MIB_TCPROW_OWNER_PID>() {
                    return None;
                }
                // SAFETY: checked the row count against the aligned allocation above.
                let rows = unsafe {
                    let first = buf.as_ptr().byte_add(start).cast::<MIB_TCPROW_OWNER_PID>();
                    std::slice::from_raw_parts(first, count)
                };
                return Some(
                    rows.iter()
                        .filter(|r| r.dwLocalAddr.to_ne_bytes() == [127, 0, 0, 1])
                        .map(|r| (u16::from_be(r.dwLocalPort as u16), r.dwOwningPid))
                        .collect(),
                );
            }
            _ => return None,
        }
    }
    None
}

fn process_path(pid: u32) -> Option<PathBuf> {
    // SAFETY: the non-null process handle is owned exactly once, and the path
    // length passed to Windows is the capacity in UTF-16 code units.
    unsafe {
        let raw = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if raw.is_null() {
            return None;
        }
        let process = OwnedHandle::from_raw_handle(raw);
        let mut path = vec![0u16; 32768];
        let mut len = path.len() as u32;
        if QueryFullProcessImageNameW(process.as_raw_handle(), 0, path.as_mut_ptr(), &mut len) == 0
        {
            return None;
        }
        Some(OsString::from_wide(&path[..len as usize]).into())
    }
}

fn file_version(path: &Path) -> Option<[u16; 3]> {
    let path: Vec<_> = path.as_os_str().encode_wide().chain([0]).collect();
    // SAFETY: path and the root query are NUL-terminated. The returned version
    // pointer is read only while its backing buffer is alive.
    unsafe {
        let size = GetFileVersionInfoSizeW(path.as_ptr(), null_mut());
        if size == 0 {
            return None;
        }
        let mut buf = vec![0u8; size as usize];
        if GetFileVersionInfoW(path.as_ptr(), 0, size, buf.as_mut_ptr().cast()) == 0 {
            return None;
        }
        let mut info = null_mut();
        let mut len = 0;
        if VerQueryValueW(
            buf.as_ptr().cast(),
            windows_sys::w!("\\"),
            &mut info,
            &mut len,
        ) == 0
            || info.is_null()
            || (len as usize) < size_of::<VS_FIXEDFILEINFO>()
        {
            return None;
        }
        let ver = info.cast::<VS_FIXEDFILEINFO>().read_unaligned();
        (ver.dwSignature == VS_FFI_SIGNATURE as u32).then_some([
            (ver.dwFileVersionMS >> 16) as u16,
            ver.dwFileVersionMS as u16,
            (ver.dwFileVersionLS >> 16) as u16,
        ])
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::net::TcpListener;

    fn record(port: u16, pid: u32, token: &str) -> serde_json::Value {
        json!({
            "httpPort": port, "pid": pid, "csrfToken": token,
            "lsVersion": "2.43.1", "subclientType": "hub"
        })
    }

    #[test]
    fn refreshes_port_and_token_across_restart_without_reusing_stale_files() {
        let dir = std::env::temp_dir().join(format!("roamagent-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&dir).unwrap();
        let pid = std::process::id();
        let current = std::env::current_exe().unwrap();
        let resolve = || {
            select(&dir, &loopback_listeners().unwrap(), |owner| {
                (process_path(owner)? == current).then_some([2, 43, 1])
            })
        };
        let first = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = first.local_addr().unwrap().port();
        let old = dir.join(format!("hub_{port}.json"));
        fs::write(&old, record(port, pid, "old").to_string()).unwrap();
        assert_eq!(resolve().unwrap().address.port(), port);

        let second = TcpListener::bind("127.0.0.1:0").unwrap();
        let next = second.local_addr().unwrap().port();
        let new = dir.join(format!("hub_{next}.json"));
        drop(first);
        assert!(resolve().is_none());
        fs::write(&new, "{").unwrap();
        assert!(resolve().is_none());
        fs::write(&new, record(next, pid, "new").to_string()).unwrap();
        assert_eq!(resolve().unwrap().address.port(), next);
        fs::write(&new, record(next, pid, "rotated").to_string()).unwrap();
        let fresh = resolve().unwrap();
        assert!(fresh.csrf.is_sensitive() && fresh.csrf == "rotated");
        fs::remove_file(old).unwrap();
        fs::remove_file(new).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn ignores_mismatched_owner_version_port_type_and_invalid_tokens() {
        let dir = std::env::temp_dir().join(format!("roamagent-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("hub_40100.json");
        let valid = record(40100, 101, "test");
        let listeners = [(40100, 101)];
        fs::write(&path, valid.to_string()).unwrap();
        assert!(select(&dir, &listeners, |_| None).is_none());
        for (key, value) in [
            ("pid", json!(102)),
            ("httpPort", json!(40101)),
            ("lsVersion", json!("2.39.0")),
            ("subclientType", json!("other")),
            ("csrfToken", json!(" ")),
            ("csrfToken", json!("invalid\r\nheader")),
        ] {
            let mut bad = valid.clone();
            bad[key] = value;
            fs::write(&path, bad.to_string()).unwrap();
            assert!(
                select(&dir, &listeners, |_| Some([2, 43, 1])).is_none(),
                "{key}"
            );
        }
        fs::remove_file(path).unwrap();
        fs::remove_dir(dir).unwrap();
    }
}
