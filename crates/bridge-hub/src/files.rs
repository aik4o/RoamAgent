use std::collections::VecDeque;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::{LazyLock, Mutex};

use crate::adapter_bus::HubBus;
use base64::{engine::general_purpose::STANDARD, Engine};
use regex::Regex;
use serde_json::{json, Value};
use uuid::Uuid;

type Failure = (u16, String);
const UPLOAD: usize = 8 * 1024 * 1024;
const DOWNLOAD: usize = 16 * 1024 * 1024;
const INVALID: &str = "附件无效，最多 6 个文件，合计 8 MB";
const DENIED: &str = "文件不存在或不在该对话允许的目录内";
const MAX_LINKS: usize = 2048;

#[derive(Default)]
pub struct FileIndex(Mutex<VecDeque<Link>>);
struct Link {
    id: String,
    agent: String,
    session: String,
    source: Source,
}

#[derive(Clone, PartialEq)]
enum Source {
    Local(PathBuf),
    Dsh { seq: i64, index: usize },
}

fn clean_name(name: &str) -> bool {
    let base = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    !base.is_empty()
        && name.len() <= 200
        && !name.ends_with(['.', ' '])
        && name.trim() == name
        && !matches!(
            base.as_str(),
            "nul" | "con" | "prn" | "aux" | "clock$" | "conin$" | "conout$"
        )
        && !(base.len() == 4
            && (base.starts_with("lpt") || base.starts_with("com"))
            && base.as_bytes()[3].is_ascii_digit())
        && !name
            .chars()
            .any(|c| c.is_control() || r#"<>:"/\|?*"#.contains(c))
}

fn local_path(target: &str) -> Option<PathBuf> {
    if target.len() > 2048 {
        return None;
    }
    let raw = target.split('#').next()?.trim();
    let path = if raw.starts_with("file:///") {
        let url = reqwest::Url::parse(raw).ok()?;
        if url.host().is_some() {
            return None;
        }
        url.to_file_path().ok()?
    } else {
        let decoded = percent_encoding::percent_decode_str(raw)
            .decode_utf8()
            .ok()?;
        let path = decoded.replace('\\', "/");
        // Desktop Markdown can use /C:/... for absolute Windows links.
        match path.as_bytes() {
            [b'/', drive, b':', b'/', ..] if drive.is_ascii_alphabetic() => PathBuf::from(&path[1..]),
            _ => PathBuf::from(path),
        }
    };
    let s = path.to_str()?.replace('\\', "/");
    let remainder = match s.as_bytes() {
        [drive, b':', b'/', ..] if drive.is_ascii_alphabetic() => &s[3..],
        _ => &s,
    };
    if s.starts_with("//")
        || s.contains("://")
        || s.chars().any(char::is_control)
        || s.split('/').any(|p| p == "..")
        || remainder.contains(':')
    {
        return None;
    }
    if !clean_name(path.file_name()?.to_str()?)
        || (path.extension().is_none() && !raw.starts_with("file:///"))
    {
        return None;
    }
    Some(path)
}

impl FileIndex {
    // A client can redeem only a reference previously observed on the adapter's message stream.
    pub fn decorate(&self, agent: &str, sid: &str, msg: &mut Value) {
        static LINKS: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(r"\[[^\]\r\n]*\]\((?:<([^>\r\n]+)>|((?:[^()\r\n]|\([^()\r\n]*\))+))\)")
                .unwrap()
        });
        let seq = msg["seq"].as_i64();
        let Some(blocks) = msg.get_mut("blocks").and_then(Value::as_array_mut) else {
            return;
        };
        for block in blocks {
            if block["type"] != "text" {
                continue;
            }
            let Some(text) = block["text"].as_str() else {
                continue;
            };
            if !text.contains("](") {
                continue;
            }
            let mut cards = Vec::new();
            for cap in LINKS.captures_iter(text).take(32) {
                let Some(target) = cap.get(1).or_else(|| cap.get(2)).map(|v| v.as_str()) else {
                    continue;
                };
                let (source, name) = if let Some(value) = target.strip_prefix("roam-dsh:") {
                    if agent != "deepseek-harness" {
                        continue;
                    }
                    let Some((index, name)) = value.split_once('/') else {
                        continue;
                    };
                    let (Some(seq), Ok(index), Ok(name)) = (
                        seq,
                        index.parse::<usize>(),
                        percent_encoding::percent_decode_str(name).decode_utf8(),
                    ) else {
                        continue;
                    };
                    if !clean_name(&name) {
                        continue;
                    }
                    (Source::Dsh { seq, index }, name.into_owned())
                } else {
                    let Some(path) = local_path(target) else {
                        continue;
                    };
                    let name = path.file_name().unwrap().to_string_lossy().to_string();
                    (Source::Local(path), name)
                };
                let mut links = self.0.lock().unwrap();
                let id = if let Some(l) = links
                    .iter()
                    .rev()
                    .find(|l| l.agent == agent && l.session == sid && l.source == source)
                {
                    l.id.clone()
                } else {
                    let id = Uuid::new_v4().to_string();
                    if links.len() >= MAX_LINKS {
                        links.pop_front();
                    }
                    links.push_back(Link {
                        id: id.clone(),
                        agent: agent.into(),
                        session: sid.into(),
                        source,
                    });
                    id
                };
                if !cards.iter().any(|v: &Value| v["id"] == id) {
                    cards.push(json!({"id":id,"name":name,"target":target}));
                }
            }
            if !cards.is_empty() {
                block["files"] = Value::Array(cards)
            }
        }
    }
    fn lookup(&self, agent: &str, sid: &str, id: &str) -> Option<Source> {
        self.0
            .lock()
            .unwrap()
            .iter()
            .find(|l| l.id == id && l.agent == agent && l.session == sid)
            .map(|l| l.source.clone())
    }
}

