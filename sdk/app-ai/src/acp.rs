//! Minimal ACP v1 client for the M0 spike.
//!
//! This is intentionally small: stdio JSON-RPC, request/response, session updates,
//! permission/elicitation auto-replies. It is not the final SDK abstraction.

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, Command};
use tokio::sync::{mpsc, oneshot, Mutex};
use tokio::time::timeout;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionMode {
    AllowOnce,
    AllowAlways,
    Reject,
    Cancel,
    /// Forward the request to the UI and wait for `respond_permission`.
    Manual,
}

pub type PermissionPending = Arc<Mutex<HashMap<String, oneshot::Sender<Value>>>>;

const PERMISSION_TIMEOUT: Duration = Duration::from_secs(300);

#[derive(Debug, Clone)]
pub struct RuntimeConfig {
    pub bin: PathBuf,
    pub home: PathBuf,
    pub request_timeout: Duration,
    pub permission_mode: PermissionMode,
    pub enable_client_fs: bool,
    pub enable_client_terminal: bool,
    pub enable_elicitation: bool,
    /// Extra child-process environment (e.g. BYOK provider keys). Never log
    /// values from this field.
    pub extra_env: Vec<(String, String)>,
    /// Optional secondary event sink used by AppAi to push streaming events
    /// to Flutter while the internal queue is consumed by prompt/load.
    pub event_sink: Option<mpsc::UnboundedSender<Value>>,
}

impl RuntimeConfig {
    pub fn new(bin: impl Into<PathBuf>, home: impl Into<PathBuf>) -> Self {
        Self {
            bin: bin.into(),
            home: home.into(),
            request_timeout: Duration::from_secs(90),
            permission_mode: PermissionMode::AllowOnce,
            enable_client_fs: false,
            enable_client_terminal: false,
            enable_elicitation: true,
            extra_env: Vec::new(),
            event_sink: None,
        }
    }
}

pub struct AcpClient {
    child: Child,
    outgoing: mpsc::UnboundedSender<Value>,
    pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>>,
    pending_permissions: PermissionPending,
    next_id: AtomicU64,
    events: mpsc::UnboundedReceiver<Value>,
    stderr: Arc<Mutex<Vec<String>>>,
    request_timeout: Duration,
}

