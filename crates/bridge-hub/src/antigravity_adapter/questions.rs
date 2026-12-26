use super::*;
use serde::Deserialize;
use sha2::{Digest, Sha256};

const STALE: &str = "反重力提问已结束或内容已变化，请刷新原对话";
const UNCONFIRMED: &str = "反重力未确认本次回答，请先刷新原对话核对，避免重复提交";

// Bind the positions chosen on the phone to the displayed questions and option order.
pub(super) fn call_id(step: i64, questions: &Value) -> String {
    let digest = Sha256::digest(questions.to_string().as_bytes());
    format!("ask:{step}:{}", hex::encode(digest))
}

pub(super) fn step_index(id: &str) -> Option<i64> {
    let (index, _) = id.strip_prefix("ask:")?.split_once(':')?;
    let step = index.parse::<u32>().ok()?;
    (step > 0).then_some(i64::from(step))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Answer {
    call_id: String,
    answers: Vec<Choice>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Choice {
    selected_indices: Vec<usize>,
    #[serde(default)]
    write_in_response: String,
}

fn interaction(step: &Value, index: i64, answer: &Answer) -> Result<Value, &'static str> {
    let info = &step["metadata"]["sourceTrajectoryStepInfo"];
    let trajectory = info["trajectoryId"].as_str().filter(|s| !s.is_empty()).ok_or(STALE)?;
    let spec = &step["requestedInteraction"]["askQuestion"];
    let questions = spec["questions"].as_array().ok_or(STALE)?;
    let normalized = parse_user_question_args(spec).ok_or(STALE)?;
    if step["status"] != "CORTEX_STEP_STATUS_WAITING"
        || call_id(index, &normalized) != answer.call_id
        || questions.len() != answer.answers.len()
        || normalized.as_array().map(Vec::len) != Some(questions.len())
    {
        return Err(STALE);
    }

    let mut responses = Vec::new();
    for (i, (q, choice)) in questions.iter().zip(&answer.answers).enumerate() {
        let options = q["options"].as_array().map(Vec::as_slice).unwrap_or_default();
        if normalized[i]["options"].as_array().map(Vec::len) != Some(options.len()) {
            return Err(STALE);
        }
        let write_in = choice.write_in_response.trim();
        let count = choice.selected_indices.len() + usize::from(!write_in.is_empty());
        if count == 0 || (count > 1 && q["isMultiSelect"] != true) {
            return Err("请按每题的单选或多选要求作答");
        }
        let mut ids = Vec::new();
        for &pos in &choice.selected_indices {
            let id = options.get(pos).and_then(|o| o["id"].as_str())
                .filter(|id| !id.is_empty()).ok_or(STALE)?;
            if ids.contains(&id) {
                return Err("选项重复");
            }
            ids.push(id);
        }
        let mut response = json!({"question": q["question"]});
        if !ids.is_empty() {
            response["selectedOptionIds"] = json!(ids);
        }
        if !write_in.is_empty() {
            response["writeInResponse"] = json!(write_in);
        }
        responses.push(response);
    }
    Ok(json!({
        "stepIndex": index, "trajectoryId": trajectory,
        "askQuestion": { "responses": responses },
    }))
}

impl AntigravityAdapterState {
    async fn question_step(
        &self, conn: &LocalConnection, sid: &str, index: i64,
    ) -> Result<Value, String> {
        if self.require_connection().await? != *conn {
            return Err("反重力本机服务已切换，请刷新原对话".into());
        }
        let mut result = self.call_connect(
            conn, LANGUAGE_SERVICE, "GetCascadeTrajectorySteps",
            json!({"cascadeId": sid, "stepOffset": index}), Duration::from_secs(4),
        ).await?;
        let step = result.pointer_mut("/steps/0").ok_or(STALE)?.take();
        let info = &step["metadata"]["sourceTrajectoryStepInfo"];
        if step["type"] != "CORTEX_STEP_TYPE_ASK_QUESTION"
            || info["cascadeId"] != sid || info["stepIndex"] != index
        {
            return Err(STALE.into());
        }
        Ok(step)
    }

    pub(super) async fn answer_question(&self, sid: &str, payload: &Value) -> Result<Value, String> {
        let answer: Answer = serde_json::from_value(payload.clone()).map_err(|_| "提问答复格式无效")?;
        let index = step_index(&answer.call_id).ok_or(STALE)?;
        let conn = self.require_connection().await?;
        let step = self.question_step(&conn, sid, index).await?;
        let expected = interaction(&step, index, &answer)?;
        if self.require_connection().await? != conn {
            return Err("反重力本机服务已切换，回答未提交，请刷新原对话".into());
        }
        let receipt = self.call_connect(
            &conn, LANGUAGE_SERVICE, "HandleCascadeUserInteraction",
            json!({"cascadeId": sid, "interaction": expected}), Duration::from_secs(6),
        ).await.map_err(|_| UNCONFIRMED)?;
        if receipt != json!({}) {
            return Err(UNCONFIRMED.into());
        }

        // An empty receipt acknowledges delivery only. Poll the same step without resending.
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let current = self.question_step(&conn, sid, index).await.map_err(|_| UNCONFIRMED)?;
                if current["metadata"]["sourceTrajectoryStepInfo"]["trajectoryId"] != expected["trajectoryId"] {
                    return Err(UNCONFIRMED.to_string());
                }
                match current["status"].as_str() {
                    Some("CORTEX_STEP_STATUS_DONE") => {
                        if current["completedInteractions"].as_array().is_some_and(|entries| {
                            entries.iter().any(|entry| entry["response"] == expected)
                        }) {
                            return Ok(json!({"answered": true, "callId": answer.call_id}));
                        }
                        return Err(UNCONFIRMED.into());
                    }
                    Some("CORTEX_STEP_STATUS_WAITING" | "CORTEX_STEP_STATUS_RUNNING") => {
                        tokio::time::sleep(Duration::from_millis(200)).await;
                    }
                    _ => return Err(UNCONFIRMED.into()),
                }
            }
        }).await.map_err(|_| UNCONFIRMED.to_string())?
    }
}