fn home() -> Result<PathBuf, Failure> {
    std::env::var_os("USERPROFILE")
        .or_else(|| std::env::var_os("HOME"))
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or((500, "找不到用户目录".into()))
}
fn storage(agent: &str, sid: &str) -> Result<PathBuf, Failure> {
    if !(matches!(agent, "codex" | "antigravity" | "antigravity-cli" | "deepseek-harness") || crate::cli::ADDED.contains(&agent))
        || sid.len() > 160
        || sid.is_empty()
        || !sid
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return Err((400, "对话标识无效".into()));
    }
    Ok(home()?
        .join(".agent-bridge")
        .join("attachments")
        .join(agent)
        .join(sid))
}
async fn session(bus: &HubBus, agent: &str, sid: &str) -> Result<Value, Failure> {
    let sessions = bus.call_rpc(agent, "listSessions", json!({})).await?;
    sessions
        .as_array()
        .and_then(|list| {
            list.iter()
                .find(|v| v["id"] == sid && v["archived"] != true)
        })
        .cloned()
        .ok_or((404, "对话不存在，请刷新".into()))
}

fn allowed(path: &Path, roots: &[PathBuf]) -> bool {
    roots.iter().any(|root| {
        let Ok(root) = root.canonicalize() else {
            return false;
        };
        let Ok(relative) = path.strip_prefix(&root) else {
            return false;
        };
        if root.parent().is_none() {
            return false;
        }
        relative.components().all(|c| {
            let Component::Normal(name) = c else {
                return false;
            };
            let name = name.to_string_lossy().to_lowercase();
            !name.starts_with('.')
                && !name.contains(':')
                && !matches!(
                    name.as_str(),
                    "id_rsa"
                        | "id_ed25519"
                        | "credentials"
                        | "key.properties"
                        | "auth.json"
                        | "secrets.json"
                        | "desktop.ini"
                )
                && ![".pem", ".key", ".p12", ".pfx", ".jks", ".keystore", ".env"]
                    .iter()
                    .any(|e| name.ends_with(e))
        })
    })
}

