use super::*;

#[derive(Clone, Default, PartialEq)]
pub(super) struct ModelChoice {
    id: String,
    effort: Option<String>,
    persistent: bool,
    fast: Option<bool>,
}

#[derive(Clone, Default)]
pub(super) struct Selection {
    pub(super) model: Option<ModelChoice>,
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
    let fast = model["serviceTiers"].as_array().into_iter().flatten()
        .any(|tier| tier["id"] == "priority");
    Some(json!({
        "provider":"codex", "model":id,
        "supportsPersistent":efforts.contains(&"persistent"), "supportsFast":fast,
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

impl ModelChoice {
    fn parse(params: &Value, row: &Value) -> Result<Self, String> {
        let effort = selected_effort(params, row)?;
        let switch = |key: &str, capability: &str| -> Result<Option<bool>, String> {
            let Some(value) = params.get(key) else { return Ok(None) };
            if row[capability] != true || !value.is_boolean() {
                return Err(format!("该模型不支持所选 {key} 选项，请刷新"));
            }
            Ok(value.as_bool())
        };
        let persistent = switch("persistent", "supportsPersistent")?;
        // Older phones sent persistent as the only effort.
        let legacy = effort.as_deref() == Some("persistent");
        if legacy && persistent == Some(false) {
            return Err("持续模式与思考强度不一致".into());
        }
        Ok(Self {
            id: row["model"].as_str().ok_or("缺少模型")?.into(),
            effort: effort.filter(|_| !legacy),
            persistent: persistent.unwrap_or(legacy),
            fast: switch("fast", "supportsFast")?,
        })
    }

    fn receipt(&self) -> Value {
        let effort = self.effort.as_deref().or(self.persistent.then_some("persistent"));
        json!({"provider":"codex", "model":self.id, "effort":effort,
            "persistent":self.persistent, "fast":self.fast})
    }

    fn from_thread(id: String, settings: &Value, applied: Option<&Self>) -> Self {
        let last = applied.filter(|m| m.id == id);
        let raw = settings["reasoningEffort"].as_str();
        let persistent = raw.map_or_else(|| last.is_some_and(|m| m.persistent), |s| s == "persistent");
        let effort = raw.filter(|s| *s != "persistent").map(String::from)
            .or_else(|| last.and_then(|m| m.effort.clone()));
        // thread/read currently omits serviceTier. Keep the last accepted
        // choice for display only, never reapply it on an unrelated turn.
        let fast = settings.get("serviceTier").map(|s| s == "priority")
            .or_else(|| last.and_then(|m| m.fast));
        Self { id, effort, persistent, fast }
    }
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
    let sandbox_policy = settings.get("sandbox").or_else(|| settings.get("sandboxPolicy"))?;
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

    fn confirmed_by(&self, id: &str, result: &Value) -> bool {
        if result["thread"]["id"] != id {
            return false;
        }
        if let Some(model) = &self.model {
            let effort = if model.persistent { Some("persistent") } else { model.effort.as_deref() };
            if result["model"] != model.id
                || effort.is_some_and(|v| result["reasoningEffort"] != v)
                || match model.fast {
                    Some(true) => result["serviceTier"] != "priority",
                    Some(false) => !result.get("serviceTier").is_some_and(|s| s.is_null() || s == "default"),
                    None => false,
                }
            {
                return false;
            }
        }
        if let Some(preset) = &self.permission {
            if read_permission(result).as_ref() != Some(preset) {
                return false;
            }
        }
        true
    }

    pub(super) fn apply(&self, turn: &mut Value) -> Result<(), String> {
        if let Some(model) = &self.model {
            turn["model"] = json!(model.id);
            // Codex has one effort slot. Persistent temporarily supersedes
            // the remembered base effort, as in the desktop picker.
            if model.persistent {
                turn["effort"] = json!("persistent");
            } else if let Some(effort) = &model.effort {
                turn["effort"] = json!(effort);
            }
            if let Some(fast) = model.fast {
                turn["serviceTier"] = if fast { json!("priority") } else { Value::Null };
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

    // A snapshot for display only. Never feed a previously observed grant back
    // into a turn or use a different thread's defaults.
    pub(super) async fn remember_settings(&self, id: &str, settings: &Value) {
        let mut permissions = self.applied_permissions.write().await;
        if let Some(preset) = read_permission(settings) {
            permissions.insert(id.into(), preset);
        } else {
            permissions.remove(id);
        }
        drop(permissions);
        if let Some(model) = self.applied_models.write().await.get_mut(id) {
            if settings["model"] == model.id {
                model.fast = settings.get("serviceTier").map(|s| s == "priority");
            }
        }
    }

    // Only a loaded owner can change settings. A lookup must never resume a thread.
    async fn update_owner(&self, id: &str, choice: &Selection) -> Result<bool, String> {
        if self.connected_session(id).await.is_none_or(|s| s.blank) {
            return Ok(false);
        }
        let owner = self.ensure_rpc().await?;
        let state = owner.call("thread/read", json!({"threadId":id,"includeTurns":false})).await?;
        if state["thread"]["id"] != id {
            return Err("无法确认目标对话，请刷新".into());
        }
        match state["thread"]["status"]["type"].as_str() {
            Some("idle") => {}
            Some("active") => return Err("请等当前回复结束后再切换".into()),
            _ => return Ok(false),
        }
        self.write_settings(&owner, id, choice).await
    }

    pub(super) async fn write_settings(
        &self, owner: &CodexRpcClient, id: &str, choice: &Selection,
    ) -> Result<bool, String> {
        let mut request = json!({"threadId":id});
        choice.apply(&mut request)?;
        if let Err(error) = owner.call("thread/settings/update", request).await {
            if error.contains("unknown method") || error.contains("method not found") {
                return Ok(false);
            }
            return Err(error);
        }
        // The write succeeded on this connection. Only now read back the full
        // effective settings from the same instance. Never retry a lost write.
        let result = owner.call("thread/resume", json!({"threadId":id,"excludeTurns":true})).await?;
        if !choice.confirmed_by(id, &result) {
            return Err("电脑未确认所选设置，请刷新原对话核对".into());
        }
        self.remember_settings(id, &result).await;
        Ok(true)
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
            let session = self.connected_session(id).await;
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
            let known_permission = if settings.get("sandbox").is_some() {
                read_permission(&settings)
            } else if settings["status"]["type"] == "idle" {
                self.applied_permissions.read().await.get(id).cloned()
            } else {
                None
            };
            let applied = self.applied_models.read().await.get(id).cloned();
            let current = pending.model.or_else(|| {
                let model = settings["model"].as_str().map(String::from)
                    .or_else(|| applied.as_ref().map(|m| m.id.clone()))
                    .or_else(|| session.and_then(|s| s.model))?;
                Some(ModelChoice::from_thread(model, &settings, applied.as_ref()))
            });
            return Ok(json!({
                "models": models.as_ref().ok().cloned().unwrap_or_default(),
                "modelError":models.err(), "permissions":presets(),
                "permission":pending.permission.or(known_permission),
                "current":current.map(|model| model.receipt()),
                "modelDeferred":true,"permissionDeferred":true
            }));
        }
        let _writer = self.lock_writer(id).await;
        let session = self.connected_session(id).await;
        if id.is_empty() || (!self.loaded_threads.lock().await.contains(id) && session.is_none())
        {
            return Err("Codex 对话不存在，请刷新".into());
        }
        if self.running_threads.read().await.contains(id)
            || session.is_some_and(|s| s.running)
        {
            return Err("请等当前回复结束后再切换".into());
        }
        let mut choice = Selection::default();
        let mut receipt = if method == "selectPermission" {
            let preset = params["preset"].as_str().ok_or("缺少权限预设")?;
            sandbox(preset)?;
            choice.permission = Some(preset.into());
            json!({"preset":preset})
        } else {
            let model = params["model"].as_str().ok_or("缺少模型")?;
            let row = self.models().await?.into_iter()
                .find(|m| m["model"] == model && m["provider"] == params["provider"])
                .ok_or("Codex 模型已不可用，请刷新")?;
            let selected = ModelChoice::parse(&params, &row)?;
            let receipt = selected.receipt();
            choice.model = Some(selected);
            json!({"selected":receipt})
        };
        let applied = self.update_owner(id, &choice).await?;
        receipt["deferred"] = json!(!applied);
        receipt["appliedToOwner"] = json!(applied);
        if applied {
            if let Some(model) = &choice.model {
                self.applied_models.write().await.insert(id.into(), model.clone());
            }
        }
        let mut selections = self.selections.write().await;
        let pending = selections.entry(id.into()).or_default();
        if choice.model.is_some() {
            pending.model = if applied { None } else { choice.model };
        } else {
            pending.permission = if applied { None } else { choice.permission };
        }
        if pending.model.is_none() && pending.permission.is_none() {
            selections.remove(id);
        }
        Ok(receipt)
    }

    pub(super) async fn forget_options(&self, id: &str) {
        self.selections.write().await.remove(id);
        self.applied_models.write().await.remove(id);
        self.applied_permissions.write().await.remove(id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn acknowledgement_keeps_a_newer_permission_and_drops_the_consumed_model() {
        let accepted = Selection {
            model: Some(ModelChoice { id:"a".into(), ..Default::default() }),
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
            model: Some(ModelChoice::parse(&json!({"effort":"xhigh"}), &row).unwrap()),
            ..Default::default()
        };
        let mut turn = json!({});
        accepted.apply(&mut turn).unwrap();
        assert_eq!(turn, json!({"model":"astra","effort":"xhigh"}));
        let mut pending = accepted.clone();
        pending.model.as_mut().unwrap().effort = Some("medium".into());
        assert!(!pending.consume(&accepted));
        assert_eq!(pending.model.as_ref().unwrap().effort.as_deref(), Some("medium"));
        let latest = pending.clone();
        assert!(pending.consume(&latest));
        assert!(pending.model.is_none());
    }

    #[test]
    fn persistent_remembers_high_while_fast_is_independent() {
        let row = catalog_model(&json!({
            "model":"astra","serviceTiers":[{"id":"priority","name":"Fast"}],
            "supportedReasoningEfforts":[{"reasoningEffort":"high"},{"reasoningEffort":"persistent"}]
        })).unwrap();
        let on = ModelChoice::parse(&json!({"effort":"high","persistent":true,"fast":true}), &row).unwrap();
        let receipt = on.receipt();
        assert_eq!(receipt["effort"], "high");
        assert_eq!(receipt["persistent"], true);
        assert_eq!(receipt["fast"], true);
        let accepted = Selection { model:Some(on.clone()), ..Default::default() };
        let mut turn = json!({});
        accepted.apply(&mut turn).unwrap();
        assert_eq!(turn, json!({"model":"astra","effort":"persistent","serviceTier":"priority"}));
        let mut restored = ModelChoice::from_thread("astra".into(), &json!({"reasoningEffort":"persistent"}), Some(&on));
        assert_eq!(restored.receipt(), receipt);
        restored.persistent = false;
        restored.fast = Some(false);
        let mut newer = Selection { model:Some(restored), ..Default::default() };
        assert!(!newer.consume(&accepted));
        newer.apply(&mut turn).unwrap();
        assert_eq!(turn, json!({"model":"astra","effort":"high","serviceTier":null}));
        let other = ModelChoice::from_thread("other".into(), &json!({}), Some(&on));
        assert!(!other.persistent && other.fast.is_none() && other.effort.is_none());
        let legacy = ModelChoice::parse(&json!({"effort":"persistent"}), &row).unwrap();
        assert!(legacy.persistent && legacy.fast.is_none());
        assert_eq!(legacy.receipt()["effort"], "persistent");
        let basic = catalog_model(&json!({"model":"basic"})).unwrap();
        for bad in [json!({"fast":true}),json!({"persistent":true})] {
            assert!(ModelChoice::parse(&bad, &basic).is_err());
        }
        assert!(ModelChoice::parse(&json!({"fast":"true"}), &row).is_err());
        assert!(ModelChoice::parse(&json!({"persistent":1}), &row).is_err());
    }

    #[test]
    fn owner_receipt_must_match_the_exact_thread_and_requested_controls() {
        let selected = Selection {
            model: Some(ModelChoice {
                id:"astra".into(), effort:Some("high".into()), persistent:true, fast:Some(false)
            }),
            permission: Some("read-only".into()),
        };
        let receipt = json!({"thread":{"id":"a"},"model":"astra","reasoningEffort":"persistent",
            "serviceTier":"default","sandbox":sandbox("read-only").unwrap(),"approvalPolicy":"never"});
        assert!(selected.confirmed_by("a", &receipt));
        assert!(!selected.confirmed_by("b", &receipt));
        for (key,value) in [
            ("model", json!("other")), ("reasoningEffort",json!("high")),
            ("serviceTier",json!("priority")), ("approvalPolicy",json!("on-request")),
            ("sandbox",sandbox("danger-full-access").unwrap()),
        ] {
            let mut wrong = receipt.clone();
            wrong[key] = value;
            assert!(!selected.confirmed_by("a", &wrong));
        }
        let mut missing = receipt;
        missing.as_object_mut().unwrap().remove("serviceTier");
        assert!(!selected.confirmed_by("a", &missing));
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
                model: Some(ModelChoice { id:"terra".into(), ..Default::default() }),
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
