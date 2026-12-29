use super::*;

// Preserve the public mobile ID. Antigravity expects only the UUID on the local backend.
pub(super) fn restore_ids(rows: &mut [BridgeSessionSummary], projects: &[BridgeWorkspace]) {
    for row in rows {
        let Some(id) = row.workspace_id.as_deref() else { continue };
        if let Some(w) = projects.iter().find(|w| w.id.strip_prefix("custom-") == Some(id)) {
            row.workspace_id = Some(w.id.clone());
        }
    }
}

fn verified(result: &Value, id: &str, uri: &str) -> bool {
    let Some([project]) = result["projects"].as_array().map(Vec::as_slice) else { return false };
    let Some([resource]) = project["projectResources"]["resources"].as_array().map(Vec::as_slice) else {
        return false;
    };
    project["id"] == id && project["archived"] != true &&
        matches!(project["backendType"].as_str(), None | Some("BACKEND_TYPE_LOCAL")) &&
        resource["folderUri"] == uri
}

impl AntigravityAdapterState {
    pub(super) async fn local_project_binding(
        &self, workspace: Option<&str>,
    ) -> Result<Option<(LocalConnection, String)>, String> {
        let Some(key) = workspace.filter(|w| w.starts_with("custom-")) else { return Ok(None) };
        let invalid = "无法核对反重力项目目录，未发送，请刷新项目";
        let id = uuid::Uuid::parse_str(&key[7..]).map_err(|_| invalid)?.to_string();
        let ws = self.last_workspaces.read().await.get(key).cloned().ok_or(invalid)?;
        let path = PathBuf::from(&ws.path);
        if !path.is_absolute() || !path.is_dir() {
            return Err(invalid.into());
        }
        let uri = reqwest::Url::from_file_path(path).map_err(|_| invalid)?.to_string();
        let conn = self.require_connection().await?;
        let read = || self.call_connect(&conn, LANGUAGE_SERVICE, "ReadProjects",
            json!({"ids":[id]}), Duration::from_secs(2));
        let mut result = read().await?;
        if result["notFoundIds"] == json!([id]) && result.get("projects").is_none()
            && result.get("failedIds").is_none() {
            // Never grant permissions or register a remote backend. Only an explicit
            // not-found allows creation. A lost response is not a reason to retry.
            self.call_connect(&conn, LANGUAGE_SERVICE, "CreateProject", json!({
                "backend":"BACKEND_TYPE_LOCAL",
                "project":{"id":id, "name":ws.title, "isWorkspaceOnly":true,
                    "projectResources":{"resources":[{"folderUri":uri}]}}
            }), Duration::from_secs(4)).await?;
            result = read().await?;
        }
        if !verified(&result, &id, &uri) {
            return Err(invalid.into());
        }
        Ok(Some((conn, id)))
    }
}
