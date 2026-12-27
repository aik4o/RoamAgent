use super::*;

fn catalog(models: &Value) -> Vec<Value> {
    let response = &models["response"];
    let mut seen = HashSet::new();
    let mut options = Vec::new();
    let mut add = |id: &str| {
        if id.trim().is_empty() || !seen.insert(id.to_string()) {
            return;
        }
        let name = response["models"][id]["displayName"].as_str().unwrap_or(id);
        options.push(json!({"provider":"antigravity","model":id,"label":name}));
    };
    for sort in response["agentModelSorts"].as_array().into_iter().flatten() {
        for group in sort["groups"].as_array().into_iter().flatten() {
            for id in group["modelIds"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
            {
                if response["models"][id].is_object() {
                    add(id);
                }
            }
        }
    }
    if let Some(id) = response["defaultAgentModelId"].as_str() {
        add(id);
    }
    options
}

// Only the language service exposes the conversation-level override. Never
// send permission settings to a project or account endpoint.
const PRESETS: &[(&str, &str, &str, &str)] = &[
    (
        "inherit",
        "AGENT_PERMISSION_PRESET_UNSPECIFIED",
        "跟随默认设置",
        "清除本对话的覆盖值，使用桌面端的默认权限。",
    ),
    (
        "request-review",
        "AGENT_PERMISSION_PRESET_REQUEST_REVIEW",
        "请求审核",
        "需要授权的操作由你审核后执行。",
    ),
    (
        "auto",
        "AGENT_PERMISSION_PRESET_AUTO",
        "自动判断",
        "由反重力评估操作风险，部分操作可能自动执行。",
    ),
    (
        "turbo",
        "AGENT_PERMISSION_PRESET_TURBO",
        "始终继续（Turbo）",
        "允许自动执行命令和修改文件，可能无需逐次确认。",
    ),
];

impl AntigravityAdapterState {
    async fn read_preset(&self, conn: &LocalConnection, id: &str) -> Result<&'static str, String> {
        let summaries = self
            .call_connect(
                conn,
                LANGUAGE_SERVICE,
                "GetAllCascadeTrajectories",
                json!({}),
                Duration::from_secs(4),
            )
            .await?;
        let entry = &summaries["trajectorySummaries"][id];
        if !entry.is_object() || entry["annotations"]["archived"] == true {
            return Err("未找到反重力原对话，请刷新".into());
        }
        if entry["status"] != "CASCADE_RUN_STATUS_IDLE" {
            return Err("请等对话空闲后再切换权限".into());
        }
        let value = &entry["annotations"]["permissionPreset"];
        if value.is_null() {
            return Ok("inherit");
        }
        PRESETS
            .iter()
            .find(|p| value == p.1)
            .map(|p| p.0)
            .ok_or_else(|| "反重力返回了无法识别的权限预设，请在桌面端核对".into())
    }

    async fn select_permission(
        &self,
        conn: &LocalConnection,
        id: &str,
        params: &Value,
    ) -> Result<Value, String> {
        let preset = PRESETS
            .iter()
            .find(|p| params["preset"] == p.0)
            .ok_or("未知的反重力权限预设")?;
        {
            let sessions = self.last_sessions.read().await;
            let session = sessions
                .get(id)
                .filter(|s| !s.archived)
                .ok_or("对话不存在，请刷新")?;
            if session.running {
                return Err("请等当前回复结束后再切换".into());
            }
        }
        self.read_preset(conn, id).await?;
        if &self.require_connection().await? != conn {
            return Err("反重力服务已切换，权限未修改，请刷新".into());
        }
        let unknown = "无法核验反重力对话权限，请先刷新核对";
        let receipt = self.call_connect(conn, LANGUAGE_SERVICE, "UpdateConversationAnnotations",
            json!({"cascadeIds":[id],"mergeAnnotations":true,"annotations":{"permissionPreset":preset.1}}),
            Duration::from_secs(5),
        ).await.map_err(|err| format!("{err}，{unknown}"))?;
        if receipt != json!({})
            || self.read_preset(conn, id).await.as_deref() != Ok(preset.0)
            || &self.require_connection().await? != conn
        {
            return Err(unknown.into());
        }
        Ok(json!({"preset": preset.0}))
    }

    pub(super) async fn options(&self, method: &str, params: Value) -> Result<Value, String> {
        let id = params["sessionId"].as_str().unwrap_or_default();
        if !id.is_empty() && uuid::Uuid::try_parse(id).is_err() {
            return Err("Antigravity 对话 ID 无效".into());
        }
        let conn = self.require_connection().await?;
        if method == "selectPermission" {
            return self.select_permission(&conn, id, &params).await;
        }
        let catalog_result = self
            .call_connect(
                &conn,
                LANGUAGE_SERVICE,
                "GetAvailableModels",
                json!({}),
                Duration::from_secs(4),
            )
            .await;
        let (res, model_error) = match catalog_result {
            Ok(res) => (res, None),
            Err(err) if method == "getSessionOptions" => (Value::Null, Some(err)),
            Err(err) => return Err(err),
        };
        let models = catalog(&res);
        if method == "selectModel" {
            let model = params["model"].as_str().ok_or("缺少模型")?;
            let sessions = self.last_sessions.read().await;
            let session = sessions.get(id).ok_or("对话不存在，请刷新")?;
            if session.running {
                return Err("请等当前回复结束后再切换".into());
            }
            if params["provider"] != "antigravity" || !models.iter().any(|m| m["model"] == model) {
                return Err("反重力模型不可用，请刷新".into());
            }
            self.selected_models
                .write()
                .await
                .insert(id.into(), model.into());
            return Ok(
                json!({"selected":{"provider":"antigravity","model":model},"deferred":true}),
            );
        }
        let current = self
            .selected_models
            .read()
            .await
            .get(id)
            .cloned()
            .or_else(|| {
                res.pointer("/response/defaultAgentModelId")?
                    .as_str()
                    .map(String::from)
            });
        let mut result = json!({"models":models,"current":current.map(|m| json!({"provider":"antigravity","model":m}))});
        if method == "getSessionOptions" {
            result["modelError"] = json!(model_error);
            result["modelDeferred"] = json!(true);
            if !id.is_empty() {
                match self.read_preset(&conn, id).await {
                    Ok(preset) => result["permission"] = json!(preset),
                    Err(err) => {
                        result["permissionError"] = json!(err);
                        result["permissions"] = json!([]);
                        return Ok(result);
                    }
                }
            }
            result["permissions"] = Value::Array(
                PRESETS
                    .iter()
                    .map(|p| {
                        json!({
                            "value":p.0,"name":p.2,"description":p.3
                        })
                    })
                    .collect(),
            );
        }
        Ok(result)
    }

    pub(super) async fn plan_model(&self, id: &str, res: &Value) -> Result<String, String> {
        if let Some(model) = self.selected_models.read().await.get(id).cloned() {
            if !catalog(res).iter().any(|m| m["model"] == model) {
                return Err("所选模型已不可用，消息未发送，请重新选择模型".into());
            }
            return Ok(model);
        }
        res.pointer("/response/defaultAgentModelId")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .ok_or_else(|| "Antigravity 未返回默认模型，消息未发送".into())
    }
}
