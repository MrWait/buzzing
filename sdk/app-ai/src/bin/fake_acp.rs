//! Minimal fake ACP agent for CI/tests. It implements just enough of the
//! protocol used by `AcpClient` and `SessionManager`: initialize, session
//! lifecycle, streaming chunks, cancellation, permission requests and errors.
//!
//! Trigger words in the prompt:
//! - `SLOW`: keep the turn open until cancelled (or 3s timeout)
//! - `PERMISSION`: ask the client for permission before replying
//! - `FAIL`: return a JSON-RPC error

use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{mpsc, oneshot, Mutex};

#[derive(Default)]
struct Session {
    history: Vec<Value>,
    cancelled: Arc<AtomicBool>,
}

type Sessions = Arc<Mutex<HashMap<String, Session>>>;
type Pending = Arc<Mutex<HashMap<String, oneshot::Sender<Value>>>>;

#[tokio::main]
async fn main() {
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<Value>();
    tokio::spawn(async move {
        let mut stdout = tokio::io::stdout();
        while let Some(value) = out_rx.recv().await {
            let mut line = serde_json::to_vec(&value).unwrap_or_default();
            line.push(b'\n');
            if stdout.write_all(&line).await.is_err() {
                break;
            }
            if stdout.flush().await.is_err() {
                break;
            }
        }
    });

    let sessions: Sessions = Arc::new(Mutex::new(HashMap::new()));
    let pending: Pending = Arc::new(Mutex::new(HashMap::new()));
    let next_session = Arc::new(AtomicU64::new(1));
    let next_permission = Arc::new(AtomicU64::new(1));

    let stdin = tokio::io::stdin();
    let mut lines = BufReader::new(stdin).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let value: Value = match serde_json::from_str(&line) {
            Ok(value) => value,
            Err(_) => continue,
        };

        // Responses to our permission requests.
        if value.get("method").is_none() {
            if let Some(id) = value.get("id").and_then(Value::as_str) {
                if let Some(tx) = pending.lock().await.remove(id) {
                    let _ = tx.send(value);
                }
            }
            continue;
        }

        let method = value
            .get("method")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        let id = value.get("id").cloned();
        let params = value.get("params").cloned().unwrap_or(Value::Null);

        if method == "session/cancel" {
            let session_id = params
                .get("sessionId")
                .and_then(Value::as_str)
                .unwrap_or_default();
            let sessions = sessions.clone();
            let session_id = session_id.to_string();
            tokio::spawn(async move {
                if let Some(session) = sessions.lock().await.get(&session_id) {
                    session.cancelled.store(true, Ordering::SeqCst);
                }
            });
            continue;
        }

        let Some(id) = id else {
            continue;
        };
        let sessions = sessions.clone();
        let pending = pending.clone();
        let out_tx = out_tx.clone();
        let next_session = next_session.clone();
        let next_permission = next_permission.clone();
        tokio::spawn(async move {
            let result = handle(
                &method,
                &params,
                &sessions,
                &pending,
                &out_tx,
                &next_session,
                &next_permission,
            )
            .await;
            let response = match result {
                Ok(value) => json!({ "jsonrpc": "2.0", "id": id, "result": value }),
                Err((code, message)) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "error": { "code": code, "message": message }
                }),
            };
            let _ = out_tx.send(response);
        });
    }
}

async fn handle(
    method: &str,
    params: &Value,
    sessions: &Sessions,
    pending: &Pending,
    out: &mpsc::UnboundedSender<Value>,
    next_session: &AtomicU64,
    next_permission: &AtomicU64,
) -> Result<Value, (i64, String)> {
    match method {
        "initialize" => Ok(json!({
            "protocolVersion": 1,
            "agentCapabilities": {
                "loadSession": true,
                "promptCapabilities": { "image": false },
                "mcpCapabilities": {}
            },
            "authMethods": []
        })),
        "session/new" => {
            let id = format!("fake-{}", next_session.fetch_add(1, Ordering::SeqCst));
            sessions.lock().await.insert(id.clone(), Session::default());
            Ok(json!({
                "sessionId": id,
                "configOptions": [
                    {"configId": "model", "options": [{"value": "fake/model"}]},
                    {"configId": "mode", "options": [{"value": "build"}, {"value": "plan"}]}
                ]
            }))
        }
        "session/load" => {
            let id = session_id(params);
            let sessions = sessions.lock().await;
            let Some(session) = sessions.get(&id) else {
                return Err((-32001, format!("unknown session {id}")));
            };
            for update in &session.history {
                let _ = out.send(update.clone());
            }
            Ok(json!({}))
        }
        "session/fork" => {
            let id = session_id(params);
            let new_id = format!("fake-{}", next_session.fetch_add(1, Ordering::SeqCst));
            let mut sessions = sessions.lock().await;
            let history = sessions
                .get(&id)
                .map(|session| session.history.clone())
                .unwrap_or_default();
            sessions.insert(
                new_id.clone(),
                Session {
                    history,
                    cancelled: Arc::new(AtomicBool::new(false)),
                },
            );
            Ok(json!({ "sessionId": new_id }))
        }
        "session/list" => {
            let sessions = sessions.lock().await;
            let list: Vec<Value> = sessions
                .keys()
                .map(|id| json!({ "sessionId": id }))
                .collect();
            Ok(json!({ "sessions": list }))
        }
        "session/set_config_option" | "session/set_mode" | "session/close" => Ok(json!({})),
        "session/delete" => {
            sessions.lock().await.remove(&session_id(params));
            Ok(json!({}))
        }
        "session/prompt" => prompt(params, sessions, pending, out, next_permission).await,
        _ => Err((-32601, format!("unknown method {method}"))),
    }
}