impl AcpClient {
    pub fn spawn(cfg: &RuntimeConfig) -> Result<Self> {
        for dir in [
            cfg.home.join("config"),
            cfg.home.join("data"),
            cfg.home.join("state"),
            cfg.home.join("cache"),
            cfg.home.join("tmp"),
        ] {
            std::fs::create_dir_all(&dir)
                .with_context(|| format!("create runtime dir {}", dir.display()))?;
        }

        let mut cmd = Command::new(&cfg.bin);
        cmd.arg("acp");
        cmd.current_dir(&cfg.home);
        cmd.env_clear();
        // Keep only the environment the runtime needs. No user secrets.
        for key in [
            "PATH", "TMPDIR", "LANG", "LC_ALL", "SHELL", "USER", "LOGNAME",
        ] {
            if let Ok(v) = std::env::var(key) {
                cmd.env(key, v);
            }
        }
        cmd.env("HOME", &cfg.home)
            .env("XDG_CONFIG_HOME", cfg.home.join("config"))
            .env("XDG_DATA_HOME", cfg.home.join("data"))
            .env("XDG_STATE_HOME", cfg.home.join("state"))
            .env("XDG_CACHE_HOME", cfg.home.join("cache"))
            .env("OPENCODE_DB", cfg.home.join("opencode.db"))
            .env("TMPDIR", cfg.home.join("tmp"))
            .env("NO_COLOR", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        for (key, value) in &cfg.extra_env {
            cmd.env(key, value);
        }

        let mut child = cmd
            .spawn()
            .with_context(|| format!("spawn {}", cfg.bin.display()))?;
        let stdin = child.stdin.take().context("child stdin missing")?;
        let stdout = child.stdout.take().context("child stdout missing")?;
        let stderr = child.stderr.take().context("child stderr missing")?;

        let pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let pending_permissions: PermissionPending = Arc::new(Mutex::new(HashMap::new()));
        let stderr_buf = Arc::new(Mutex::new(Vec::<String>::new()));
        let (out_tx, mut out_rx) = mpsc::unbounded_channel::<Value>();
        let (event_tx, event_rx) = mpsc::unbounded_channel::<Value>();

        // Writer task owns stdin. Dropping `out_tx` closes the channel and stdin.
        tokio::spawn(async move {
            let mut stdin = stdin;
            while let Some(value) = out_rx.recv().await {
                let mut line = match serde_json::to_vec(&value) {
                    Ok(v) => v,
                    Err(_) => continue,
                };
                line.push(b'\n');
                if stdin.write_all(&line).await.is_err() {
                    break;
                }
                if stdin.flush().await.is_err() {
                    break;
                }
            }
        });

        // stderr collector (opencode logs). Keep only a tail.
        let stderr_buf_task = stderr_buf.clone();
        tokio::spawn(async move {
            let mut lines = BufReader::new(stderr).lines();
            let verbose = std::env::var("M0_VERBOSE").ok().as_deref() == Some("1");
            while let Ok(Some(line)) = lines.next_line().await {
                if verbose {
                    eprintln!("[opencode] {}", line);
                }
                let mut buf = stderr_buf_task.lock().await;
                buf.push(line);
                if buf.len() > 400 {
                    let drop_n = buf.len() - 400;
                    buf.drain(0..drop_n);
                }
            }
        });

        // stdout reader: resolve requests, forward notifications/server requests.
        let pending_task = pending.clone();
        let out_task = out_tx.clone();
        let event_task = event_tx.clone();
        let event_sink = cfg.event_sink.clone();
        let permission_mode = cfg.permission_mode;
        let pending_permissions_task = pending_permissions.clone();
        let enable_elicitation = cfg.enable_elicitation;
        tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let value: Value = match serde_json::from_str(&line) {
                    Ok(v) => v,
                    Err(_) => continue,
                };

                if let Some(id) = value.get("id").and_then(|v| v.as_u64()) {
                    if value.get("result").is_some() || value.get("error").is_some() {
                        if let Some(tx) = pending_task.lock().await.remove(&id) {
                            let _ = tx.send(value);
                        }
                        continue;
                    }
                }

                let Some(method) = value.get("method").and_then(|v| v.as_str()) else {
                    continue;
                };

                // Forward every server request/notification for reporting.
                let _ = event_task.send(value.clone());
                if let Some(sink) = &event_sink {
                    let _ = sink.send(value.clone());
                }

                if method == "session/request_permission" {
                    if permission_mode == PermissionMode::Manual {
                        if let Some(id) = value.get("id").cloned() {
                            let id_str = id.to_string();
                            let (tx, rx) = oneshot::channel();
                            pending_permissions_task
                                .lock()
                                .await
                                .insert(id_str.clone(), tx);
                            let pending = pending_permissions_task.clone();
                            let out = out_task.clone();
                            tokio::spawn(async move {
                                // Do not leave a prompt parked forever if the UI
                                // disappears; expire to a rejection.
                                let reply = match timeout(PERMISSION_TIMEOUT, rx).await {
                                    Ok(Ok(value)) => value,
                                    Ok(Err(_)) | Err(_) => {
                                        json!({ "outcome": { "outcome": "cancelled" } })
                                    }
                                };
                                let _ = out.send(json!({
                                    "jsonrpc": "2.0",
                                    "id": id,
                                    "result": reply
                                }));
                                pending.lock().await.remove(&id_str);
                            });
                        }
                    } else {
                        let reply = permission_reply(permission_mode, &value);
                        if let (Some(id), Some(reply)) = (value.get("id"), reply) {
                            let _ = out_task.send(json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": reply
                            }));
                        }
                    }
                } else if method == "elicitation/create" {
                    if let Some(id) = value.get("id") {
                        let result = if enable_elicitation {
                            // M0 auto-declines; M1 will surface a real form.
                            json!({ "action": "decline" })
                        } else {
                            json!({ "action": "cancel" })
                        };
                        let _ = out_task.send(json!({
                            "jsonrpc": "2.0",
                            "id": id,
                            "result": result
                        }));
                    }
                } else if method.starts_with("fs/")
                    || method.starts_with("terminal/")
                    || method.starts_with("session/request_")
                {
                    if let Some(id) = value.get("id") {
                        let _ = out_task.send(json!({
                            "jsonrpc": "2.0",
                            "id": id,
                            "error": { "code": -32601, "message": "M0 client does not implement this method" }
                        }));
                    }
                } else if let Some(id) = value.get("id") {
                    let _ = out_task.send(json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "error": { "code": -32601, "message": "unknown server method" }
                    }));
                }
            }
        });

        Ok(Self {
            child,
            outgoing: out_tx,
            pending,
            pending_permissions,
            next_id: AtomicU64::new(1),
            events: event_rx,
            stderr: stderr_buf,
            request_timeout: cfg.request_timeout,
        })
    }

    pub async fn initialize(&self) -> Result<Value> {
        let params = json!({
            "protocolVersion": 1,
            "clientCapabilities": {
                "fs": { "readTextFile": false, "writeTextFile": false },
                "terminal": false,
                "elicitation": { "form": {} },
                "plan": {},
                "session": {
                    "compaction": {},
                    "configOptions": { "boolean": {} }
                }
            },
            "clientInfo": {
                "name": "buzzing-m0",
                "title": "Buzzing M0 Spike",
                "version": "0.1.0"
            }
        });
        self.request("initialize", params).await
    }

    pub async fn new_session(&self, cwd: &Path) -> Result<Value> {
        self.request("session/new", json!({ "cwd": cwd, "mcpServers": [] }))
            .await
    }

    pub async fn load_session(&self, session_id: &str, cwd: &Path) -> Result<Value> {
        self.request(
            "session/load",
            json!({ "sessionId": session_id, "cwd": cwd, "mcpServers": [] }),
        )
        .await
    }

    pub async fn fork_session(&self, session_id: &str, cwd: &Path) -> Result<Value> {
        self.request(
            "session/fork",
            json!({ "sessionId": session_id, "cwd": cwd, "mcpServers": [] }),
        )
        .await
    }

    pub async fn list_sessions(&self, cwd: &Path) -> Result<Value> {
        self.request("session/list", json!({ "cwd": cwd })).await
    }

    pub async fn close_session(&self, session_id: &str) -> Result<Value> {
        self.request("session/close", json!({ "sessionId": session_id }))
            .await
    }

    pub async fn delete_session(&self, session_id: &str) -> Result<Value> {
        self.request("session/delete", json!({ "sessionId": session_id }))
            .await
    }

    pub async fn set_model(&self, session_id: &str, model: &str) -> Result<Value> {
        self.request(
            "session/set_config_option",
            json!({ "sessionId": session_id, "configId": "model", "value": model }),
        )
        .await
    }

    pub async fn set_mode(&self, session_id: &str, mode: &str) -> Result<Value> {
        self.request(
            "session/set_mode",
            json!({ "sessionId": session_id, "modeId": mode }),
        )
        .await
    }

    pub async fn prompt(&self, session_id: &str, text: &str) -> Result<Value> {
        self.request(
            "session/prompt",
            json!({
                "sessionId": session_id,
                "prompt": [{ "type": "text", "text": text }]
            }),
        )
        .await
    }

    /// Send a prompt and collect assistant text while waiting for the final
    /// response. This avoids missing chunks that arrive after the response.
    pub async fn prompt_collect(
        &mut self,
        session_id: &str,
        text: &str,
    ) -> Result<(Value, String)> {
        let (id, mut rx) = self
            .call_start(
                "session/prompt",
                json!({
                    "sessionId": session_id,
                    "prompt": [{ "type": "text", "text": text }]
                }),
            )
            .await?;
        let pending = self.pending.clone();
        let events = &mut self.events;
        let outcome = timeout(self.request_timeout, async {
            let mut collected = String::new();
            let mut last_message_id: Option<String> = None;
            loop {
                tokio::select! {
                    response = &mut rx => {
                        return match response {
                            Ok(value) => {
                                if let Some(error) = value.get("error") {
                                    Err(anyhow!("ACP error: {error}"))
                                } else {
                                    // Some agents emit the result before the
                                    // last chunks. Give an empty reply a short
                                    // grace period so the UI is not blank.
                                    if collected.is_empty() {
                                        let grace = timeout(Duration::from_millis(500), async {
                                            let mut extra = String::new();
                                            while let Some(value) = events.recv().await {
                                                if let Some((message_id, chunk)) =
                                                    agent_message_chunk(&value, session_id)
                                                {
                                                    if let Some(id) = message_id {
                                                        if last_message_id.as_deref()
                                                            != Some(id)
                                                        {
                                                            extra.clear();
                                                            last_message_id =
                                                                Some(id.to_string());
                                                        }
                                                    }
                                                    extra.push_str(chunk);
                                                }
                                            }
                                            extra
                                        })
                                        .await
                                        .unwrap_or_default();
                                        collected.push_str(&grace);
                                    }
                                    Ok((
                                        value.get("result").cloned().unwrap_or(Value::Null),
                                        collected,
                                    ))
                                }
                            }
                            Err(_) => Err(anyhow!("ACP response channel closed")),
                        };
                    }
                    event = events.recv() => {
                        match event {
                            Some(value) => {
                                if let Some((message_id, chunk)) =
                                    agent_message_chunk(&value, session_id)
                                {
                                    if let Some(id) = message_id {
                                        if last_message_id.as_deref() != Some(id) {
                                            collected.clear();
                                            last_message_id = Some(id.to_string());
                                        }
                                    }
                                    collected.push_str(chunk);
                                }
                            }
                            None => return Err(anyhow!("ACP event channel closed")),
                        }
                    }
                }
            }
        })
        .await;
        match outcome {
            Ok(result) => result,
            Err(_) => {
                pending.lock().await.remove(&id);
                Err(anyhow!("ACP request {id} timed out"))
            }
        }
    }

    /// Start a prompt without waiting. Used by the cancellation scenario.
    pub async fn start_prompt(
        &self,
        session_id: &str,
        text: &str,
    ) -> Result<(u64, oneshot::Receiver<Value>)> {
        self.call_start(
            "session/prompt",
            json!({
                "sessionId": session_id,
                "prompt": [{ "type": "text", "text": text }]
            }),
        )
        .await
    }

    pub async fn await_response(&self, id: u64, rx: oneshot::Receiver<Value>) -> Result<Value> {
        match timeout(self.request_timeout, rx).await {
            Ok(Ok(value)) => {
                if let Some(error) = value.get("error") {
                    Err(anyhow!("ACP error: {error}"))
                } else {
                    Ok(value.get("result").cloned().unwrap_or(Value::Null))
                }
            }
            Ok(Err(_)) => Err(anyhow!("ACP response channel closed")),
            Err(_) => {
                self.pending.lock().await.remove(&id);
                Err(anyhow!("ACP request {id} timed out"))
            }
        }
    }

    pub fn cancel(&self, session_id: &str) -> Result<()> {
        self.notify("session/cancel", json!({ "sessionId": session_id }))
    }

    pub async fn next_event(&mut self, wait: Duration) -> Option<Value> {
        match timeout(wait, self.events.recv()).await {
            Ok(v) => v,
            Err(_) => None,
        }
    }

    pub async fn drain_events(&mut self, idle: Duration) -> Vec<Value> {
        let mut out = Vec::new();
        while let Some(v) = self.next_event(idle).await {
            out.push(v);
        }
        out
    }

    pub async fn stderr_tail(&self) -> String {
        self.stderr.lock().await.join("\n")
    }

    /// ACP child process id, used for health checks in tests/diagnostics.
    pub fn pid(&self) -> Option<u32> {
        self.child.id()
    }

    /// Cheap liveness probe. `try_wait` reaps the child if it already exited.
    pub fn is_alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    pub fn cancel_handle(&self) -> mpsc::UnboundedSender<Value> {
        self.outgoing.clone()
    }

    pub fn permission_pending(&self) -> PermissionPending {
        self.pending_permissions.clone()
    }

    pub async fn respond_permission(&self, request_id: &str, outcome: Value) {
        if let Some(tx) = self.pending_permissions.lock().await.remove(request_id) {
            let _ = tx.send(outcome);
        }
    }

    pub async fn shutdown(mut self) {
        drop(self.outgoing);
        if timeout(Duration::from_secs(3), self.child.wait())
            .await
            .is_err()
        {
            let _ = self.child.start_kill();
            let _ = timeout(Duration::from_secs(2), self.child.wait()).await;
        }
    }

    async fn request(&self, method: &str, params: Value) -> Result<Value> {
        let (id, rx) = self.call_start(method, params).await?;
        self.await_response(id, rx).await
    }

    async fn call_start(
        &self,
        method: &str,
        params: Value,
    ) -> Result<(u64, oneshot::Receiver<Value>)> {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().await.insert(id, tx);
        let payload = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        });
        if self.outgoing.send(payload).is_err() {
            self.pending.lock().await.remove(&id);
            return Err(anyhow!("ACP writer closed"));
        }
        Ok((id, rx))
    }

    fn notify(&self, method: &str, params: Value) -> Result<()> {
        self.outgoing
            .send(json!({ "jsonrpc": "2.0", "method": method, "params": params }))
            .map_err(|_| anyhow!("ACP writer closed"))
    }
}

