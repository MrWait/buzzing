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
        self.status = RuntimeStatus::Starting;
        write_default_config(&self.paths)?;

        let mut cfg = RuntimeConfig::new(&self.bin, &self.paths.root);
        cfg.extra_env = extra_env;
        cfg.event_sink = event_sink;
        cfg.permission_mode = self.permission_mode;
        let client =
            AcpClient::spawn(&cfg).map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;
        let capabilities = client
            .initialize()
            .await
            .map_err(|e| AiError::RuntimeUnavailable(e.to_string()))?;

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
        self.stop().await;
        self.start().await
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
