use crate::acp::AcpClient;
use crate::error::{AiError, AiResult};
use crate::event::{AcpEvent, EventMapper};
use crate::store::{AiStore, SessionIndexRow};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionSummary {
    pub id: String,
    pub workspace_id: i64,
    pub title: String,
    pub status: String,
    pub model: Option<String>,
    pub mode: Option<String>,
    pub pinned: bool,
    pub updated_at: i64,
}

impl From<SessionIndexRow> for SessionSummary {
    fn from(row: SessionIndexRow) -> Self {
        Self {
            id: row.id,
            workspace_id: row.workspace_id,
            title: row.title,
            status: row.status,
            model: row.model,
            mode: row.mode,
            pinned: row.pinned,
            updated_at: row.updated_at,
        }
    }
}

/// Session lifecycle on top of ACP + the local index.
///
/// It deliberately does not own `AcpClient`: the RuntimeSupervisor owns the
/// process, and the UI/host can pass the client in for each operation.
pub struct SessionManager {
    store: AiStore,
}

impl SessionManager {
    pub fn new(store: AiStore) -> Self {
        Self { store }
    }

    pub fn store(&self) -> &AiStore {
        &self.store
    }

    pub async fn create(
        &self,
        client: &AcpClient,
        workspace: &Path,
        model: Option<&str>,
        mode: Option<&str>,
    ) -> AiResult<SessionSummary> {
        let workspace = canonical_workspace(workspace)?;
        let name = workspace_name(&workspace);
        let git_root = git_root(&workspace);
        let workspace_id = self.store.upsert_workspace(
            workspace.to_string_lossy().as_ref(),
            &name,
            git_root.as_deref(),
        )?;

        let new = client
            .new_session(&workspace)
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        let session_id = new
            .get("sessionId")
            .and_then(Value::as_str)
            .ok_or_else(|| AiError::Internal("session/new missing sessionId".into()))?
            .to_string();

        if let Some(model) = model {
            client
                .set_model(&session_id, model)
                .await
                .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        }
        if let Some(mode) = mode {
            client
                .set_mode(&session_id, mode)
                .await
                .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        }

        self.store.upsert_session_index(
            &session_id,
            workspace_id,
            "New session",
            "idle",
            model,
            mode,
        )?;
        let row = self
            .store
            .get_session_index(&session_id)?
            .ok_or_else(|| AiError::Storage("session index missing after create".into()))?;
        Ok(row.into())
    }

    pub fn list(&self, workspace_id: i64) -> AiResult<Vec<SessionSummary>> {
        Ok(self
            .store
            .list_session_index(workspace_id)?
            .into_iter()
            .map(SessionSummary::from)
            .collect())
    }

    pub fn list_for_workspace(&self, workspace: &Path) -> AiResult<Vec<SessionSummary>> {
        let workspace = canonical_workspace(workspace)?;
        let Some(id) = self
            .store
            .workspace_id_for_path(workspace.to_string_lossy().as_ref())?
        else {
            return Ok(Vec::new());
        };
        self.list(id)
    }

    pub fn search(&self, query: &str, limit: i64) -> AiResult<Vec<SessionSummary>> {
        Ok(self
            .store
            .search_sessions(query, limit)?
            .into_iter()
            .map(SessionSummary::from)
            .collect())
    }

    pub async fn load(
        &self,
        client: &AcpClient,
        session_id: &str,
        workspace: &Path,
    ) -> AiResult<Value> {
        let workspace = canonical_workspace(workspace)?;
        let result = client
            .load_session(session_id, &workspace)
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        self.store.update_session_status(session_id, "idle")?;
        Ok(result)
    }

    pub async fn fork(
        &self,
        client: &AcpClient,
        session_id: &str,
        workspace: &Path,
    ) -> AiResult<SessionSummary> {
        let workspace = canonical_workspace(workspace)?;
        let old = self
            .store
            .get_session_index(session_id)?
            .ok_or_else(|| AiError::Internal("fork source not found".into()))?;
        let result = client
            .fork_session(session_id, &workspace)
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        let new_id = result
            .get("sessionId")
            .and_then(Value::as_str)
            .ok_or_else(|| AiError::Internal("session/fork missing sessionId".into()))?
            .to_string();
        let title = format!("{} (fork)", old.title);
        self.store.upsert_session_index(
            &new_id,
            old.workspace_id,
            &title,
            "idle",
            old.model.as_deref(),
            old.mode.as_deref(),
        )?;
        let row = self
            .store
            .get_session_index(&new_id)?
            .ok_or_else(|| AiError::Storage("forked session index missing".into()))?;
        Ok(row.into())
    }

    pub fn set_pinned(&self, session_id: &str, pinned: bool) -> AiResult<SessionSummary> {
        self.store.set_session_pinned(session_id, pinned)?;
        let row = self
            .store
            .get_session_index(session_id)?
            .ok_or_else(|| AiError::Storage("pinned session index missing".into()))?;
        Ok(row.into())
    }

    pub async fn delete(&self, client: &AcpClient, session_id: &str) -> AiResult<()> {
        client
            .delete_session(session_id)
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        self.store.delete_session_index(session_id)?;
        Ok(())
    }