fn read(path: PathBuf, roots: Vec<PathBuf>) -> Result<Value, Failure> {
    let denied = || (403, DENIED.into());
    let path = path.canonicalize().map_err(|_| denied())?;
    if !allowed(&path, &roots) {
        return Err(denied());
    }
    let f = std::fs::File::open(&path).map_err(|_| denied())?;
    let stat = f.metadata().map_err(|_| denied())?;
    if !stat.is_file() {
        return Err(denied());
    }
    let large = || (413, "文件超过 16 MB 下载上限".to_string());
    if stat.len() > DOWNLOAD as u64 {
        return Err(large());
    }
    let mut buf = Vec::new();
    f.take((DOWNLOAD + 1) as u64)
        .read_to_end(&mut buf)
        .map_err(|_| denied())?;
    if buf.len() > DOWNLOAD {
        return Err(large());
    }
    Ok(json!({"data":STANDARD.encode(buf)}))
}
pub async fn download(bus: &HubBus, agent: &str, sid: &str, id: &str) -> Result<Value, Failure> {
    let path = bus
        .files
        .lookup(agent, sid, id)
        .ok_or((404, "文件引用已过期，请重新打开对话".to_string()))?;
    let mut roots = vec![storage(agent, sid)?];
    let s = session(bus, agent, sid).await?;
    if agent == "antigravity-cli" {
        if let Some(raw) = sid.strip_prefix("agy_").filter(|s| Uuid::try_parse(s).is_ok()) {
            roots.push(home()?.join(".gemini/antigravity-cli/brain").join(raw));
        }
    }
    let path = match path {
        Source::Local(p) => p,
        Source::Dsh { seq, index } => {
            return bus
                .call_rpc(
                    agent,
                    "readAttachment",
                    json!({"sessionId":sid,"seq":seq,"index":index}),
                )
                .await
        }
    };
    let mut workspace = s["cwd"].as_str().map(PathBuf::from);
    if workspace.is_none() {
        if let Some(wid) = s["workspaceId"].as_str() {
            let workspaces = bus.call_rpc(agent, "listWorkspaces", json!({})).await?;
            workspace = workspaces
                .as_array()
                .and_then(|ws| ws.iter().find(|w| w["id"] == wid))
                .and_then(|w| w["path"].as_str())
                .map(PathBuf::from);
        }
    }
    let workspace = workspace
        .filter(|p| p.is_absolute() && !p.to_string_lossy().replace('\\', "/").starts_with("//"));
    let path = if path.is_absolute() {
        path
    } else {
        workspace
            .as_ref()
            .ok_or((403, DENIED.to_string()))?
            .join(path)
    };
    roots.extend(workspace);
    match agent {
        "antigravity" => roots.push(
            std::env::var_os("ANTIGRAVITY_APP_DATA_DIR")
                .map(PathBuf::from)
                .unwrap_or(home()?.join(".gemini/antigravity"))
                .join("brain")
                .join(sid),
        ),
        "codex" => roots.push(
            std::env::var_os("CODEX_HOME")
                .map(PathBuf::from)
                .unwrap_or(home()?.join(".codex"))
                .join("generated_images")
                .join(sid),
        ),
        _ => {}
    }
    tokio::task::spawn_blocking(move || read(path, roots))
        .await
        .map_err(|_| (500, "读取附件失败".to_string()))?
}

fn media(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("image/png")
    } else if bytes.starts_with(b"\xff\xd8\xff") {
        Some("image/jpeg")
    } else if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP") {
        Some("image/webp")
    } else if bytes.starts_with(b"GIF89a") || bytes.starts_with(b"GIF87a") {
        Some("image/gif")
    } else {
        None
    }
}

pub fn markdown(path: &Path) -> Option<String> {
    let name = path
        .file_name()?
        .to_str()?
        .replace(['[', ']', '\\', '\n', '\r'], "_");
    let url = reqwest::Url::from_file_path(path).ok()?;
    Some(format!("[{name}](<{url}>)"))
}

fn stage(dir: PathBuf, body: Value) -> Result<Value, Failure> {
    let invalid = || (400, INVALID.to_string());
    let files = body["files"]
        .as_array()
        .filter(|f| (1..=6).contains(&f.len()))
        .ok_or_else(invalid)?;
    let mut total = 0;
    let mut decoded = Vec::new();
    for f in files {
        let name = f["name"]
            .as_str()
            .filter(|n| clean_name(n))
            .ok_or_else(invalid)?;
        let data = f["data"].as_str().ok_or_else(invalid)?;
        let bytes = STANDARD.decode(data).map_err(|_| invalid())?;
        total += bytes.len();
        if total > UPLOAD {
            return Err(invalid());
        }
        decoded.push((name, data, bytes));
    }
    let io = |_: std::io::Error| (500, "无法在主机上保存附件".to_string());
    std::fs::create_dir_all(&dir).map_err(io)?;
    let mut text = body["text"].as_str().unwrap_or("").trim().to_string();
    let mut items = Vec::new();
    for (name, data, bytes) in decoded {
        let target = dir.join(Uuid::new_v4().to_string());
        std::fs::create_dir(&target).map_err(io)?;
        let path = target.join(name);
        std::fs::File::create_new(&path)
            .map_err(io)?
            .write_all(&bytes)
            .map_err(io)?;
        if !text.is_empty() {
            text.push('\n');
        }
        text.push_str(&markdown(&path).ok_or_else(invalid)?);
        items.push(json!({"name":name,"path":path,"data":data,"mediaType":media(&bytes)}));
    }
    let mut args = json!({"text":text,"files":items});
    if body["confirmDesktopSettings"] == true {
        args["confirmDesktopSettings"] = Value::Bool(true);
    }
    Ok(args)
}

