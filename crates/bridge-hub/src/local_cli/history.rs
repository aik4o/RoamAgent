//! Local, read-only discovery of native Claude Code and Pi sessions.
//! The only mutation here is a user-requested move to the Hub's trash.
use super::*;
use crate::antigravity_adapter::parse_iso_to_ms;
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::Path;

#[derive(Clone)]
pub struct Entry {
    pub summary: Value,
    pub path: Option<PathBuf>,
    pub count: usize,
    pub size: u64,
}
pub fn stamp(path: &Path) -> (i64, u64) {
    let Ok(m) = path.metadata() else {
        return (0, 0);
    };
    (
        m.modified()
            .ok()
            .and_then(|v| v.duration_since(UNIX_EPOCH).ok())
            .map_or(0, |v| v.as_millis() as i64),
        m.len(),
    )
}
pub fn root(agent: &str) -> Result<PathBuf, String> {
    let home = home()?;
    if agent == CC {
        Ok(std::env::var_os("CLAUDE_CONFIG_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".claude"))
            .join("projects"))
    } else {
        Ok(std::env::var_os("PI_CODING_AGENT_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".pi/agent"))
            .join("sessions"))
    }
}
pub fn message_text(m: &Value) -> String {
    if let Some(s) = m["content"].as_str() {
        return s.to_owned();
    }
    m["content"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|b| b["type"] == "text")
        .filter_map(|b| b["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n")
}
fn read(agent: &str, path: &Path) -> Option<(Entry, Vec<Value>)> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.is_file() || meta.len() > 128 * 1024 * 1024 {
        return None;
    }
    let mut id = None;
    let mut cwd = None;
    let mut name = None;
    let mut model = None;
    let mut chain = HashMap::new();
    let mut tail = None;
    let mut entries = Vec::new();
    let mut edits = HashMap::new();
    for line in BufReader::new(fs::File::open(path).ok()?)
        .lines()
        .map_while(Result::ok)
    {
        let Ok(row) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let ty = row["type"].as_str().unwrap_or_default();
        if row["isSidechain"] == true {
            continue;
        }
        if agent == CC {
            if id.is_none() {
                id = row["sessionId"].as_str().map(String::from);
            }
            if ty == "custom-title" {
                name = row["customTitle"].as_str().map(String::from);
            }
        } else if ty == "session" {
            id = row["id"].as_str().map(String::from);
        }
        if cwd.is_none() {
            cwd = row["cwd"]
                .as_str()
                .filter(|p| Path::new(p).is_absolute())
                .map(String::from);
        }
        let node = row[if agent == PI { "id" } else { "uuid" }]
            .as_str()
            .map(String::from);
        if let Some(n) = &node {
            chain.insert(
                n.clone(),
                row[if agent == PI {
                    "parentId"
                } else {
                    "parentUuid"
                }]
                .as_str()
                .map(String::from),
            );
            tail = node.clone();
        }
        if ty == "session_info" {
            name = row["name"].as_str().map(String::from);
        }
        if agent == PI && ty == "context_edit" {
            if let Some(target) = row["targetId"].as_str() {
                edits
                    .entry(target.to_string())
                    .or_insert_with(Vec::new)
                    .push((node, row["replacement"].clone()));
            }
            continue;
        }
        if !matches!(ty, "message" | "user" | "assistant") || row["isMeta"] == true {
            continue;
        }
        let m = &row["message"];
        let Some(role @ ("user" | "assistant")) = m["role"].as_str() else {
            continue;
        };
        if let Some(mid) = m["model"].as_str().filter(|v| !v.starts_with('<')) {
            model = Some(if agent == PI {
                format!("{}/{}", m["provider"].as_str().unwrap_or_default(), mid)
            } else {
                mid.to_owned()
            });
        }
        let text = message_text(m);
        if !text.trim().is_empty() {
            let timestamp = parse_iso_to_ms(row["timestamp"].as_str().unwrap_or_default());
            entries.push((node, role.to_string(), text, timestamp));
        }
    }
    let id = id?;
    let sid = uuid::Uuid::try_parse(&id).ok()?.to_string();
    if sid != id || !path.file_stem()?.to_str()?.ends_with(&sid) {
        return None;
    }
    let cwd = cwd?;
    let mut active = HashSet::new();
    while let Some(n) = tail {
        if !active.insert(n.clone()) {
            break;
        }
        tail = chain.remove(&n).flatten();
    }
    let mut messages = Vec::new();
    let mut preview = None;
    for (node, role, mut text, time) in entries {
        if let Some(n) = node {
            if agent == PI && !active.contains(&n) {
                continue;
            }
            if let Some((_, replacement)) = edits.get(&n).and_then(|v| {
                v.iter()
                    .rev()
                    .find(|(k, _)| k.as_ref().is_some_and(|id| active.contains(id)))
            }) {
                if replacement.is_null() {
                    continue;
                }
                text = replacement
                    .as_str()
                    .map(String::from)
                    .unwrap_or_else(|| message_text(replacement));
            }
        }
        if role == "user" && preview.is_none() {
            preview = Some(
                text.lines()
                    .next()
                    .unwrap_or("")
                    .chars()
                    .take(160)
                    .collect::<String>(),
            );
        }
        messages.push(json!({"seq":messages.len()+1,"time":time,"role":role,"blocks":[{"type":"text","text":text}]}));
    }
    let (time, size) = stamp(path);
    let title = name.or(preview).unwrap_or_else(|| "新对话".into());
    let mut entry = blank(agent, &sid, &cwd);
    entry.path = Some(path.to_owned());
    entry.size = size;
    entry.count = messages.len();
    entry.summary["updatedAt"] = json!(time);
    entry.summary["title"] = json!(title);
    entry.summary["blank"] = json!(messages.is_empty());
    entry.summary["model"] = json!(model);
    Some((entry, messages))
}
pub fn scan(
    agent: &str,
    previous: &HashMap<String, Entry>,
) -> Result<HashMap<String, Entry>, String> {
    let base = root(agent)?;
    let mut out = HashMap::new();
    if !base.exists() {
        return Ok(out);
    }
    let dirs = fs::read_dir(base).map_err(|e| e.to_string())?;
    for dir in dirs
        .flatten()
        .filter(|d| d.file_type().is_ok_and(|ty| ty.is_dir()))
    {
        let Ok(files) = fs::read_dir(dir.path()) else {
            continue;
        };
        for f in files
            .flatten()
            .filter(|f| f.file_type().is_ok_and(|ty| ty.is_file()))
        {
            let path = f.path();
            if path.extension().is_none_or(|e| e != "jsonl") {
                continue;
            }
            let Some(raw) = path
                .file_stem()
                .and_then(|v| v.to_str())
                .and_then(|v| v.rsplit('_').next())
            else {
                continue;
            };
            let id = key(agent, raw);
            if let Some(old) = previous.get(&id) {
                if old.path.as_ref() == Some(&path)
                    && stamp(&path) == (old.summary["updatedAt"].as_i64().unwrap_or(0), old.size)
                {
                    out.insert(id, old.clone());
                    continue;
                }
            }
            if let Some((entry, _)) = read(agent, &path) {
                out.insert(entry.summary["id"].as_str().unwrap().to_owned(), entry);
            }
        }
    }
    Ok(out)
}
pub fn messages(agent: &str, e: &Entry) -> Result<Vec<Value>, String> {
    let Some(p) = &e.path else { return Ok(vec![]) };
    let (item, msgs) = read(agent, p).ok_or("无法读取原对话，请刷新")?;
    if item.summary["id"] != e.summary["id"] {
        return Err("对话文件已变化".into());
    }
    Ok(msgs)
}
pub fn trash(agent: &str, e: &Entry) -> Result<(), String> {
    let Some(p) = &e.path else { return Ok(()) };
    if p.parent().and_then(Path::parent) != Some(root(agent)?.as_path())
        || p.is_symlink()
        || p.parent().is_none_or(Path::is_symlink)
        || stamp(p) != (e.summary["updatedAt"].as_i64().unwrap_or(0), e.size)
    {
        return Err("对话文件正在变化，请刷新后再操作".into());
    }
    let folder = home()?
        .join(".agent-bridge/session-trash")
        .join(agent)
        .join(uuid::Uuid::new_v4().to_string());
    fs::create_dir_all(&folder).map_err(|e| e.to_string())?;
    fs::rename(p, folder.join(p.file_name().ok_or("文件名无效")?))
        .map_err(|_| "对话文件正在使用或无法移动".to_string())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pi_follows_active_leaf_and_cc_keeps_native_id() {
        let tmp = std::env::temp_dir();
        let id = uuid::Uuid::new_v4().to_string();
        let p = tmp.join(format!("{id}.jsonl"));
        let write = |rows: Vec<Value>| {
            fs::write(
                &p,
                rows.iter()
                    .map(|r| r.to_string())
                    .collect::<Vec<_>>()
                    .join("\n"),
            )
            .unwrap()
        };
        write(vec![
            json!({"type":"session","id":id,"cwd":tmp}),
            json!({"type":"message","id":"a","message":{"role":"user","content":"one"}}),
            json!({"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":"excluded"}}),
            json!({"type":"message","id":"c","parentId":"a","message":{"role":"assistant","content":"retained"}}),
        ]);
        let (pi, items) = read(PI, &p).unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(items[1]["blocks"][0]["text"], "retained");
        write(vec![
            json!({"type":"user","sessionId":id,"cwd":tmp,"message":{"role":"user","content":"hello"}}),
        ]);
        let (cc, items) = read(CC, &p).unwrap();
        assert_ne!(cc.summary["id"], pi.summary["id"]);
        assert_eq!(items.len(), 1);
        fs::remove_file(p).unwrap();
    }
}
