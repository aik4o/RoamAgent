use super::*;
use futures_util::{stream, StreamExt};

const SIDE_QUESTION: &str = "CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION";

fn side_ids<'a>(summaries: &'a Value, parent: &'a str) -> impl Iterator<Item = &'a str> {
    let root = &summaries[parent];
    root["annotations"]["sideQuestionCascadeIds"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter(move |&id| {
            id != parent
                && uuid::Uuid::try_parse(id).is_ok()
                && root["trajectoryType"] != SIDE_QUESTION
                && root["annotations"]["archived"] != true
                && summaries[id]["trajectoryType"] == SIDE_QUESTION
                && summaries[id]["annotations"]["archived"] != true
        })
}

fn side_summary(
    summaries: &Value,
    parent: &BridgeSessionSummary,
    id: &str,
) -> BridgeSessionSummary {
    let child = &summaries[id];
    let title = [
        &summaries[&parent.id]["annotations"]["sideQuestionTitles"][id],
        &child["annotations"]["title"],
        &child["summary"],
    ]
    .into_iter()
    .filter_map(Value::as_str)
    .map(str::trim)
    .find(|s| !s.is_empty())
    .unwrap_or("侧边聊天");
    let updated_at = [&child["lastModifiedTime"], &child["createdTime"]]
        .into_iter()
        .filter_map(Value::as_str)
        .map(parse_iso_to_ms)
        .find(|&ms| ms > 0)
        .unwrap_or(parent.updated_at);
    BridgeSessionSummary {
        id: id.into(),
        agent_id: AGENT_ID.into(),
        workspace_id: parent.workspace_id.clone(),
        title: truncate_preview(title.lines().next().unwrap_or(title), 64).0,
        cwd: parent.cwd.clone(),
        updated_at,
        running: child["status"] == "CASCADE_RUN_STATUS_RUNNING",
        blank: false,
        archived: false,
        pinned: false,
        model: None,
    }
}

impl AntigravityAdapterState {
    pub(super) async fn trajectories(&self, conn: &LocalConnection) -> Result<Value, String> {
        let mut result = self
            .call_connect(
                conn,
                LANGUAGE_SERVICE,
                "GetAllCascadeTrajectories",
                json!({}),
                Duration::from_secs(4),
            )
            .await?;
        if result == json!({}) {
            return Ok(json!({}));
        }
        if !result["trajectorySummaries"].is_object() {
            return Err("反重力未返回对话列表，请刷新".into());
        }
        Ok(result["trajectorySummaries"].take())
    }

    // GetAllCascadeTrajectories contains only loaded conversations. Asking for
    // metadata makes an older conversation available without reading its messages.
    async fn load_metadata(&self, conn: &LocalConnection, id: &str) -> Result<Value, String> {
        self.call_connect(
            conn,
            LANGUAGE_SERVICE,
            "GetConversationMetadata",
            json!({"conversationId": id}),
            Duration::from_secs(4),
        )
        .await
    }

    async fn trajectories_for(&self, conn: &LocalConnection, id: &str) -> Result<Value, String> {
        let summaries = self.trajectories(conn).await?;
        if summaries[id].is_object() {
            return Ok(summaries);
        }
        self.load_metadata(conn, id).await?;
        self.trajectories(conn).await
    }

    // ListConversations deliberately omits side questions. Recheck ownership
    // before allowing their settings to change, without adding them to the sidebar.
    pub(super) async fn ensure_idle_session(
        &self,
        conn: &LocalConnection,
        id: &str,
    ) -> Result<(), String> {
        if let Some(session) = self
            .last_sessions
            .read()
            .await
            .get(id)
            .filter(|s| !s.archived)
        {
            return if session.running {
                Err("请等当前回复结束后再切换".into())
            } else {
                Ok(())
            };
        }
        let parent = self
            .side_parents
            .read()
            .await
            .get(id)
            .cloned()
            .ok_or("对话不存在，请刷新")?;
        if !self.last_sessions.read().await.contains_key(&parent) {
            return Err("主对话不存在，请刷新".into());
        }
        let all = self.trajectories(conn).await?;
        if !side_ids(&all, &parent).any(|sid| sid == id) {
            return Err("对话不存在，请刷新".into());
        }
        if all[id]["status"] != "CASCADE_RUN_STATUS_IDLE" {
            return Err("请等当前回复结束后再切换".into());
        }
        Ok(())
    }

    pub(super) async fn side_chats(&self, params: &Value, create: bool) -> Result<Value, String> {
        let id = params["sessionId"]
            .as_str()
            .filter(|s| uuid::Uuid::try_parse(s).is_ok())
            .ok_or("反重力主对话 ID 无效")?;
        let parent = self
            .last_sessions
            .read()
            .await
            .get(id)
            .filter(|s| !s.archived)
            .cloned()
            .ok_or("找不到主对话，请刷新")?;
        let conn = self.require_connection().await?;
        let mut summaries = self.trajectories_for(&conn, id).await?;
        if !summaries[id].is_object()
            || summaries[id]["trajectoryType"] == SIDE_QUESTION
            || summaries[id]["annotations"]["archived"] == true
        {
            return Err("请选择有效的反重力主对话".into());
        }
        let mut rows = Vec::new();
        if create {
            let child = uuid::Uuid::new_v4().to_string();
            let unknown = "无法确认新侧聊，请先刷新侧边聊天，避免重复创建";
            let response = self
                .call_connect(
                    &conn,
                    LANGUAGE_SERVICE,
                    "StartCascade",
                    json!({
                        "cascadeId": child,
                        "source": "CORTEX_TRAJECTORY_SOURCE_CASCADE_CLIENT",
                        "trajectoryType": SIDE_QUESTION,
                        "baseTrajectoryIdentifier": { "cascadeId": id },
                    }),
                    Duration::from_secs(10),
                )
                .await
                .map_err(|e| format!("{e}，{unknown}"))?;
            if response["cascadeId"] != child {
                return Err(unknown.into());
            }
            // Only retry the read. A successful start must never be replayed.
            for delay in [0, 150, 350] {
                if delay > 0 {
                    tokio::time::sleep(Duration::from_millis(delay)).await;
                }
                summaries = self.trajectories(&conn).await.map_err(|_| unknown)?;
                if side_ids(&summaries, id).any(|sid| sid == child) {
                    rows.push(side_summary(&summaries, &parent, &child));
                    break;
                }
            }
            if rows.is_empty() {
                return Err(unknown.into());
            }
        } else {
            let missing: HashSet<_> = summaries[id]["annotations"]["sideQuestionCascadeIds"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .filter(|sid| uuid::Uuid::try_parse(sid).is_ok() && summaries[*sid].is_null())
                .collect();
            if !missing.is_empty() {
                // A deleted link must not hide other valid side questions.
                let mut requests = Vec::with_capacity(missing.len());
                for sid in missing {
                    requests.push(self.load_metadata(&conn, sid));
                }
                let loads = stream::iter(requests)
                    .buffer_unordered(3)
                    .for_each(|_| async {});
                tokio::time::timeout(Duration::from_secs(6), loads)
                    .await
                    .map_err(|_| "读取侧聊超时，请刷新")?;
                summaries = self.trajectories(&conn).await?;
            }
            let mut seen = HashSet::new();
            for sid in side_ids(&summaries, id).filter(|sid| seen.insert(*sid)) {
                rows.push(side_summary(&summaries, &parent, sid));
            }
        }
        let mut parents = self.side_parents.write().await;
        if !create {
            parents.retain(|_, owner| owner != id);
        }
        for row in &rows {
            parents.insert(row.id.clone(), id.to_string());
        }
        Ok(json!({"attachedToThreadId":id, "sessions":rows}))
    }
}