async fn prompt(
    params: &Value,
    sessions: &Sessions,
    pending: &Pending,
    out: &mpsc::UnboundedSender<Value>,
    next_permission: &AtomicU64,
) -> Result<Value, (i64, String)> {
    let session_id = session_id(params);
    let text = params
        .get("prompt")
        .and_then(Value::as_array)
        .and_then(|blocks| blocks.iter().find_map(|b| b.get("text")))
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();

    let cancelled = {
        let sessions = sessions.lock().await;
        let session = sessions
            .get(&session_id)
            .ok_or_else(|| (-32001, format!("unknown session {session_id}")))?;
        session.cancelled.store(false, Ordering::SeqCst);
        session.cancelled.clone()
    };

    let update = make_update(&session_id, "user_message_chunk", &text);
    let _ = out.send(update.clone());
    push_history(sessions, &session_id, update).await;

    if text.contains("FAIL") {
        return Err((-32000, "fake model failure".into()));
    }

    if text.contains("PERMISSION") {
        let permission_id = format!(
            "perm-{}",
            next_permission.fetch_add(1, Ordering::SeqCst)
        );
        let (tx, rx) = oneshot::channel();
        pending.lock().await.insert(permission_id.clone(), tx);
        let _ = out.send(json!({
            "jsonrpc": "2.0",
            "id": permission_id,
            "method": "session/request_permission",
            "params": {
                "sessionId": session_id,
                "toolCall": {
                    "toolCallId": "fake-tool-1",
                    "title": "Fake edit",
                    "kind": "edit",
                    "status": "pending"
                },
                "options": [
                    {"optionId": "once", "name": "Allow once", "kind": "allow_once"},
                    {"optionId": "always", "name": "Always", "kind": "allow_always"},
                    {"optionId": "reject", "name": "Reject", "kind": "reject_once"}
                ]
            }
        }));
        let reply = tokio::time::timeout(std::time::Duration::from_secs(5), rx)
            .await
            .ok()
            .and_then(|r| r.ok())
            .unwrap_or_else(|| json!({ "outcome": { "outcome": "cancelled" } }));
        let outcome = reply.get("result").unwrap_or(&reply);
        let allowed = outcome
            .get("outcome")
            .and_then(|o| o.get("outcome"))
            .and_then(Value::as_str)
            == Some("selected");
        if !allowed {
            return Ok(json!({ "stopReason": "cancelled" }));
        }
        let update = make_update(&session_id, "agent_message_chunk", "APPROVED");
        let _ = out.send(update.clone());
        push_history(sessions, &session_id, update).await;
    } else if text.contains("SLOW") {
        for _ in 0..30 {
            if cancelled.load(Ordering::SeqCst) {
                return Ok(json!({ "stopReason": "cancelled" }));
            }
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
    } else {
        for chunk in ["FAKE_", "OK"] {
            let update = make_update(&session_id, "agent_message_chunk", chunk);
            let _ = out.send(update.clone());
            push_history(sessions, &session_id, update).await;
        }
    }

    if cancelled.load(Ordering::SeqCst) {
        return Ok(json!({ "stopReason": "cancelled" }));
    }
    Ok(json!({
        "stopReason": "end_turn",
        "usage": { "inputTokens": 3, "outputTokens": 2, "totalTokens": 5 }
    }))
}

fn make_update(session_id: &str, kind: &str, text: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": {
                "sessionUpdate": kind,
                "content": { "type": "text", "text": text }
            }
        }
    })
}

async fn push_history(sessions: &Sessions, session_id: &str, update: Value) {
    if let Some(session) = sessions.lock().await.get_mut(session_id) {
        session.history.push(update);
    }
}

fn session_id(params: &Value) -> String {
    params
        .get("sessionId")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}
