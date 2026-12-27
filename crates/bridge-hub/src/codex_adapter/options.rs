use super::*;

#[derive(Clone, Default)]
pub(super) struct Selection {
    model: Option<String>,
    permission: Option<String>,
}

fn presets() -> Value {
    json!([
        {"value":"read-only", "name":"只读", "description":"禁止写入文件和联网，拒绝沙箱外操作。"},
        {"value":"workspace-write", "name":"项目内写入", "description":"允许写入项目与临时目录，禁止联网和沙箱外操作。"},
        {"value":"danger-full-access", "name":"完全访问", "description":"允许读写项目外文件、执行命令和联网，不再请求确认。"}
    ])
}

fn sandbox(preset: &str) -> Result<Value, String> {
    match preset {
        "read-only" => Ok(json!({"type":"readOnly","networkAccess":false})),
        "workspace-write" => Ok(json!({
            "type":"workspaceWrite","writableRoots":[],"networkAccess":false,
            "excludeTmpdirEnvVar":false,"excludeSlashTmp":false
        })),
        "danger-full-access" => Ok(json!({"type":"dangerFullAccess"})),
        _ => Err("未知的 Codex 权限预设".into()),
    }
}

fn read_permission(settings: &Value) -> Option<String> {
    if settings["approvalPolicy"] != "never" {
        return None;
    }
    let sandbox_policy = &settings["sandbox"];
    ["read-only", "workspace-write", "danger-full-access"]
        .into_iter()
        .find(|preset| sandbox(preset).as_ref().ok() == Some(sandbox_policy))
        .map(String::from)
}

impl Selection {
    // A second paired client can change either option while turn/start is in flight.
    pub(super) fn consume(&mut self, accepted: &Self) -> bool {
        if self.model == accepted.model {
            self.model = None;
        }
        if self.permission == accepted.permission {
            self.permission = None;
        }
        self.model.is_none() && self.permission.is_none()
    }

    pub(super) fn apply(&self, turn: &mut Value) -> Result<(), String> {
        if let Some(model) = &self.model {
            turn["model"] = json!(model);
        }
        if let Some(preset) = &self.permission {
            turn["sandboxPolicy"] = sandbox(preset)?;
            // Non-interactive Codex rejects out-of-sandbox actions instead of waiting for a prompt.
            turn["approvalPolicy"] = json!("never");
        }
        Ok(())
    }
}

impl CodexAdapterState {
    async fn models(&self) -> Result<Vec<Value>, String> {
        let mut result = Vec::new();
        let mut args = json!({"limit":100});
        for _ in 0..10 {
            let data = self.rpc_call("model/list", args.clone()).await?;
            for model in data["data"].as_array().ok_or("Codex 模型目录不可用")? {
                let Some(id) = model["model"].as_str().filter(|id| !id.is_empty()) else {
                    continue;
                };
                if model["hidden"] != true {
                    result.push(json!({
                        "provider":"codex", "model":id,
                        "label":model["displayName"].as_str().unwrap_or(id),
                        "recommended":model["isDefault"] == true
                    }));
                }
            }
            let Some(next) = data["nextCursor"].as_str().filter(|s| !s.is_empty()) else {
                break;
            };
            if args["cursor"] == next || result.len() >= 1000 {
                break;
            }
            args["cursor"] = json!(next);
        }
        Ok(result)
    }

