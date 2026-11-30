use crate::acp::{AcpClient, PermissionMode, RuntimeConfig};
use crate::config::write_default_config;
use crate::error::{AiError, AiResult};
use crate::runtime::{opencode_version, resolve_opencode_bin, RuntimePaths, RuntimeStatus};
use serde_json::Value;
use std::path::PathBuf;

/// Owns the opencode ACP process lifecycle and the runtime config.
///
/// This is the M1 seam: the UI/commands talk to RuntimeSupervisor, never to
/// opencode directly. Crash recovery and health checks are intentionally
/// minimal here; they will be expanded once the event mapper lands.
pub struct RuntimeSupervisor {
    paths: RuntimePaths,
    bin: PathBuf,
    version: String,
    status: RuntimeStatus,
    capabilities: Option<Value>,
    client: Option<AcpClient>,
    permission_mode: PermissionMode,
    extra_env: Vec<(String, String)>,
    event_sink: Option<tokio::sync::mpsc::UnboundedSender<serde_json::Value>>,
}

impl RuntimeSupervisor {
    pub fn new(paths: RuntimePaths) -> AiResult<Self> {
        let bin = resolve_opencode_bin()?;
        let version = opencode_version(&bin);
        Ok(Self {
            paths,
            bin,
            version,
            status: RuntimeStatus::NotStarted,
            capabilities: None,
            client: None,
            permission_mode: PermissionMode::AllowOnce,
            extra_env: Vec::new(),
            event_sink: None,
        })
    }

    pub fn paths(&self) -> &RuntimePaths {
        &self.paths
    }

    pub fn bin(&self) -> &PathBuf {
        &self.bin
    }

    pub fn version(&self) -> &str {
        &self.version
    }

    pub fn status(&self) -> &RuntimeStatus {
        &self.status
    }

    pub fn capabilities(&self) -> Option<&Value> {
        self.capabilities.as_ref()
    }

    pub fn is_ready(&self) -> bool {
        matches!(self.status, RuntimeStatus::Ready)
    }

    pub fn client(&self) -> Option<&AcpClient> {
        self.client.as_ref()
    }

    pub fn client_mut(&mut self) -> Option<&mut AcpClient> {
        self.client.as_mut()
    }

    /// Start the runtime if it is not already running.
    pub async fn start(&mut self) -> AiResult<()> {
        self.start_with_env(Vec::new()).await
    }

    /// Start with extra child-process environment (e.g. BYOK keys).
    /// Values are injected into the child only; they are never logged.
    pub async fn start_with_env(&mut self, extra_env: Vec<(String, String)>) -> AiResult<()> {
        self.start_inner(extra_env, None).await
    }

    /// Start and forward ACP events to the AppAi streaming pump.
    pub async fn start_with_events(
        &mut self,
        extra_env: Vec<(String, String)>,
        event_sink: Option<tokio::sync::mpsc::UnboundedSender<serde_json::Value>>,
    ) -> AiResult<()> {
        // UI-driven sessions ask for permission through the event stream.
        self.permission_mode = PermissionMode::Manual;
        self.start_inner(extra_env, event_sink).await
    }

    async fn start_inner(
        &mut self,
        extra_env: Vec<(String, String)>,
        event_sink: Option<tokio::sync::mpsc::UnboundedSender<serde_json::Value>>,
    ) -> AiResult<()> {
        if self.client.is_some() {
            return Ok(());
        }
        // Retain the start parameters so a crashed child can be restarted with
        // the same provider env and event sink.
        self.extra_env = extra_env.clone();
        self.event_sink = event_sink.clone();
        self.status = RuntimeStatus::Starting;
        write_default_config(&self.paths)?;

        let mut cfg = RuntimeConfig::new(&self.bin, &self.paths.root);
        cfg.extra_env = extra_env;
        cfg.event_sink = event_sink;
        cfg.permission_mode = self.permission_mode;
        tracing::info!(bin = %self.bin.display(), "spawning ACP runtime");
        let client =
            AcpClient::spawn(&cfg).map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        tracing::info!("ACP process spawned; initializing");
        let capabilities = client
            .initialize()
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        tracing::info!("ACP initialized");

        self.capabilities = Some(capabilities);
        self.client = Some(client);
        self.status = RuntimeStatus::Ready;
        Ok(())
    }

    /// Gracefully stop the runtime. Safe to call when not running.
    pub async fn stop(&mut self) {
        if let Some(client) = self.client.take() {
            client.shutdown().await;
        }
        self.status = RuntimeStatus::NotStarted;
    }

    pub async fn restart(&mut self) -> AiResult<()> {
        let env = self.extra_env.clone();
        let sink = self.event_sink.clone();
        self.stop().await;
        self.start_inner(env, sink).await
    }

    /// Detect a dead ACP child and restart it transparently. Returns true when
    /// a restart happened so callers can refresh cached handles.
    pub async fn check_health(&mut self) -> AiResult<bool> {
        let Some(client) = self.client.as_mut() else {
            return Ok(false);
        };
        if client.is_alive() {
            return Ok(false);
        }
        tracing::warn!("acp child exited; restarting runtime");
        self.status = RuntimeStatus::Crashed("acp child exited".into());
        self.client = None;
        let env = self.extra_env.clone();
        let sink = self.event_sink.clone();
        self.start_inner(env, sink).await?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_does_not_spawn() {
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        // Bin resolution is environment-dependent; only check construction when
        // an explicit test binary is available.
        if std::env::var("OPENCODE_BIN").is_ok() {
            let supervisor = RuntimeSupervisor::new(paths).unwrap();
            assert_eq!(supervisor.status(), &RuntimeStatus::NotStarted);
            assert!(!supervisor.is_ready());
        }
    }

    #[tokio::test]
    async fn restarts_after_child_exit() {
        if std::env::var("M1_TEST_RUNTIME").is_err() {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        let mut supervisor = RuntimeSupervisor::new(paths).unwrap();
        supervisor.start().await.unwrap();
        let old_pid = supervisor.client().unwrap().pid().unwrap();
        let status = std::process::Command::new("kill")
            .args(["-9", &old_pid.to_string()])
            .status()
            .unwrap();
        assert!(status.success());
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
        assert!(supervisor.check_health().await.unwrap());
        assert!(supervisor.is_ready());
        assert_ne!(supervisor.client().unwrap().pid(), Some(old_pid));
        supervisor.stop().await;
    }

    #[tokio::test]
    async fn starts_and_stops_when_runtime_test_enabled() {
        if std::env::var("M1_TEST_RUNTIME").is_err() {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        let mut supervisor = RuntimeSupervisor::new(paths).unwrap();
        supervisor.start().await.unwrap();
        assert!(supervisor.is_ready());
        assert!(supervisor.capabilities().is_some());
        supervisor.stop().await;
        assert_eq!(supervisor.status(), &RuntimeStatus::NotStarted);
    }
}
