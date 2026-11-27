use serde::Serialize;
use serde_json::Value;

/// UI-facing ACP events. Keep this layer independent from the transport so the
/// Flutter SDK does not depend on raw `session/update` JSON.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub enum AcpEvent {
    UserMessageChunk {
        session_id: String,
        message_id: Option<String>,
        text: String,
    },
    AgentMessageChunk {
        session_id: String,
        message_id: Option<String>,
        text: String,
    },
    AgentThoughtChunk {
        session_id: String,
        message_id: Option<String>,
        text: String,
    },
    ToolCall {
        session_id: String,
        call: ToolCall,
    },
    ToolCallUpdate {
        session_id: String,
        call: ToolCallUpdate,
    },
    Plan {
        session_id: String,
        entries: Vec<PlanEntry>,
    },
    Usage {
        session_id: String,
        used: i64,
        size: i64,
        cost: Option<Cost>,
    },
    ConfigOptions {
        session_id: String,
        options: Value,
    },
    AvailableCommands {
        session_id: String,
        commands: Value,
    },
    PermissionRequest {
        request_id: String,
        session_id: String,
        tool_call: Value,
        options: Value,
    },
    ElicitationRequest {
        request_id: String,
        session_id: String,
        params: Value,
    },
    SessionInfo {
        session_id: String,
        info: Value,
    },
    Unknown {
        session_id: String,
        update: Value,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ToolCall {
    pub id: String,
    pub title: String,
    pub name: Option<String>,
    pub kind: Option<String>,
    pub status: Option<String>,
    pub raw_input: Option<Value>,
    pub locations: Value,
    pub content: Value,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ToolCallUpdate {
    pub id: String,
    pub title: Option<String>,
    pub name: Option<String>,
    pub kind: Option<String>,
    pub status: Option<String>,
    pub raw_input: Option<Value>,
    pub raw_output: Option<Value>,
    pub locations: Value,
    pub content: Value,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct PlanEntry {
    pub content: String,
    pub priority: Option<String>,
    pub status: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Cost {
    pub amount: f64,
    pub currency: String,
}

pub struct EventMapper;

impl EventMapper {
    pub fn map(value: &Value) -> Option<AcpEvent> {
        let method = value.get("method").and_then(Value::as_str)?;
        match method {
            "session/request_permission" => map_permission(value),
            "elicitation/create" => map_elicitation(value),
            "session/update" => map_update(value),
            _ => None,
        }
    }
}

fn map_permission(value: &Value) -> Option<AcpEvent> {
    let params = value.get("params")?;
    let request_id = value.get("id")?.to_string();
    let session_id = params.get("sessionId")?.as_str()?.to_string();
    Some(AcpEvent::PermissionRequest {
        request_id,
        session_id,
        tool_call: params.get("toolCall").cloned().unwrap_or(Value::Null),
        options: params.get("options").cloned().unwrap_or(Value::Null),
    })
}

fn map_elicitation(value: &Value) -> Option<AcpEvent> {
    let params = value.get("params")?;
    let request_id = value.get("id")?.to_string();
    let session_id = params
        .get("sessionId")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    Some(AcpEvent::ElicitationRequest {
        request_id,
        session_id,
        params: params.clone(),
    })
}

fn map_update(value: &Value) -> Option<AcpEvent> {
    let params = value.get("params")?;
    let session_id = params.get("sessionId")?.as_str()?.to_string();
    let update = params.get("update")?;
    let kind = update.get("sessionUpdate")?.as_str()?;

    match kind {
        "user_message_chunk" => Some(AcpEvent::UserMessageChunk {
            session_id,
            message_id: update
                .get("messageId")
                .and_then(Value::as_str)
                .map(str::to_string),
            text: content_text(update),
        }),
        "agent_message_chunk" => Some(AcpEvent::AgentMessageChunk {
            session_id,
            message_id: update
                .get("messageId")
                .and_then(Value::as_str)
                .map(str::to_string),
            text: content_text(update),
        }),
        "agent_thought_chunk" => Some(AcpEvent::AgentThoughtChunk {
            session_id,
            message_id: update
                .get("messageId")
                .and_then(Value::as_str)
                .map(str::to_string),
            text: content_text(update),
        }),
        "tool_call" => Some(AcpEvent::ToolCall {
            session_id,
            call: ToolCall {
                id: update.get("toolCallId")?.as_str()?.to_string(),
                title: update
                    .get("title")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string(),
                name: update
                    .get("name")
                    .and_then(Value::as_str)
                    .map(str::to_string),
                kind: update
                    .get("kind")
                    .and_then(Value::as_str)
                    .map(str::to_string),
                status: update
                    .get("status")
                    .and_then(Value::as_str)
                    .map(str::to_string),
                raw_input: update.get("rawInput").cloned(),
                locations: update.get("locations").cloned().unwrap_or(Value::Null),
                content: update.get("content").cloned().unwrap_or(Value::Null),
            },
        }),
        "tool_call_update" => Some(AcpEvent::ToolCallUpdate {
            session_id,
            call: ToolCallUpdate {
                id: update.get("toolCallId")?.as_str()?.to_string(),
                title: update
                    .get("title")
                    .and_then(Value::as_str)
                    .map(str::to_string),
                name: update
                    .get("name")
                    .and_then(Value::as_str)
                    .map(str::to_string),
                kind: update
                    .get("kind")
                    .and_then(Value::as_str)
                    .map(str::to_string),
                status: update
                    .get("status")
                    .and_then(Value::as_str)
                    .map(str::to_string),
                raw_input: update.get("rawInput").cloned(),
                raw_output: update.get("rawOutput").cloned(),
                locations: update.get("locations").cloned().unwrap_or(Value::Null),
                content: update.get("content").cloned().unwrap_or(Value::Null),
            },
        }),
        "plan" => Some(AcpEvent::Plan {
            session_id,
            entries: update
                .get("entries")
                .and_then(Value::as_array)
                .map(|entries| {
                    entries
                        .iter()
                        .filter_map(|entry| {
                            Some(PlanEntry {
                                content: entry.get("content")?.as_str()?.to_string(),
                                priority: entry
                                    .get("priority")
                                    .and_then(Value::as_str)
                                    .map(str::to_string),
                                status: entry
                                    .get("status")
                                    .and_then(Value::as_str)
                                    .map(str::to_string),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default(),
        }),
        "usage_update" => Some(AcpEvent::Usage {
            session_id,
            used: update.get("used").and_then(Value::as_i64).unwrap_or(0),
            size: update.get("size").and_then(Value::as_i64).unwrap_or(0),
            cost: update.get("cost").and_then(|cost| {
                Some(Cost {
                    amount: cost.get("amount").and_then(Value::as_f64)?,
                    currency: cost.get("currency").and_then(Value::as_str)?.to_string(),
                })
            }),
        }),
        "config_option_update" => Some(AcpEvent::ConfigOptions {
            session_id,
            options: update.get("configOptions").cloned().unwrap_or(Value::Null),
        }),
        "available_commands_update" => Some(AcpEvent::AvailableCommands {
            session_id,
            commands: update
                .get("availableCommands")
                .cloned()
                .unwrap_or(Value::Null),
        }),
        "session_info_update" => Some(AcpEvent::SessionInfo {
            session_id,
            info: update.clone(),
        }),
        _ => Some(AcpEvent::Unknown {
            session_id,
            update: update.clone(),
        }),
    }
}

fn content_text(update: &Value) -> String {
    update
        .get("content")
        .and_then(|content| content.get("text"))
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn maps_message_chunk() {
        let event = EventMapper::map(&json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "ses_1",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "msg_1",
                    "content": { "type": "text", "text": "hello" }
                }
            }
        }))
        .unwrap();
        assert_eq!(
            event,
            AcpEvent::AgentMessageChunk {
                session_id: "ses_1".into(),
                message_id: Some("msg_1".into()),
                text: "hello".into()
            }
        );
    }

    #[test]
    fn maps_user_message_chunk() {
        let event = EventMapper::map(&json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "ses_1",
                "update": {
                    "sessionUpdate": "user_message_chunk",
                    "content": { "type": "text", "text": "hi" }
                }
            }
        }))
        .unwrap();
        assert_eq!(
            event,
            AcpEvent::UserMessageChunk {
                session_id: "ses_1".into(),
                message_id: None,
                text: "hi".into()
            }
        );
    }

    #[test]
    fn maps_tool_call_diff() {
        let event = EventMapper::map(&json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "ses_1",
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "call_1",
                    "status": "completed",
                    "content": [
                        { "type": "diff", "path": "/tmp/a", "oldText": "hello", "newText": "goodbye" }
                    ]
                }
            }
        }))
        .unwrap();
        match event {
            AcpEvent::ToolCallUpdate { call, .. } => {
                assert_eq!(call.id, "call_1");
                assert_eq!(call.status.as_deref(), Some("completed"));
                assert_eq!(call.content[0]["type"], "diff");
            }
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn maps_permission_request() {
        let event = EventMapper::map(&json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "session/request_permission",
            "params": {
                "sessionId": "ses_1",
                "toolCall": { "toolCallId": "call_1", "title": "edit" },
                "options": [{ "optionId": "allow-once", "kind": "allow_once" }]
            }
        }))
        .unwrap();
        match event {
            AcpEvent::PermissionRequest {
                request_id,
                session_id,
                options,
                ..
            } => {
                assert_eq!(request_id, "5");
                assert_eq!(session_id, "ses_1");
                assert_eq!(options[0]["kind"], "allow_once");
            }
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn maps_usage() {
        let event = EventMapper::map(&json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "ses_1",
                "update": {
                    "sessionUpdate": "usage_update",
                    "used": 100,
                    "size": 200,
                    "cost": { "amount": 0.01, "currency": "USD" }
                }
            }
        }))
        .unwrap();
        assert_eq!(
            event,
            AcpEvent::Usage {
                session_id: "ses_1".into(),
                used: 100,
                size: 200,
                cost: Some(Cost {
                    amount: 0.01,
                    currency: "USD".into()
                })
            }
        );
    }
}