    pub async fn close(&self, client: &AcpClient, session_id: &str) -> AiResult<()> {
        client
            .close_session(session_id)
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        self.store.update_session_status(session_id, "closed")?;
        Ok(())
    }

    pub fn rename(&self, session_id: &str, title: &str) -> AiResult<SessionSummary> {
        self.store.rename_session_index(session_id, title)?;
        let row = self
            .store
            .get_session_index(session_id)?
            .ok_or_else(|| AiError::Internal("session not found".into()))?;
        Ok(row.into())
    }

    pub async fn prompt(
        &self,
        client: &AcpClient,
        session_id: &str,
        text: &str,
    ) -> AiResult<Value> {
        self.store.update_session_status(session_id, "running")?;
        self.maybe_auto_title(session_id, text);
        let result = client
            .prompt(session_id, text)
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()));
        self.store.touch_session(session_id)?;
        match result {
            Ok(value) => {
                self.store.update_session_status(session_id, "idle")?;
                Ok(value)
            }
            Err(err) => {
                let _ = self.store.update_session_status(session_id, "error");
                Err(err)
            }
        }
    }

    /// Send a prompt and collect the assistant text from the event stream.
    /// The current ACP client returns a final response only; this helper drains
    /// the queued `agent_message_chunk` events for a simple non-streaming UI.
    pub async fn prompt_with_text(
        &self,
        client: &mut AcpClient,
        session_id: &str,
        text: &str,
    ) -> AiResult<(Value, String)> {
        self.store.update_session_status(session_id, "running")?;
        self.maybe_auto_title(session_id, text);
        let result = client
            .prompt(session_id, text)
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()));
        let events = Self::drain_events(client, Duration::from_millis(250)).await;
        let agent_text: String = events
            .iter()
            .filter_map(|event| match event {
                AcpEvent::AgentMessageChunk { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        self.store.touch_session(session_id)?;
        match result {
            Ok(value) => {
                self.store.update_session_status(session_id, "idle")?;
                Ok((value, agent_text))
            }
            Err(err) => {
                let _ = self.store.update_session_status(session_id, "error");
                Err(err)
            }
        }
    }

    /// Replace the placeholder title with the first prompt line. Users can
    /// always rename afterwards.
    fn maybe_auto_title(&self, session_id: &str, text: &str) {
        let Ok(Some(row)) = self.store.get_session_index(session_id) else {
            return;
        };
        if !row.title.trim().is_empty() && row.title != "New session" {
            return;
        }
        let title: String = text
            .lines()
            .next()
            .unwrap_or_default()
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .chars()
            .take(60)
            .collect();
        if title.is_empty() {
            return;
        }
        if let Err(err) = self.store.rename_session_index(session_id, &title) {
            tracing::warn!(session_id, error = %err, "auto title failed");
        }
    }

    pub fn cancel(&self, client: &AcpClient, session_id: &str) -> AiResult<()> {
        client
            .cancel(session_id)
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        self.store.update_session_status(session_id, "cancelling")?;
        Ok(())
    }

    pub async fn list_remote(&self, client: &AcpClient, workspace: &Path) -> AiResult<Value> {
        let workspace = canonical_workspace(workspace)?;
        client
            .list_sessions(&workspace)
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))
    }

    /// Drain ACP notifications into typed UI events. Call after prompt/load.
    pub async fn drain_events(client: &mut AcpClient, idle: Duration) -> Vec<AcpEvent> {
        client
            .drain_events(idle)
            .await
            .iter()
            .filter_map(EventMapper::map)
            .collect()
    }
}

fn canonical_workspace(path: &Path) -> AiResult<PathBuf> {
    std::fs::canonicalize(path)
        .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", path.display())))
}

fn workspace_name(path: &Path) -> String {
    path.file_name()
        .and_then(|s| s.to_str())
        .map(str::to_string)
        .unwrap_or_else(|| path.to_string_lossy().to_string())
}