pub async fn send(bus: &HubBus, agent: &str, sid: &str, body: Value) -> Result<Value, Failure> {
    let dir = storage(agent, sid)?;
    let s = session(bus, agent, sid).await?;
    if s["running"] == true {
        return Err((409, "请等当前回复完成后再发送附件".into()));
    }
    let mut args = tokio::task::spawn_blocking(move || stage(dir, body))
        .await
        .map_err(|_| (500, "附件处理失败".to_string()))??;
    args["sessionId"] = json!(sid);
    if agent == "codex" {
        for f in args["files"].as_array_mut().unwrap() {
            f["data"] = Value::Null;
        }
    }
    bus.call_rpc(agent, "sendAttachments", args).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upload_to_download_is_session_scoped_and_preserves_duplicates() {
        let root = std::env::temp_dir().join(format!("roam-file-test-{}", Uuid::new_v4()));
        let data = STANDARD.encode(b"\x89PNG\r\n\x1a\nexample");
        let sent = stage(
            root.clone(),
            json!({"files":[
                {"name":"图片 (1).png","data":data},{"name":"图片 (1).png","data":"YWJj"}
            ]}),
        )
        .unwrap();
        assert_eq!(sent["files"][0]["mediaType"], "image/png");
        assert!(sent["files"][1]["mediaType"].is_null());
        let mut msg = json!({"seq":3,"blocks":[{"type":"text","text":sent["text"]}]});
        let index = FileIndex::default();
        index.decorate("codex", "s", &mut msg);
        let links = msg["blocks"][0]["files"].as_array().unwrap();
        assert_eq!(links.len(), 2);
        for (i, link) in links.iter().enumerate() {
            let id = link["id"].as_str().unwrap();
            assert!(index.lookup("codex", "other", id).is_none());
            assert!(index.lookup("antigravity", "s", id).is_none());
            let Some(Source::Local(path)) = index.lookup("codex", "s", id) else {
                panic!()
            };
            assert!(read(path.clone(), vec![root.join("other")]).is_err());
            assert_eq!(
                read(path.clone(), vec![root.clone()]).unwrap()["data"],
                sent["files"][i]["data"]
            );
            std::fs::remove_file(&path).unwrap();
            std::fs::remove_dir(path.parent().unwrap()).unwrap();
        }
        std::fs::remove_dir(root).unwrap();
    }

    #[test]
    fn rejects_unsafe_paths_credentials_and_oversized_files() {
        for name in [
            "../a",
            "foo\\bar.png",
            "C:evil",
            "a:stream",
            ".env",
            "NUL.txt",
            "bad\nname",
            "..",
        ] {
            assert!(!clean_name(name));
        }
        for target in [
            "//host/share/test.png",
            r"\\server\a\b.jpg",
            "https://example.com/a.png",
            "../bad.png",
            "%2e%2e/bad.txt",
            "file://server/file.png",
            "a.txt:bad",
            "x:folder/img.png",
            "目录:ads/a.txt",
            "C:/tmp/sub:stream/file.txt",
        ] {
            assert!(local_path(target).is_none(), "{target}");
        }
        assert_eq!(local_path("/C:/folder/图.png"), Some(PathBuf::from("C:/folder/图.png")));
        let base = std::env::temp_dir().canonicalize().unwrap();
        for hidden in [
            ".git/config",
            "x/.env",
            "my.key",
            "auth.json",
            "key.properties",
        ] {
            assert!(!allowed(&base.join(hidden), std::slice::from_ref(&base)));
        }
        assert!(storage("codex", "../other").is_err());
        assert!(stage(base.clone(), json!({"files":[{"name":"a.bin","data":"?"}]})).is_err());
        assert!(stage(
            base,
            json!({"files":[{"name":"a.bin","data":STANDARD.encode(vec![0u8;UPLOAD+1])}]})
        )
        .is_err());
    }

    #[test]
    fn dsh_references_use_original_sequence_and_cannot_be_injected_into_codex() {
        let index = FileIndex::default();
        let mut msg =
            json!({"seq":34,"blocks":[{"type":"text","text":"[image.png](roam-dsh:2/image.png)"}]});
        index.decorate("codex", "s", &mut msg);
        assert!(msg["blocks"][0]["files"].is_null());
        index.decorate("deepseek-harness", "s", &mut msg);
        let id = msg["blocks"][0]["files"][0]["id"].as_str().unwrap();
        assert!(matches!(
            index.lookup("deepseek-harness", "s", id),
            Some(Source::Dsh { seq: 34, index: 2 })
        ));
    }
}
