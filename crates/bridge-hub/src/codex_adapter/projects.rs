use super::*;

// Do not turn a partial page into "deleted" events in the next poll.
async fn pages<F, Fut>(mut params: Value, mut fetch: F) -> Result<Vec<Value>, String>
where
    F: FnMut(Value) -> Fut,
    Fut: std::future::Future<Output = Result<Value, String>>,
{
    let mut rows = Vec::new();
    let mut cursors = HashSet::new();
    loop {
        let mut page = fetch(params.clone()).await?;
        rows.append(page["data"].as_array_mut().ok_or("Codex 列表格式异常")?);
        match &page["nextCursor"] {
            Value::Null => break,
            Value::String(next) if next.is_empty() => break,
            Value::String(next) if cursors.insert(next.clone()) => params["cursor"] = json!(next),
            _ => return Err("Codex 列表分页异常".into()),
        }
    }
    Ok(rows)
}

fn native_project(row: &Value) -> Result<CodexLocalProject, String> {
    let id = row["id"].as_str().filter(|id| !id.is_empty()).ok_or("缺少项目 ID")?;
    let timestamp = |value: &Value| {
        epoch_ms_to_iso(value.as_i64().filter(|v| *v > 0).map(normalize_ts_ms).unwrap_or(0))
    };
    Ok(CodexLocalProject {
        id: id.to_owned(),
        name: row["name"].as_str().unwrap_or(id).to_owned(),
        root_paths: row["roots"].as_array().ok_or("缺少项目目录")?.iter()
            .filter_map(|root| root["path"].as_str().map(str::to_owned)).collect(),
        created_at: timestamp(&row["createdAt"]),
        updated_at: timestamp(&row["updatedAt"]),
    })
}

fn root_key(p: &CodexLocalProject) -> Vec<String> {
    let mut paths: Vec<_> = p.root_paths.iter().map(|r| normalize_path_key(r))
        .filter(|r| !r.is_empty()).collect();
    paths.sort();
    paths.dedup();
    paths
}

impl CodexGlobalState {
    fn merge_native_projects(&mut self, native: Vec<CodexLocalProject>) {
        // Migrated projects have new IDs. Retain the old phone ID for drafts and
        // collapsed groups only when the complete root set identifies one project.
        let mut legacy_roots = HashMap::new();
        for (i, p) in self.projects.iter().enumerate() {
            let key = root_key(p);
            if !key.is_empty() {
                legacy_roots.entry(key).and_modify(|v| *v = None).or_insert(Some(i));
            }
        }
        let mut used = HashSet::new();
        for mut p in native {
            let id = p.id.clone();
            if self.native_projects.contains_key(&id) { continue; }
            let previous = self.projects.iter().position(|old| old.id == id)
                .or_else(|| legacy_roots.remove(&root_key(&p)).flatten());
            if let Some(i) = previous.filter(|&i| used.insert(i)) {
                p.id = self.projects[i].id.clone();
                self.native_projects.insert(id, p.id.clone());
                self.projects[i] = p;
            } else {
                self.native_projects.insert(id.clone(), id);
                self.projects.push(p);
            }
        }
    }
}

impl CodexAdapterState {
    pub(super) async fn project_state(&self) -> CodexGlobalState {
        let mut state = load_codex_global_state();
        let result = pages(json!({"limit":100}), |params| self.rpc_call("project/list", params))
            .await.and_then(|rows| rows.iter().map(native_project).collect::<Result<Vec<_>, _>>());
        let native = match result {
            Ok(projects) => {
                *self.native_project_cache.write().await = projects.clone();
                projects
            }
            // Older servers have no project/list. On transient errors retain the
            // last complete response, including projects with no member threads.
            Err(_) => self.native_project_cache.read().await.clone(),
        };
        state.merge_native_projects(native);
        state
    }

    pub(super) async fn thread_pages(&self, sources: &[&str]) -> Result<Vec<Value>, String> {
        let params = json!({
            "limit":100, "archived":false, "sourceKinds":sources, "useStateDbOnly":true
        });
        pages(params, |p| self.rpc_call("thread/list", p)).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn lists_all_pages_and_rejects_cursor_loops() {
        let mut calls = 0;
        let result = pages(json!({"limit":100,"archived":false}), |p| {
            calls += 1;
            assert_eq!(p["archived"], false);
            let page = match calls {
                1 => json!({"data":(0..100).collect::<Vec<_>>(),"nextCursor":"next"}),
                _ => {
                    assert_eq!(p["cursor"], "next");
                    json!({"data":[100]})
                }
            };
            std::future::ready(Ok(page))
        }).await.unwrap();
        assert_eq!(result.len(), 101);
        assert!(pages(json!({}), |_| std::future::ready(Ok(json!({
            "data":[], "nextCursor":"same"
        })))).await.is_err());
    }

    fn project(id: &str, path: &str) -> CodexLocalProject {
        native_project(&json!({
            "id":id, "name":"Same name", "roots":[{"path":path}], "updatedAt":1711111111
        })).unwrap()
    }

    #[test]
    fn keeps_empty_projects_and_resolves_both_generations_of_ids() {
        let mut state = CodexGlobalState::default();
        state.projects.push(project("old", "C:/work/"));
        state.thread_to_project.insert("first".into(), "old".into());
        state.merge_native_projects(vec![
            project("native", r"\\?\C:\work"),
            project("child", r"C:\work\sub"),
            project("empty", "D:/work"),
            project("empty", "D:/work"),
        ]);
        assert_eq!(state.projects.len(), 3);
        let summary = |id: &str, pid: Option<&str>| {
            thread_value_to_summary(&json!({
                "id":id, "projectId":pid, "cwd":"C:/work/sub/src", "recencyAt":1711111111
            }), &state, &HashMap::new(), &HashSet::new()).unwrap()
        };
        assert_eq!(summary("first", None).workspace_id.as_deref(), Some("old"));
        assert_eq!(summary("first", Some("child")).workspace_id.as_deref(), Some("child"));
        assert_eq!(summary("second", Some("native")).workspace_id.as_deref(), Some("old"));
        let child = summary("third", None);
        assert_eq!(child.workspace_id.as_deref(), Some("child"));
        assert_eq!(match_workspace_id("fourth", None, Some("C:/worker"), &state, &HashMap::new()), None);
        let ws = CodexAdapterState::list_workspaces_with_sessions(state, &[child]);
        assert!(ws.iter().any(|w| w.id == "empty" && w.session_ids.is_empty()));
        assert!(ws.iter().any(|w| w.id == "child" && w.session_ids == ["third"]));
    }
}
