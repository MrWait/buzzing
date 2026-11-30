use crate::acp::AcpClient;
use crate::error::{AiError, AiResult};
use crate::event::AcpEvent;
use crate::session::SessionManager;
use std::fmt::Write;
use std::path::Path;
use std::time::Duration;

/// Load a session, drain its replay events, and export a readable transcript.
pub async fn export_session(
    client: &mut AcpClient,
    manager: &SessionManager,
    session_id: &str,
    workspace: &Path,
    format: &str,
) -> AiResult<String> {
    manager.load(client, session_id, workspace).await?;
    let events = SessionManager::drain_events(client, Duration::from_millis(800)).await;
    let row = manager
        .store()
        .get_session_index(session_id)?
        .ok_or_else(|| AiError::Internal("session not found for export".into()))?;

    match format {
        "json" => serde_json::to_string_pretty(&events)
            .map(|text| redact(&text))
            .map_err(|e| AiError::Internal(format!("export json: {e}"))),
        _ => Ok(redact(&format_markdown(&row.title, &row.id, &events))),
    }
}

/// Mask common credential and phone-number shapes before export. This is a
/// best-effort guard, not a substitute for not pasting secrets into prompts.
pub fn redact(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if text[i..].starts_with("Bearer ") {
            out.push_str("Bearer ***");
            i += "Bearer ".len();
            while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            continue;
        }
        if text[i..].starts_with("sk-") {
            let start = i;
            i += 3;
            let token_start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'-' || bytes[i] == b'_')
            {
                i += 1;
            }
            if i - token_start >= 8 {
                out.push_str(&text[start..token_start]);
                out.push_str("***");
                continue;
            }
            out.push_str(&text[start..i]);
            continue;
        }
        if text[i..].starts_with("AKIA") {
            let start = i;
            i += 4;
            let token_start = i;
            while i < bytes.len() && bytes[i].is_ascii_alphanumeric() {
                i += 1;
            }
            if i - token_start >= 12 {
                out.push_str(&text[start..token_start]);
                out.push_str("***");
                continue;
            }
            out.push_str(&text[start..i]);
            continue;
        }
        // Mainland China mobile numbers: 1[3-9]xxxxxxxxx.
        if bytes[i] == b'1'
            && i + 11 <= bytes.len()
            && matches!(bytes[i + 1], b'3'..=b'9')
            && bytes[i..i + 11].iter().all(|b| b.is_ascii_digit())
            && (i == 0 || !bytes[i - 1].is_ascii_digit())
            && (i + 11 == bytes.len() || !bytes[i + 11].is_ascii_digit())
        {
            out.push_str(&text[i..i + 3]);
            out.push_str("****");
            out.push_str(&text[i + 7..i + 11]);
            i += 11;
            continue;
        }
        let ch = text[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

pub fn format_markdown(title: &str, session_id: &str, events: &[AcpEvent]) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "# {title}\n");
    let _ = writeln!(out, "- session: `{session_id}`\n");

    for event in events {
        match event {
            AcpEvent::UserMessageChunk { text, .. } => {
                let _ = writeln!(out, "## User\n\n{text}\n");
            }
            AcpEvent::AgentMessageChunk { text, .. } => {
                let _ = writeln!(out, "## Assistant\n\n{text}\n");
            }
            AcpEvent::AgentThoughtChunk { text, .. } => {
                let _ = writeln!(out, "> thinking: {text}\n");
            }
            AcpEvent::ToolCall { call, .. } => {
                let _ = writeln!(
                    out,
                    "- tool `{}` ({}) {}",
                    call.title,
                    call.kind.as_deref().unwrap_or("other"),
                    call.status.as_deref().unwrap_or("pending")
                );
            }
            AcpEvent::ToolCallUpdate { call, .. } => {
                let _ = writeln!(
                    out,
                    "- tool update `{}` {}",
                    call.id,
                    call.status.as_deref().unwrap_or("updated")
                );
                for diff in diff_paths(&call.content) {
                    let _ = writeln!(out, "  - diff: `{diff}`");
                }
            }
            AcpEvent::Usage { used, size, .. } => {
                let _ = writeln!(out, "\n> usage: {used}/{size}\n");
            }
            AcpEvent::Plan { entries, .. } => {
                let _ = writeln!(out, "## Plan\n");
                for entry in entries {
                    let _ = writeln!(
                        out,
                        "- [{}] {}",
                        entry.status.as_deref().unwrap_or("pending"),
                        entry.content
                    );
                }
                let _ = writeln!(out);
            }
            AcpEvent::PermissionRequest { tool_call, .. } => {
                let title = tool_call
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("permission");
                let _ = writeln!(out, "- permission requested: {title}");
            }
            _ => {}
        }
    }
    out
}

fn diff_paths(content: &serde_json::Value) -> Vec<String> {
    content
        .as_array()
        .map(|items| {
            items
                .iter()
                .filter(|item| item.get("type").and_then(|v| v.as_str()) == Some("diff"))
                .filter_map(|item| item.get("path").and_then(|v| v.as_str()))
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::event::{Cost, ToolCallUpdate};

    #[test]
    fn markdown_contains_messages_tools_and_usage() {
        let events = vec![
            AcpEvent::UserMessageChunk {
                session_id: "ses_1".into(),
                message_id: None,
                text: "hello".into(),
            },
            AcpEvent::AgentMessageChunk {
                session_id: "ses_1".into(),
                message_id: Some("m1".into()),
                text: "hi there".into(),
            },
            AcpEvent::ToolCallUpdate {
                session_id: "ses_1".into(),
                call: ToolCallUpdate {
                    id: "call_1".into(),
                    title: Some("edit".into()),
                    name: Some("edit".into()),
                    kind: Some("edit".into()),
                    status: Some("completed".into()),
                    raw_input: None,
                    raw_output: None,
                    locations: serde_json::Value::Null,
                    content: serde_json::json!([
                        { "type": "diff", "path": "/tmp/a", "oldText": "a", "newText": "b" }
                    ]),
                },
            },
            AcpEvent::Usage {
                session_id: "ses_1".into(),
                used: 10,
                size: 100,
                cost: Some(Cost {
                    amount: 0.0,
                    currency: "USD".into(),
                }),
            },
        ];
        let text = format_markdown("demo", "ses_1", &events);
        assert!(text.contains("## User"));
        assert!(text.contains("hi there"));
        assert!(text.contains("diff: `/tmp/a`"));
        assert!(text.contains("usage: 10/100"));
    }

    #[test]
    fn redacts_secrets_and_phone_numbers() {
        let text =
            "key sk-abcdefgh12345678 token Bearer abc.def AKIAABCDEFGHIJKLMNOP call 13812345678";
        let redacted = redact(text);
        assert!(!redacted.contains("abcdefgh12345678"));
        assert!(!redacted.contains("abc.def"));
        assert!(!redacted.contains("ABCDEFGHIJKLMNOP"));
        assert!(!redacted.contains("13812345678"));
        assert!(redacted.contains("138****5678"));
        assert!(redacted.contains("Bearer ***"));
    }
}