fn agent_message_chunk<'a>(
    value: &'a Value,
    session_id: &str,
) -> Option<(Option<&'a str>, &'a str)> {
    if value.get("method").and_then(Value::as_str) != Some("session/update") {
        return None;
    }
    let params = value.get("params")?;
    if params.get("sessionId").and_then(Value::as_str) != Some(session_id) {
        return None;
    }
    let update = params.get("update")?;
    if update.get("sessionUpdate").and_then(Value::as_str) != Some("agent_message_chunk") {
        return None;
    }
    Some((
        update.get("messageId").and_then(Value::as_str),
        update.get("content")?.get("text")?.as_str()?,
    ))
}

fn permission_reply(mode: PermissionMode, request: &Value) -> Option<Value> {
    if mode == PermissionMode::Cancel {
        return Some(json!({ "outcome": { "outcome": "cancelled" } }));
    }
    let options = request
        .get("params")
        .and_then(|p| p.get("options"))
        .and_then(|o| o.as_array())?;
    let preferred = match mode {
        PermissionMode::AllowOnce => ["allow_once", "allow_always"],
        PermissionMode::AllowAlways => ["allow_always", "allow_once"],
        PermissionMode::Reject => ["reject_once", "reject_always"],
        PermissionMode::Cancel => unreachable!(),
        PermissionMode::Manual => unreachable!(),
    };
    let chosen = preferred
        .iter()
        .find_map(|kind| {
            options.iter().find(|opt| {
                opt.get("kind")
                    .and_then(|k| k.as_str())
                    .map(|k| k == *kind)
                    .unwrap_or(false)
            })
        })
        .or_else(|| options.first())?;
    let option_id = chosen.get("optionId")?.clone();
    Some(json!({
        "outcome": { "outcome": "selected", "optionId": option_id }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::write_default_config;
    use crate::runtime::RuntimePaths;
    use serde_json::json;
    use std::sync::Arc;

    #[tokio::test]
    async fn manual_permission_roundtrip_with_runtime() {
        if std::env::var("M1_TEST_RUNTIME").is_err() {
            return;
        }
        let Ok(bin) = crate::runtime::resolve_opencode_bin() else {
            return;
        };
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        write_default_config(&paths).unwrap();
        let config_path = paths.opencode_config();
        let mut value: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&config_path).unwrap()).unwrap();
        if let Some(rules) = value.get_mut("permissions").and_then(|v| v.as_array_mut()) {
            for rule in rules {
                if rule.get("action").and_then(|v| v.as_str()) == Some("edit") {
                    rule["effect"] = serde_json::Value::String("ask".into());
                }
            }
        }
        std::fs::write(&config_path, serde_json::to_vec_pretty(&value).unwrap()).unwrap();

        let work = temp.path().join("work");
        std::fs::create_dir_all(&work).unwrap();
        std::fs::write(work.join("hello.txt"), "hello world\n").unwrap();

        let (tx, mut rx) = mpsc::unbounded_channel();
        let mut cfg = RuntimeConfig::new(&bin, &paths.root);
        cfg.permission_mode = PermissionMode::Manual;
        cfg.event_sink = Some(tx);
        cfg.request_timeout = Duration::from_secs(120);
        let client = Arc::new(AcpClient::spawn(&cfg).unwrap());
        client.initialize().await.unwrap();
        let new = client.new_session(&work).await.unwrap();
        let sid = new["sessionId"].as_str().unwrap().to_string();
        client
            .set_model(&sid, "opencode/deepseek-v4.1-flash-free")
            .await
            .unwrap();

        let client2 = client.clone();
        let responder = tokio::spawn(async move {
            while let Some(value) = rx.recv().await {
                if value.get("method").and_then(|v| v.as_str())
                    != Some("session/request_permission")
                {
                    continue;
                }
                let id = value.get("id").unwrap().to_string();
                let options = value["params"]["options"]
                    .as_array()
                    .cloned()
                    .unwrap_or_default();
                let option = options
                    .iter()
                    .find(|o| o.get("kind").and_then(|v| v.as_str()) == Some("allow_once"))
                    .or_else(|| options.first());
                if let Some(option) = option {
                    client2
                        .respond_permission(
                            &id,
                            json!({
                                "outcome": {
                                    "outcome": "selected",
                                    "optionId": option["optionId"]
                                }
                            }),
                        )
                        .await;
                }
            }
        });

        let response = timeout(
            Duration::from_secs(90),
            client.prompt(
                &sid,
                "Edit hello.txt: replace hello with goodbye. Use the edit tool. Reply done.",
            ),
        )
        .await
        .unwrap()
        .unwrap();
        responder.abort();
        // Wait for the responder future to be dropped so it releases its Arc.
        let _ = responder.await;
        assert_eq!(
            response.get("stopReason").and_then(|v| v.as_str()),
            Some("end_turn")
        );
        let after = std::fs::read_to_string(work.join("hello.txt")).unwrap_or_default();
        assert!(after.contains("goodbye"), "file after: {after}");
        let client = Arc::try_unwrap(client).ok().unwrap();
        client.shutdown().await;
    }
}