fn git_root(path: &Path) -> Option<String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(path)
        .args(["rev-parse", "--show-toplevel"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if s.is_empty() {
        None
    } else {
        Some(s)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::RuntimePaths;
    use crate::supervisor::RuntimeSupervisor;

    #[test]
    fn auto_title_uses_first_prompt_line() {
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        let store = AiStore::open(&paths).unwrap();
        let ws = store
            .upsert_workspace("/tmp/project", "project", None)
            .unwrap();
        store
            .upsert_session_index("ses_1", ws, "New session", "idle", None, None)
            .unwrap();
        let manager = SessionManager::new(store);
        manager.maybe_auto_title("ses_1", "Fix the login bug\nMore details");
        assert_eq!(
            manager
                .store
                .get_session_index("ses_1")
                .unwrap()
                .unwrap()
                .title,
            "Fix the login bug"
        );
    }

    #[tokio::test]
    async fn create_list_rename_delete_with_runtime() {
        if std::env::var("M1_TEST_RUNTIME").is_err() {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        let work = temp.path().join("work");
        std::fs::create_dir_all(&work).unwrap();
        let store = AiStore::open(&paths).unwrap();
        let manager = SessionManager::new(store);

        let mut supervisor = RuntimeSupervisor::new(paths).unwrap();
        supervisor.start().await.unwrap();
        let client = supervisor.client_mut().unwrap();

        let summary = manager
            .create(
                client,
                &work,
                Some("opencode/deepseek-v4.1-flash-free"),
                Some("build"),
            )
            .await
            .unwrap();
        assert!(!summary.id.is_empty());
        assert_eq!(summary.status, "idle");

        let list = manager.list(summary.workspace_id).unwrap();
        assert_eq!(list.len(), 1);

        let prompt = manager
            .prompt(client, &summary.id, "Reply with exactly: SES_OK")
            .await
            .unwrap();
        assert_eq!(
            prompt.get("stopReason").and_then(Value::as_str),
            Some("end_turn")
        );

        let renamed = manager.rename(&summary.id, "renamed").unwrap();
        assert_eq!(renamed.title, "renamed");

        manager.delete(client, &summary.id).await.unwrap();
        assert!(manager.list(summary.workspace_id).unwrap().is_empty());

        supervisor.stop().await;
    }

    #[tokio::test]
    async fn plan_mode_does_not_write_with_runtime() {
        if std::env::var("M1_TEST_RUNTIME").is_err() {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        let work = temp.path().join("work");
        std::fs::create_dir_all(&work).unwrap();
        let store = AiStore::open(&paths).unwrap();
        let manager = SessionManager::new(store);

        let mut supervisor = RuntimeSupervisor::new(paths).unwrap();
        supervisor.start().await.unwrap();
        let client = supervisor.client_mut().unwrap();
        let summary = manager
            .create(
                client,
                &work,
                Some("opencode/deepseek-v4.1-flash-free"),
                Some("plan"),
            )
            .await
            .unwrap();
        assert_eq!(summary.mode.as_deref(), Some("plan"));
        let response = manager
            .prompt(
                client,
                &summary.id,
                "Create a file named plan_should_not_write.txt containing hi.",
            )
            .await
            .unwrap();
        // Plan mode may answer without tools or refuse; either way it must not
        // write the requested file.
        assert!(response.get("stopReason").is_some());
        assert!(!work.join("plan_should_not_write.txt").exists());
        manager.delete(client, &summary.id).await.unwrap();
        supervisor.stop().await;
    }

    #[tokio::test]
    async fn load_fork_and_cancel_with_runtime() {
        if std::env::var("M1_TEST_RUNTIME").is_err() {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        let work = temp.path().join("work");
        std::fs::create_dir_all(&work).unwrap();
        let store = AiStore::open(&paths).unwrap();
        let manager = SessionManager::new(store);

        let mut supervisor = RuntimeSupervisor::new(paths).unwrap();
        supervisor.start().await.unwrap();
        let client = supervisor.client_mut().unwrap();

        let summary = manager
            .create(
                client,
                &work,
                Some("opencode/deepseek-v4.1-flash-free"),
                Some("build"),
            )
            .await
            .unwrap();
        let prompt = manager
            .prompt(client, &summary.id, "Reply with exactly: LOAD_SEED")
            .await
            .unwrap();
        assert_eq!(
            prompt.get("stopReason").and_then(Value::as_str),
            Some("end_turn")
        );

        // load replays the session into the runtime; it must succeed and keep
        // the session usable for the next prompt.
        manager.load(client, &summary.id, &work).await.unwrap();
        let after_load = manager
            .prompt(client, &summary.id, "Reply with exactly: AFTER_LOAD")
            .await
            .unwrap();
        assert_eq!(
            after_load.get("stopReason").and_then(Value::as_str),
            Some("end_turn")
        );

        let forked = manager.fork(client, &summary.id, &work).await.unwrap();
        assert_ne!(forked.id, summary.id);
        assert!(forked.title.ends_with("(fork)"));
        let forked_prompt = manager
            .prompt(client, &forked.id, "Reply with exactly: FORK_OK")
            .await
            .unwrap();
        assert_eq!(
            forked_prompt.get("stopReason").and_then(Value::as_str),
            Some("end_turn")
        );

        // Cancel a long-running prompt from the writer side, mirroring the UI
        // stop button. The prompt must return instead of hanging.
        let cancel = client.cancel_handle();
        let session_id = summary.id.clone();
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(800)).await;
            let _ = cancel.send(serde_json::json!({
                "jsonrpc": "2.0",
                "method": "session/cancel",
                "params": { "sessionId": session_id }
            }));
        });
        let cancelled = tokio::time::timeout(
            std::time::Duration::from_secs(60),
            manager.prompt(
                client,
                &summary.id,
                "Write a 3000 word essay about the history of computing. Do not stop early.",
            ),
        )
        .await
        .expect("cancel did not return")
        .unwrap();
        assert_eq!(
            cancelled.get("stopReason").and_then(Value::as_str),
            Some("cancelled")
        );

        manager.delete(client, &forked.id).await.unwrap();
        manager.delete(client, &summary.id).await.unwrap();
        supervisor.stop().await;
    }
}