    pub(super) async fn options(&self, method: &str, params: Value) -> Result<Value, String> {
        let sid = params["sessionId"].as_str();
        let id = sid.unwrap_or_default();
        if sid.is_some() && uuid::Uuid::try_parse(id).is_err() {
            return Err("Codex 对话 ID 无效".into());
        }
        if method == "getSessionOptions" {
            let models = self.models().await;
            let pending = self
                .selections
                .read()
                .await
                .get(id)
                .cloned()
                .unwrap_or_default();
            let session = self.last_sessions.read().await.get(id).cloned();
            // Opening the picker must never acquire Codex's exclusive writer.
            // Older app-servers omit sandbox details on thread/read. Leave those
            // unset rather than guessing from the global configuration.
            let settings = if session.as_ref().is_some_and(|s| !s.blank) {
                match self.rpc_call("thread/read", json!({"threadId":id,"includeTurns":false})).await {
                    Ok(res) if res["thread"]["id"] == id => res["thread"].clone(),
                    _ => Value::Null,
                }
            } else {
                Value::Null
            };
            let current = pending
                .model
                .or_else(|| settings["model"].as_str().map(String::from))
                .or_else(|| session.and_then(|s| s.model));
            return Ok(json!({
                "models": models.as_ref().ok().cloned().unwrap_or_default(),
                "modelError":models.err(), "permissions":presets(),
                "permission":pending.permission.or_else(|| read_permission(&settings)),
                "current":current.map(|model| json!({"provider":"codex","model":model})),
                "modelDeferred":true,"permissionDeferred":true
            }));
        }
        if id.is_empty()
            || (!self.loaded_threads.lock().await.contains(id)
                && !self.last_sessions.read().await.contains_key(id))
        {
            return Err("Codex 对话不存在，请刷新".into());
        }
        if self.running_threads.read().await.contains(id)
            || self
                .last_sessions
                .read()
                .await
                .get(id)
                .is_some_and(|s| s.running)
        {
            return Err("请等当前回复结束后再切换".into());
        }
        if method == "selectPermission" {
            let preset = params["preset"].as_str().ok_or("缺少权限预设")?;
            sandbox(preset)?;
            self.selections
                .write()
                .await
                .entry(id.into())
                .or_default()
                .permission = Some(preset.into());
            Ok(json!({"preset":preset,"deferred":true}))
        } else {
            let model = params["model"].as_str().ok_or("缺少模型")?;
            if params["provider"] != "codex"
                || !self.models().await?.iter().any(|m| m["model"] == model)
            {
                return Err("Codex 模型已不可用，请刷新".into());
            }
            self.selections
                .write()
                .await
                .entry(id.into())
                .or_default()
                .model = Some(model.into());
            Ok(json!({"selected":{"provider":"codex","model":model},"deferred":true}))
        }
    }

    pub(super) async fn forget_options(&self, id: &str) {
        self.selections.write().await.remove(id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn acknowledgement_keeps_a_newer_permission_and_drops_the_consumed_model() {
        let accepted = Selection {
            model: Some("a".into()),
            permission: Some("danger-full-access".into()),
        };
        let mut pending = accepted.clone();
        pending.permission = Some("read-only".into());
        assert!(!pending.consume(&accepted));
        assert!(pending.model.is_none());
        assert_eq!(pending.permission.as_deref(), Some("read-only"));
        let latest = pending.clone();
        assert!(pending.consume(&latest));
    }

    #[test]
    fn turns_inherit_unselected_fields_and_reject_unknown_presets() {
        let mut turn = json!({});
        Selection::default().apply(&mut turn).unwrap();
        assert_eq!(turn, json!({}));
        assert!(sandbox("full").is_err());
        for (id, kind) in [
            ("read-only", "readOnly"),
            ("workspace-write", "workspaceWrite"),
            ("danger-full-access", "dangerFullAccess"),
        ] {
            let s = Selection {
                permission: Some(id.into()),
                model: Some("terra".into()),
            };
            s.apply(&mut turn).unwrap();
            assert_eq!(turn["model"], "terra");
            assert_eq!(turn["approvalPolicy"], "never");
            assert_eq!(turn["sandboxPolicy"]["type"], kind);
            assert_eq!(
                read_permission(&json!({"sandbox":turn["sandboxPolicy"],"approvalPolicy":"never"}))
                    .as_deref(),
                Some(id)
            );
            assert!(read_permission(
                &json!({"sandbox":turn["sandboxPolicy"],"approvalPolicy":"on-request"})
            )
            .is_none());
        }
    }
}
