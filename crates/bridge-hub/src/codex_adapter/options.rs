use super::*;

#[derive(Clone, Default)]
pub(super) struct Selection {
    model: Option<String>,
    effort: Option<String>,
    permission: Option<String>,
}

fn catalog_model(model: &Value) -> Option<Value> {
    let id = model["model"].as_str().filter(|id| !id.is_empty())?;
    if model["hidden"] == true {
        return None;
    }
    let efforts: Vec<_> = model["supportedReasoningEfforts"]
        .as_array().into_iter().flatten()
        .filter_map(|v| v["reasoningEffort"].as_str())
        .filter(|s| !s.is_empty()).collect();
    Some(json!({
        "provider":"codex", "model":id,
        "label":model["displayName"].as_str().unwrap_or(id),
        "recommended":model["isDefault"] == true,
        "efforts":efforts, "defaultEffort":model["defaultReasoningEffort"]
    }))
}

fn selected_effort(params: &Value, model: &Value) -> Result<Option<String>, String> {
    let Some(value) = params.get("effort") else { return Ok(None) };
    if !value.is_string() || !model["efforts"].as_array().is_some_and(|rows| rows.contains(value)) {
        return Err("该模型不支持所选思考强度，请刷新".into());
    }
    Ok(value.as_str().map(String::from))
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
        if self.model == accepted.model && self.effort == accepted.effort {
            self.model = None;
            self.effort = None;
        }
        if self.permission == accepted.permission {
            self.permission = None;
        }
        self.model.is_none() && self.permission.is_none()
    }

    pub(super) fn apply(&self, turn: &mut Value) -> Result<(), String> {
        if let Some(model) = &self.model {
            turn["model"] = json!(model);
            if let Some(effort) = &self.effort {
                turn["effort"] = json!(effort);
            }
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
                if let Some(row) = catalog_model(model) {
                    result.push(row);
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
            let effort = if pending.model.is_some() {
                pending.effort
            } else {
                settings["reasoningEffort"].as_str().map(String::from)
            };
            let current = pending
                .model
                .or_else(|| settings["model"].as_str().map(String::from))
                .or_else(|| session.and_then(|s| s.model));
            return Ok(json!({
                "models": models.as_ref().ok().cloned().unwrap_or_default(),
                "modelError":models.err(), "permissions":presets(),
                "permission":pending.permission.or_else(|| read_permission(&settings)),
                "current":current.map(|model| json!({"provider":"codex","model":model,"effort":effort})),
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
            let row = self.models().await?.into_iter()
                .find(|m| m["model"] == model && m["provider"] == params["provider"])
                .ok_or("Codex 模型已不可用，请刷新")?;
            let effort = selected_effort(&params, &row)?;
            let mut selections = self.selections.write().await;
            let choice = selections.entry(id.into()).or_default();
            choice.model = Some(model.into());
            choice.effort = effort;
            Ok(json!({"selected":{"provider":"codex","model":model,"effort":choice.effort},"deferred":true}))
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
            effort: None,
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
    fn reasoning_is_scoped_to_the_catalog_model_and_turn() {
        let row = catalog_model(&json!({
            "model":"astra","defaultReasoningEffort":"medium",
            "supportedReasoningEfforts":[{"reasoningEffort":"medium"},{"reasoningEffort":"xhigh"}]
        })).unwrap();
        assert_eq!(row["efforts"], json!(["medium","xhigh"]));
        assert_eq!(row["defaultEffort"], "medium");
        assert!(selected_effort(&json!({"effort":"max"}), &row).is_err());
        assert!(selected_effort(&json!({"effort":4}), &row).is_err());
        assert_eq!(selected_effort(&json!({}), &row).unwrap(), None);
        let accepted = Selection {
            model: Some("astra".into()),
            effort: selected_effort(&json!({"effort":"xhigh"}), &row).unwrap(),
            ..Default::default()
        };
        let mut turn = json!({});
        accepted.apply(&mut turn).unwrap();
        assert_eq!(turn, json!({"model":"astra","effort":"xhigh"}));
        let mut pending = accepted.clone();
        pending.effort = Some("medium".into());
        assert!(!pending.consume(&accepted));
        assert_eq!(pending.model, accepted.model);
        assert_eq!(pending.effort.as_deref(), Some("medium"));
        let latest = pending.clone();
        assert!(pending.consume(&latest));
        assert!(pending.effort.is_none());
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
                effort: None,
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
