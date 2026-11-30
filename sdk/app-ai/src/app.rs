use crate::acp::PermissionPending;
use crate::config::PermissionPolicy;
use crate::error::AiError;
use crate::event::{AcpEvent, EventMapper};
use crate::history;
use crate::keychain::KeychainStore;
use crate::model::{ModelCatalog, ModelInfo};
use crate::provider::{remove_provider_config, ProviderConfig, ProviderRegistry};
use crate::runtime::{RuntimePaths, RuntimeStatus};
use crate::session::{SessionManager, SessionSummary};
use crate::store::AiStore;
use crate::supervisor::RuntimeSupervisor;
use anyhow::{anyhow, Result};
use async_trait::async_trait;
use prost::Message;
use proto::idl::ai_local as pb;
use proto::idl::command::Command;
use serde_json::{json, Value};
use service::ai::BizAi;
use service::{AppTrait, Event, InitRequest, LoginRequest};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex as StdMutex};
use tokio::sync::{Mutex, MutexGuard};

struct AiState {
    supervisor: RuntimeSupervisor,
    store: AiStore,
    sessions: SessionManager,
}

/// SDK-side AI app. Commands arrive through the existing `invoke` FFI entry
/// using the `Command::AiLocal*` segment (2100-2199).
#[derive(Clone)]
pub struct AppAi {
    inner: Arc<Mutex<Option<AiState>>>,
    paths: Arc<StdMutex<Option<RuntimePaths>>>,
    cancel: Arc<StdMutex<Option<tokio::sync::mpsc::UnboundedSender<Value>>>>,
    permissions: Arc<StdMutex<Option<PermissionPending>>>,
    /// request_id -> (session_id, action) for audit logging.
    permission_meta: Arc<StdMutex<HashMap<String, (String, String)>>>,
}

impl AppAi {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(Mutex::new(None)),
            paths: Arc::new(StdMutex::new(None)),
            cancel: Arc::new(StdMutex::new(None)),
            permissions: Arc::new(StdMutex::new(None)),
            permission_meta: Arc::new(StdMutex::new(HashMap::new())),
        }
    }

    fn runtime_paths(&self) -> std::result::Result<RuntimePaths, AiError> {
        self.paths
            .lock()
            .map_err(|_| AiError::Storage("app-ai paths poisoned".into()))?
            .clone()
            .ok_or_else(|| AiError::Storage("app-ai not initialized".into()))
    }

    async fn ensure_state(&self) -> std::result::Result<MutexGuard<'_, Option<AiState>>, AiError> {
        let paths = self.runtime_paths()?;
        let mut guard = self.inner.lock().await;
        if let Some(state) = guard.as_mut() {
            // A crashed opencode child should not require an app restart.
            if state.supervisor.check_health().await? {
                if let Some(client) = state.supervisor.client() {
                    *self.cancel.lock().unwrap() = Some(client.cancel_handle());
                    *self.permissions.lock().unwrap() = Some(client.permission_pending());
                }
            }
        }
        if guard.is_none() {
            // Rebuild the BYOK provider config and child env on every start so
            // settings changes take effect after a runtime restart.
            let registry = ProviderRegistry::load(&paths).unwrap_or_default();
            let keychain = KeychainStore::new();
            let mut extra_env = Vec::new();
            for provider in &registry.providers {
                if let Ok(Some(secret)) = provider.load_key(&keychain) {
                    extra_env.extend(provider.env(&secret));
                }
                if let Err(err) = provider.write(&paths) {
                    tracing::warn!(provider = %provider.id, error = %err, "write provider config failed");
                }
            }
            tracing::info!(root = %paths.root.display(), "starting AI runtime");
            let mut supervisor = RuntimeSupervisor::new(paths.clone())?;
            let (event_tx, event_rx) = tokio::sync::mpsc::unbounded_channel();
            let store = AiStore::open(&paths)?;
            let policy = load_permission_policy(&store)?;
            crate::config::write_permissions(&paths, &policy)?;
            tokio::spawn(event_pump(
                event_rx,
                store.clone(),
                self.permission_meta.clone(),
            ));
            supervisor
                .start_with_events(extra_env, Some(event_tx))
                .await?;
            tracing::info!("AI runtime ready");
            if let Some(client) = supervisor.client() {
                *self.cancel.lock().unwrap() = Some(client.cancel_handle());
                *self.permissions.lock().unwrap() = Some(client.permission_pending());
            }
            let sessions = SessionManager::new(store.clone());
            *guard = Some(AiState {
                supervisor,
                store,
                sessions,
            });
        }
        Ok(guard)
    }

    async fn stop_runtime(&self) {
        let mut guard = self.inner.lock().await;
        if let Some(state) = guard.as_mut() {
            state.supervisor.stop().await;
        }
        *guard = None;
    }
}

impl Default for AppAi {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl AppTrait for AppAi {
    fn init(&self, req: &InitRequest) -> Result<()> {
        let root = if req.storage_path.is_empty() {
            RuntimePaths::default_root()
        } else {
            PathBuf::from(&req.storage_path).join("ai")
        };
        let paths = RuntimePaths::new(root).map_err(|e| anyhow!(e.to_string()))?;
        let mut slot = self
            .paths
            .lock()
            .map_err(|_| anyhow!("app-ai paths poisoned"))?;
        *slot = Some(paths);
        Ok(())
    }

    fn uninit(&self) -> Result<()> {
        Ok(())
    }

    fn login(&self, _req: &LoginRequest) -> Result<()> {
        Ok(())
    }

    fn logout(&self) -> Result<()> {
        let this = self.clone();
        tokio::spawn(async move {
            this.stop_runtime().await;
        });
        Ok(())
    }

    async fn on_ffi_command(&self, command: i32, params: &[u8]) -> Result<(i32, Vec<u8>)> {
        let command = match Command::try_from(command) {
            Ok(cmd) => cmd,
            Err(_) => return Ok(error_response("unknown AI command")),
        };
        let local_cmd = match local_cmd(command) {
            Some(cmd) => cmd,
            None => return Ok(error_response("not an AI local command")),
        };
        let request = match pb::AiLocalRequest::decode(params) {
            Ok(req) => req,
            Err(err) => return Ok(error_response(&format!("decode request: {err}"))),
        };
        if request.cmd != local_cmd as i32 {
            return Ok(error_response("command/payload mismatch"));
        }
        let payload = request.payload;
        match dispatch(self, local_cmd, payload).await {
            Ok(bytes) => Ok(ok_response(bytes)),
            Err(err) => Ok(error_response(&err.to_string())),
        }
    }

    async fn on_net_command(&self, _source: i32, _command: i32, _params: &[u8]) -> Result<()> {
        Err(anyhow!("app-ai has no net commands"))
    }

    fn on_event(&self, _event: Event, _params: &[u8]) {}

    fn ffi_commands(&self) -> Vec<i32> {
        AI_COMMANDS.iter().map(|cmd| *cmd as i32).collect()
    }
}

impl BizAi for AppAi {}

async fn dispatch(app: &AppAi, cmd: pb::AiLocalCmd, payload: Vec<u8>) -> Result<Vec<u8>> {
    match cmd {
        pb::AiLocalCmd::AiLocalRuntimeStatus => {
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let status = pb::RuntimeStatus {
                state: state.supervisor.status().as_str().to_string(),
                version: state.supervisor.version().to_string(),
                bin: state.supervisor.bin().display().to_string(),
                error: match state.supervisor.status() {
                    RuntimeStatus::Unavailable(e) | RuntimeStatus::Crashed(e) => e.clone(),
                    _ => String::new(),
                },
            };
            Ok(status.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalRuntimeRestart => {
            app.stop_runtime().await;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalRuntimeDiagnose => {
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let paths = app.runtime_paths().map_err(err)?;
            let home = std::env::var("HOME").unwrap_or_default();
            let redact = |value: &str| -> String {
                if home.is_empty() {
                    value.to_string()
                } else {
                    value.replace(&home, "~")
                }
            };
            let registry = ProviderRegistry::load(&paths).unwrap_or_default();
            let keychain = KeychainStore::new();
            let providers: Vec<Value> = registry
                .providers
                .iter()
                .map(|p| {
                    json!({
                        "id": p.id,
                        "base_url": p.base_url,
                        "has_key": p.load_key(&keychain).ok().flatten().is_some(),
                        "models": p.models.len(),
                    })
                })
                .collect();
            let workspaces = state.store.list_workspaces().unwrap_or_default();
            let mut session_count = 0;
            for workspace in &workspaces {
                session_count += state
                    .store
                    .list_session_index(workspace.id)
                    .map(|rows| rows.len())
                    .unwrap_or(0);
            }
            let status = state.supervisor.status();
            let diagnose = json!({
                "runtime": {
                    "state": status.as_str(),
                    "version": state.supervisor.version(),
                    "bin": redact(&state.supervisor.bin().display().to_string()),
                    "error": match status {
                        RuntimeStatus::Unavailable(e) | RuntimeStatus::Crashed(e) => e.clone(),
                        _ => String::new(),
                    },
                },
                "capabilities": state.supervisor.capabilities(),
                "paths": {
                    "root": redact(&paths.root.display().to_string()),
                    "logs": redact(&paths.log_dir.display().to_string()),
                },
                "providers": providers,
                "workspaces": workspaces.len(),
                "sessions": session_count,
                "permission_mode": "manual",
            });
            let text = serde_json::to_string_pretty(&diagnose).unwrap_or_default();
            Ok(pb::DiagnoseResult { json: text }.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalSessionCreate => {
            let req = pb::SessionCreateRequest::decode(payload.as_slice())?;
            let mut guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_mut().ok_or_else(|| anyhow!("runtime not ready"))?;
            let workspace = if req.workspace_path.is_empty() {
                state
                    .store
                    .global_workspace()
                    .map_err(err)?
                    .map(|w| PathBuf::from(w.path))
                    .ok_or_else(|| anyhow!("global workspace missing"))?
            } else {
                PathBuf::from(&req.workspace_path)
            };
            let summary = state
                .sessions
                .create(
                    state
                        .supervisor
                        .client_mut()
                        .ok_or_else(|| anyhow!("runtime client missing"))?,
                    &workspace,
                    non_empty(&req.model),
                    non_empty(&req.mode),
                )
                .await
                .map_err(err)?;
            Ok(summary_to_proto(&summary).encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalSessionList => {
            let req = pb::SessionListRequest::decode(payload.as_slice())?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let sessions = state
                .sessions
                .list_for_workspace(&PathBuf::from(&req.workspace_path))
                .map_err(err)?;
            Ok(pb::SessionList {
                sessions: sessions.iter().map(summary_to_proto).collect(),
            }
            .encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalPromptSend => {
            let req = pb::PromptRequest::decode(payload.as_slice())?;
            let mut guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_mut().ok_or_else(|| anyhow!("runtime not ready"))?;
            let client = state
                .supervisor
                .client_mut()
                .ok_or_else(|| anyhow!("runtime client missing"))?;
            let mut files = Vec::new();
            for reference in &req.attachments {
                files.push(
                    crate::attachment::inspect(std::path::Path::new(&reference.path))
                        .map_err(err)?,
                );
            }
            let prompt_text =
                crate::attachment::append_to_prompt(&req.text, &files).map_err(err)?;
            let (result, text) = state
                .sessions
                .prompt_with_text(client, &req.session_id, &prompt_text)
                .await
                .map_err(err)?;
            tracing::info!(
                session_id = %req.session_id,
                stop_reason = result.get("stopReason").and_then(|v| v.as_str()).unwrap_or(""),
                text_len = text.len(),
                "prompt finished"
            );
            Ok(prompt_result(&result, &text).encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalPromptCancel => {
            let req = pb::SessionRef::decode(payload.as_slice())?;
            let cancel = app
                .cancel
                .lock()
                .map_err(|_| anyhow!("cancel handle poisoned"))?
                .clone()
                .ok_or_else(|| anyhow!("runtime not ready"))?;
            cancel
                .send(json!({
                    "jsonrpc": "2.0",
                    "method": "session/cancel",
                    "params": { "sessionId": req.session_id }
                }))
                .map_err(|_| anyhow!("runtime writer closed"))?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalSessionPin => {
            let req = pb::SessionPinRequest::decode(payload.as_slice())?;
            let mut guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_mut().ok_or_else(|| anyhow!("runtime not ready"))?;
            let summary = state
                .sessions
                .set_pinned(&req.session_id, req.pinned)
                .map_err(err)?;
            Ok(summary_to_proto(&summary).encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalSessionRename => {
            let req = pb::SessionRenameRequest::decode(payload.as_slice())?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let summary = state
                .sessions
                .rename(&req.session_id, &req.title)
                .map_err(err)?;
            Ok(summary_to_proto(&summary).encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalSessionDelete => {
            let req = pb::SessionRef::decode(payload.as_slice())?;
            let mut guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_mut().ok_or_else(|| anyhow!("runtime not ready"))?;
            state
                .sessions
                .delete(
                    state
                        .supervisor
                        .client_mut()
                        .ok_or_else(|| anyhow!("runtime client missing"))?,
                    &req.session_id,
                )
                .await
                .map_err(err)?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalSessionLoad => {
            let req = pb::SessionLoadRequest::decode(payload.as_slice())?;
            let mut guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_mut().ok_or_else(|| anyhow!("runtime not ready"))?;
            state
                .sessions
                .load(
                    state
                        .supervisor
                        .client_mut()
                        .ok_or_else(|| anyhow!("runtime client missing"))?,
                    &req.session_id,
                    &PathBuf::from(&req.workspace_path),
                )
                .await
                .map_err(err)?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalSessionFork => {
            let req = pb::SessionForkRequest::decode(payload.as_slice())?;
            let mut guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_mut().ok_or_else(|| anyhow!("runtime not ready"))?;
            let summary = state
                .sessions
                .fork(
                    state
                        .supervisor
                        .client_mut()
                        .ok_or_else(|| anyhow!("runtime client missing"))?,
                    &req.session_id,
                    &PathBuf::from(&req.workspace_path),
                )
                .await
                .map_err(err)?;
            Ok(summary_to_proto(&summary).encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalPermissionReply => {
            let req = pb::PermissionReply::decode(payload.as_slice())?;
            let pending = app
                .permissions
                .lock()
                .map_err(|_| anyhow!("permission map poisoned"))?
                .clone()
                .ok_or_else(|| anyhow!("runtime not ready"))?;
            let outcome = if req.option_id.is_empty() {
                json!({ "outcome": { "outcome": "cancelled" } })
            } else {
                json!({
                    "outcome": { "outcome": "selected", "optionId": req.option_id }
                })
            };
            if let Some(tx) = pending.lock().await.remove(&req.request_id) {
                let _ = tx.send(outcome);
            }
            let meta = app
                .permission_meta
                .lock()
                .map_err(|_| anyhow!("permission meta poisoned"))?
                .remove(&req.request_id);
            if let Some((session_id, action)) = meta {
                if let Ok(guard) = app.ensure_state().await {
                    if let Some(state) = guard.as_ref() {
                        let decision = if req.option_id.is_empty() {
                            "cancelled"
                        } else {
                            &req.option_id
                        };
                        if let Err(err) = state.store.record_approval(
                            &session_id,
                            &action,
                            &req.request_id,
                            decision,
                            "",
                        ) {
                            tracing::warn!(error = %err, "record approval failed");
                        }
                    }
                }
            }
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalConfigGet => {
            let req = pb::ConfigGet::decode(payload.as_slice())?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let row = state
                .store
                .get_session_index(&req.session_id)
                .map_err(err)?
                .ok_or_else(|| anyhow!("session not found"))?;
            Ok(pb::ConfigResult {
                model: row.model.unwrap_or_default(),
                mode: row.mode.unwrap_or_default(),
                config_json: "{}".into(),
            }
            .encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalConfigSet => {
            let req = pb::ConfigSet::decode(payload.as_slice())?;
            let mut guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_mut().ok_or_else(|| anyhow!("runtime not ready"))?;
            let client = state
                .supervisor
                .client_mut()
                .ok_or_else(|| anyhow!("runtime client missing"))?;
            if req.config_id == "mode" {
                client.set_mode(&req.session_id, &req.value).await?;
            } else {
                client.set_model(&req.session_id, &req.value).await?;
            }
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalWorkspaceOpen => {
            let req = pb::Workspace::decode(payload.as_slice())?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let path = PathBuf::from(&req.path);
            if state.store.get_workspace(&req.path).map_err(err)?.is_some() {
                state.store.touch_workspace(&req.path).map_err(err)?;
            } else {
                state
                    .store
                    .upsert_workspace(
                        &req.path,
                        &if req.name.is_empty() {
                            path.to_string_lossy().to_string()
                        } else {
                            req.name
                        },
                        None,
                    )
                    .map_err(err)?;
            }
            let row = state
                .store
                .get_workspace(&req.path)
                .map_err(err)?
                .ok_or_else(|| anyhow!("workspace missing after open"))?;
            Ok(workspace_to_proto(&row).encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalWorkspaceList => {
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let workspaces = state.store.list_workspaces().map_err(err)?;
            Ok(pb::WorkspaceList {
                workspaces: workspaces
                    .into_iter()
                    .map(|w| workspace_to_proto(&w))
                    .collect(),
            }
            .encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalModelList => {
            let builtin = ModelCatalog::builtin();
            let registry =
                ProviderRegistry::load(&app.runtime_paths().map_err(err)?).unwrap_or_default();
            let mut models = builtin.models;
            models.extend(registry.models());
            Ok(pb::ModelList {
                models: models
                    .into_iter()
                    .map(|m| pb::ModelInfo {
                        id: m.id,
                        provider: m.provider,
                        name: m.name,
                        capabilities: m.capabilities,
                    })
                    .collect(),
            }
            .encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalHistorySearch => {
            let req = pb::HistorySearchRequest::decode(payload.as_slice())?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let limit = if req.limit > 0 { req.limit as i64 } else { 50 };
            let sessions = state.sessions.search(&req.query, limit).map_err(err)?;
            Ok(pb::HistorySearchResult {
                sessions: sessions.iter().map(summary_to_proto).collect(),
            }
            .encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalSessionExport => {
            let req = pb::SessionExportRequest::decode(payload.as_slice())?;
            let mut guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_mut().ok_or_else(|| anyhow!("runtime not ready"))?;
            let format = if req.format.is_empty() {
                "markdown"
            } else {
                &req.format
            };
            let text = history::export_session(
                state
                    .supervisor
                    .client_mut()
                    .ok_or_else(|| anyhow!("runtime client missing"))?,
                &state.sessions,
                &req.session_id,
                &PathBuf::from(&req.workspace_path),
                format,
            )
            .await
            .map_err(err)?;
            Ok(text.into_bytes())
        }
        pb::AiLocalCmd::AiLocalProviderList => {
            let paths = app.runtime_paths().map_err(err)?;
            let registry = ProviderRegistry::load(&paths).map_err(err)?;
            let keychain = KeychainStore::new();
            let providers = registry
                .providers
                .iter()
                .map(|p| {
                    let has_key = p.load_key(&keychain).ok().flatten().is_some();
                    provider_to_proto(p, has_key)
                })
                .collect();
            Ok(pb::ProviderList { providers }.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalProviderSet => {
            let req = pb::ProviderSetRequest::decode(payload.as_slice())?;
            if req.id.trim().is_empty() || req.base_url.trim().is_empty() {
                return Err(anyhow!("provider id and base_url are required"));
            }
            let mut models = Vec::new();
            for id in &req.models {
                let id = id.trim();
                if id.is_empty() {
                    continue;
                }
                let short = id.split_once('/').map(|(_, v)| v).unwrap_or(id);
                models.push(ModelInfo {
                    id: format!("{}/{}", req.id, short),
                    provider: req.id.clone(),
                    name: short.to_string(),
                    capabilities: vec!["text".into(), "tool".into()],
                    default: false,
                });
            }
            let name = if req.name.trim().is_empty() {
                req.id.clone()
            } else {
                req.name.clone()
            };
            let provider = ProviderConfig::openai_compatible(
                req.id.clone(),
                name,
                req.base_url.trim(),
                models,
            );
            let paths = app.runtime_paths().map_err(err)?;
            let keychain = KeychainStore::new();
            if !req.api_key.is_empty() {
                provider.store_key(&keychain, &req.api_key).map_err(err)?;
            }
            provider.write(&paths).map_err(err)?;
            let mut registry = ProviderRegistry::load(&paths).map_err(err)?;
            registry.upsert(provider.clone());
            registry.save(&paths).map_err(err)?;
            let has_key = provider.load_key(&keychain).ok().flatten().is_some();
            Ok(provider_to_proto(&provider, has_key).encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalProviderDelete => {
            let req = pb::ProviderRef::decode(payload.as_slice())?;
            let paths = app.runtime_paths().map_err(err)?;
            let mut registry = ProviderRegistry::load(&paths).map_err(err)?;
            if let Some(provider) = registry.remove(&req.id) {
                let keychain = KeychainStore::new();
                provider.delete_key(&keychain).map_err(err)?;
            }
            registry.save(&paths).map_err(err)?;
            remove_provider_config(&paths, &req.id).map_err(err)?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalProviderTest => {
            let req = pb::ProviderRef::decode(payload.as_slice())?;
            let paths = app.runtime_paths().map_err(err)?;
            let registry = ProviderRegistry::load(&paths).map_err(err)?;
            let provider = registry
                .get(&req.id)
                .ok_or_else(|| anyhow!("provider not found"))?;
            let keychain = KeychainStore::new();
            let secret = provider.load_key(&keychain).map_err(err)?;
            let url = format!("{}/models", provider.base_url.trim_end_matches('/'));
            let client = reqwest::Client::builder()
                .timeout(std::time::Duration::from_secs(8))
                .build()
                .map_err(|e| anyhow!("http client: {e}"))?;
            let mut request = client.get(&url);
            if let Some(secret) = secret.as_deref() {
                request = request.bearer_auth(secret);
            }
            let result = match request.send().await {
                Ok(response) => {
                    let status = response.status().as_u16();
                    let body = response.text().await.unwrap_or_default();
                    if (200..300).contains(&status) {
                        pb::ProviderTestResult {
                            ok: true,
                            status: status as i32,
                            message: format!("HTTP {status}"),
                        }
                    } else {
                        let error = crate::provider::classify_error(status, &body);
                        pb::ProviderTestResult {
                            ok: false,
                            status: status as i32,
                            message: format!("{}: {error}", error.code()),
                        }
                    }
                }
                Err(err) => pb::ProviderTestResult {
                    ok: false,
                    status: 0,
                    message: err.to_string(),
                },
            };
            Ok(result.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalAttachmentAdd => {
            let req = pb::AttachmentAddRequest::decode(payload.as_slice())?;
            let attachment =
                crate::attachment::inspect(std::path::Path::new(&req.path)).map_err(err)?;
            Ok(pb::AttachmentRef {
                path: attachment.path,
                mime: attachment.mime,
                size_bytes: attachment.size_bytes,
                sha256: attachment.sha256,
            }
            .encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalAttachmentRemove => {
            // Attachments live in the composer; nothing to persist here.
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalRevertFile => {
            let req = pb::RevertFileRequest::decode(payload.as_slice())?;
            let workspace = std::fs::canonicalize(&req.workspace_path)
                .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", req.workspace_path)))?;
            let target = PathBuf::from(&req.path);
            let target = if target.exists() {
                std::fs::canonicalize(&target)
                    .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", target.display())))?
            } else {
                let parent = target
                    .parent()
                    .map(std::fs::canonicalize)
                    .transpose()
                    .map_err(|e| AiError::WorkspaceInvalid(format!("revert parent: {e}")))?;
                match (parent, target.file_name()) {
                    (Some(parent), Some(name)) => parent.join(name),
                    _ => return Err(anyhow!("invalid revert path")),
                }
            };
            if !target.starts_with(&workspace) {
                return Err(AiError::WorkspaceInvalid(
                    "revert path is outside the workspace".into(),
                )
                .into());
            }
            if req.old_text.is_empty() {
                if target.exists() {
                    std::fs::remove_file(&target).map_err(|e| {
                        AiError::Storage(format!("remove {}: {e}", target.display()))
                    })?;
                }
            } else {
                std::fs::write(&target, req.old_text.as_bytes())
                    .map_err(|e| AiError::Storage(format!("revert {}: {e}", target.display())))?;
            }
            tracing::info!(path = %target.display(), "reverted file from tool diff");
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalFsList => {
            let req = pb::FsListRequest::decode(payload.as_slice())?;
            let workspace = std::fs::canonicalize(&req.workspace_path)
                .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", req.workspace_path)))?;
            let relative = PathBuf::from(&req.relative_path);
            if relative.is_absolute()
                || relative
                    .components()
                    .any(|c| matches!(c, std::path::Component::ParentDir))
            {
                return Err(anyhow!("invalid relative path"));
            }
            let dir = if relative.as_os_str().is_empty() {
                workspace.clone()
            } else {
                std::fs::canonicalize(workspace.join(&relative))
                    .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", req.relative_path)))?
            };
            if !dir.starts_with(&workspace) {
                return Err(AiError::WorkspaceInvalid("path outside workspace".into()).into());
            }
            let mut entries = Vec::new();
            let read = std::fs::read_dir(&dir)
                .map_err(|e| AiError::Storage(format!("read {}: {e}", dir.display())))?;
            for entry in read.flatten().take(500) {
                let file_type = match entry.file_type() {
                    Ok(value) => value,
                    Err(_) => continue,
                };
                if file_type.is_symlink() {
                    continue;
                }
                let metadata = match entry.metadata() {
                    Ok(value) => value,
                    Err(_) => continue,
                };
                entries.push(pb::FsEntry {
                    name: entry.file_name().to_string_lossy().to_string(),
                    path: entry.path().display().to_string(),
                    is_dir: metadata.is_dir(),
                    size_bytes: metadata.len() as i64,
                });
            }
            entries.sort_by(|a, b| {
                b.is_dir
                    .cmp(&a.is_dir)
                    .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            });
            Ok(pb::FsList {
                entries,
                relative_path: relative.display().to_string(),
            }
            .encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalPermissionGet => {
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let policy = load_permission_policy(&state.store).map_err(err)?;
            Ok(pb::PermissionPolicy {
                edit: policy.edit,
                shell: policy.shell,
                external_directory: policy.external_directory,
                read_env: policy.read_env,
            }
            .encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalPermissionSet => {
            let req = pb::PermissionPolicy::decode(payload.as_slice())?;
            let policy = PermissionPolicy {
                edit: req.edit,
                shell: req.shell,
                external_directory: req.external_directory,
                read_env: req.read_env,
            };
            policy.validate().map_err(err)?;
            let paths = app.runtime_paths().map_err(err)?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            state
                .store
                .set_setting("permission.edit", &policy.edit)
                .map_err(err)?;
            state
                .store
                .set_setting("permission.shell", &policy.shell)
                .map_err(err)?;
            state
                .store
                .set_setting("permission.external_directory", &policy.external_directory)
                .map_err(err)?;
            state
                .store
                .set_setting("permission.read_env", &policy.read_env)
                .map_err(err)?;
            crate::config::write_permissions(&paths, &policy).map_err(err)?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalFsSearch => {
            let req = pb::FsSearchRequest::decode(payload.as_slice())?;
            let (entries, truncated) = crate::fs::search(
                std::path::Path::new(&req.workspace_path),
                &req.query,
                req.limit,
            )
            .map_err(err)?;
            Ok(pb::FsSearchResult { entries, truncated }.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalFsGrep => {
            let req = pb::FsGrepRequest::decode(payload.as_slice())?;
            let (matches, truncated) = crate::fs::grep(
                std::path::Path::new(&req.workspace_path),
                &req.query,
                req.limit,
                req.case_sensitive,
            )
            .map_err(err)?;
            Ok(pb::FsGrepResult { matches, truncated }.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalFsTree => {
            let req = pb::FsTreeRequest::decode(payload.as_slice())?;
            let (entries, truncated) = crate::fs::tree(
                std::path::Path::new(&req.workspace_path),
                req.max_depth,
                req.max_entries,
            )
            .map_err(err)?;
            Ok(pb::FsTreeResult { entries, truncated }.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalWorkspaceGroups => {
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let workspaces = state.store.list_group_workspaces().map_err(err)?;
            let mut groups = Vec::new();
            for workspace in workspaces {
                let sessions = state.store.list_session_index(workspace.id).map_err(err)?;
                groups.push(pb::WorkspaceGroup {
                    workspace: Some(workspace_to_proto(&workspace)),
                    sessions: sessions
                        .iter()
                        .map(|row| summary_to_proto(&SessionSummary::from(row.clone())))
                        .collect(),
                });
            }
            Ok(pb::WorkspaceGroupList { groups }.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalWorkspacePin => {
            let req = pb::WorkspacePinRequest::decode(payload.as_slice())?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            state
                .store
                .set_workspace_pinned(&req.path, req.pinned)
                .map_err(err)?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalWorkspaceRename => {
            let req = pb::WorkspaceRenameRequest::decode(payload.as_slice())?;
            let name = req.name.trim();
            if name.is_empty() {
                return Err(anyhow!("workspace name is required"));
            }
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            state.store.rename_workspace(&req.path, name).map_err(err)?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalWorkspaceRemove => {
            let req = pb::WorkspaceRef::decode(payload.as_slice())?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            state
                .store
                .remove_workspace_to_global(&req.path)
                .map_err(err)?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalWorkspaceReveal => {
            let req = pb::WorkspaceRef::decode(payload.as_slice())?;
            let guard = app.ensure_state().await.map_err(err)?;
            let state = guard.as_ref().ok_or_else(|| anyhow!("runtime not ready"))?;
            let workspace = state
                .store
                .get_workspace(&req.path)
                .map_err(err)?
                .ok_or_else(|| anyhow!("workspace not found"))?;
            if workspace.hidden || workspace.kind == "global" {
                return Err(anyhow!("workspace cannot be revealed"));
            }
            let mut command = if cfg!(target_os = "macos") {
                let mut c = std::process::Command::new("open");
                c.arg(&workspace.path);
                c
            } else if cfg!(target_os = "windows") {
                let mut c = std::process::Command::new("explorer");
                c.arg(&workspace.path);
                c
            } else {
                let mut c = std::process::Command::new("xdg-open");
                c.arg(&workspace.path);
                c
            };
            command.spawn().map_err(|e| anyhow!("open folder: {e}"))?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalSkillList => {
            let req = pb::SkillListRequest::decode(payload.as_slice())?;
            let root = skill_root(app, &req.workspace_path, &req.scope)?;
            let skills = crate::skill::list(&root).map_err(err)?;
            Ok(pb::SkillList { skills }.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalSkillAdd => {
            let req = pb::SkillAddRequest::decode(payload.as_slice())?;
            let root = skill_root(app, &req.workspace_path, &req.scope)?;
            let skill =
                crate::skill::add(&root, &req.id, &req.name, &req.description, &req.content)
                    .map_err(err)?;
            Ok(skill.encode_to_vec())
        }
        pb::AiLocalCmd::AiLocalSkillRemove => {
            let req = pb::SkillRef::decode(payload.as_slice())?;
            let root = skill_root(app, &req.workspace_path, &req.scope)?;
            crate::skill::remove(&root, &req.id).map_err(err)?;
            Ok(Vec::new())
        }
        pb::AiLocalCmd::AiLocalSkillEnable => {
            let req = pb::SkillSetEnabled::decode(payload.as_slice())?;
            let root = skill_root(app, &req.workspace_path, &req.scope)?;
            let skill = crate::skill::set_enabled(&root, &req.id, req.enabled).map_err(err)?;
            Ok(skill.encode_to_vec())
        }
        _ => Err(anyhow!("AI local command not implemented")),
    }
}

const AI_COMMANDS: &[Command] = &[
    Command::AiLocalRuntimeStatus,
    Command::AiLocalRuntimeRestart,
    Command::AiLocalRuntimeDiagnose,
    Command::AiLocalSessionCreate,
    Command::AiLocalSessionList,
    Command::AiLocalSessionLoad,
    Command::AiLocalSessionDelete,
    Command::AiLocalSessionFork,
    Command::AiLocalSessionRename,
    Command::AiLocalSessionPin,
    Command::AiLocalPromptSend,
    Command::AiLocalPromptCancel,
    Command::AiLocalPermissionReply,
    Command::AiLocalQuestionReply,
    Command::AiLocalConfigGet,
    Command::AiLocalConfigSet,
    Command::AiLocalPermissionGet,
    Command::AiLocalPermissionSet,
    Command::AiLocalWorkspaceOpen,
    Command::AiLocalWorkspaceList,
    Command::AiLocalWorkspaceRecent,
    Command::AiLocalModelList,
    Command::AiLocalProviderTest,
    Command::AiLocalProviderList,
    Command::AiLocalProviderSet,
    Command::AiLocalProviderDelete,
    Command::AiLocalSkillList,
    Command::AiLocalSkillAdd,
    Command::AiLocalSkillRemove,
    Command::AiLocalSkillEnable,
    Command::AiLocalAttachmentAdd,
    Command::AiLocalAttachmentRemove,
    Command::AiLocalHistorySearch,
    Command::AiLocalSessionExport,
    Command::AiLocalRevertFile,
    Command::AiLocalFsList,
    Command::AiLocalFsSearch,
    Command::AiLocalFsGrep,
    Command::AiLocalFsTree,
    Command::AiLocalWorkspaceGroups,
    Command::AiLocalWorkspacePin,
    Command::AiLocalWorkspaceRename,
    Command::AiLocalWorkspaceRemove,
    Command::AiLocalWorkspaceReveal,
];

fn local_cmd(command: Command) -> Option<pb::AiLocalCmd> {
    Some(match command {
        Command::AiLocalRuntimeStatus => pb::AiLocalCmd::AiLocalRuntimeStatus,
        Command::AiLocalRuntimeRestart => pb::AiLocalCmd::AiLocalRuntimeRestart,
        Command::AiLocalRuntimeDiagnose => pb::AiLocalCmd::AiLocalRuntimeDiagnose,
        Command::AiLocalSessionCreate => pb::AiLocalCmd::AiLocalSessionCreate,
        Command::AiLocalSessionList => pb::AiLocalCmd::AiLocalSessionList,
        Command::AiLocalSessionLoad => pb::AiLocalCmd::AiLocalSessionLoad,
        Command::AiLocalSessionDelete => pb::AiLocalCmd::AiLocalSessionDelete,
        Command::AiLocalSessionFork => pb::AiLocalCmd::AiLocalSessionFork,
        Command::AiLocalSessionRename => pb::AiLocalCmd::AiLocalSessionRename,
        Command::AiLocalSessionPin => pb::AiLocalCmd::AiLocalSessionPin,
        Command::AiLocalPromptSend => pb::AiLocalCmd::AiLocalPromptSend,
        Command::AiLocalPromptCancel => pb::AiLocalCmd::AiLocalPromptCancel,
        Command::AiLocalPermissionReply => pb::AiLocalCmd::AiLocalPermissionReply,
        Command::AiLocalQuestionReply => pb::AiLocalCmd::AiLocalQuestionReply,
        Command::AiLocalConfigGet => pb::AiLocalCmd::AiLocalConfigGet,
        Command::AiLocalConfigSet => pb::AiLocalCmd::AiLocalConfigSet,
        Command::AiLocalPermissionGet => pb::AiLocalCmd::AiLocalPermissionGet,
        Command::AiLocalPermissionSet => pb::AiLocalCmd::AiLocalPermissionSet,
        Command::AiLocalWorkspaceOpen => pb::AiLocalCmd::AiLocalWorkspaceOpen,
        Command::AiLocalWorkspaceList => pb::AiLocalCmd::AiLocalWorkspaceList,
        Command::AiLocalWorkspaceRecent => pb::AiLocalCmd::AiLocalWorkspaceRecent,
        Command::AiLocalModelList => pb::AiLocalCmd::AiLocalModelList,
        Command::AiLocalProviderTest => pb::AiLocalCmd::AiLocalProviderTest,
        Command::AiLocalProviderList => pb::AiLocalCmd::AiLocalProviderList,
        Command::AiLocalProviderSet => pb::AiLocalCmd::AiLocalProviderSet,
        Command::AiLocalProviderDelete => pb::AiLocalCmd::AiLocalProviderDelete,
        Command::AiLocalSkillList => pb::AiLocalCmd::AiLocalSkillList,
        Command::AiLocalSkillAdd => pb::AiLocalCmd::AiLocalSkillAdd,
        Command::AiLocalSkillRemove => pb::AiLocalCmd::AiLocalSkillRemove,
        Command::AiLocalSkillEnable => pb::AiLocalCmd::AiLocalSkillEnable,
        Command::AiLocalAttachmentAdd => pb::AiLocalCmd::AiLocalAttachmentAdd,
        Command::AiLocalAttachmentRemove => pb::AiLocalCmd::AiLocalAttachmentRemove,
        Command::AiLocalHistorySearch => pb::AiLocalCmd::AiLocalHistorySearch,
        Command::AiLocalSessionExport => pb::AiLocalCmd::AiLocalSessionExport,
        Command::AiLocalRevertFile => pb::AiLocalCmd::AiLocalRevertFile,
        Command::AiLocalFsList => pb::AiLocalCmd::AiLocalFsList,
        Command::AiLocalFsSearch => pb::AiLocalCmd::AiLocalFsSearch,
        Command::AiLocalFsGrep => pb::AiLocalCmd::AiLocalFsGrep,
        Command::AiLocalFsTree => pb::AiLocalCmd::AiLocalFsTree,
        Command::AiLocalWorkspaceGroups => pb::AiLocalCmd::AiLocalWorkspaceGroups,
        Command::AiLocalWorkspacePin => pb::AiLocalCmd::AiLocalWorkspacePin,
        Command::AiLocalWorkspaceRename => pb::AiLocalCmd::AiLocalWorkspaceRename,
        Command::AiLocalWorkspaceRemove => pb::AiLocalCmd::AiLocalWorkspaceRemove,
        Command::AiLocalWorkspaceReveal => pb::AiLocalCmd::AiLocalWorkspaceReveal,
        _ => return None,
    })
}

async fn event_pump(
    mut rx: tokio::sync::mpsc::UnboundedReceiver<serde_json::Value>,
    store: AiStore,
    permission_meta: Arc<StdMutex<HashMap<String, (String, String)>>>,
) {
    while let Some(value) = rx.recv().await {
        let Some(event) = EventMapper::map(&value) else {
            continue;
        };
        if let AcpEvent::PermissionRequest {
            request_id,
            session_id,
            tool_call,
            ..
        } = &event
        {
            let action = tool_call
                .get("title")
                .or_else(|| tool_call.get("kind"))
                .and_then(Value::as_str)
                .unwrap_or("permission")
                .to_string();
            if let Ok(mut meta) = permission_meta.lock() {
                meta.insert(request_id.clone(), (session_id.clone(), action.clone()));
            }
            if let Err(err) =
                store.record_approval(session_id, &action, request_id, "requested", "")
            {
                tracing::warn!(error = %err, "record approval request failed");
            }
        }
        let local = to_local_event(&event);
        if let Ok(hub) = service::BizHub::get() {
            hub.ffi
                .ffi_push(Command::AiLocalEvent as i32, local.encode_to_vec());
        }
    }
}

fn to_local_event(event: &AcpEvent) -> pb::AiLocalEvent {
    let (event_type, session_id) = match event {
        AcpEvent::UserMessageChunk { session_id, .. } => ("user_message_chunk", session_id),
        AcpEvent::AgentMessageChunk { session_id, .. } => ("agent_message_chunk", session_id),
        AcpEvent::AgentThoughtChunk { session_id, .. } => ("agent_thought_chunk", session_id),
        AcpEvent::ToolCall { session_id, .. } => ("tool_call", session_id),
        AcpEvent::ToolCallUpdate { session_id, .. } => ("tool_call_update", session_id),
        AcpEvent::Plan { session_id, .. } => ("plan", session_id),
        AcpEvent::Usage { session_id, .. } => ("usage", session_id),
        AcpEvent::ConfigOptions { session_id, .. } => ("config_options", session_id),
        AcpEvent::AvailableCommands { session_id, .. } => ("available_commands", session_id),
        AcpEvent::PermissionRequest { session_id, .. } => ("permission_request", session_id),
        AcpEvent::ElicitationRequest { session_id, .. } => ("elicitation_request", session_id),
        AcpEvent::SessionInfo { session_id, .. } => ("session_info", session_id),
        AcpEvent::Unknown { session_id, .. } => ("unknown", session_id),
    };
    pb::AiLocalEvent {
        event_type: event_type.to_string(),
        session_id: session_id.clone(),
        payload_json: serde_json::to_string(event).unwrap_or_default(),
    }
}

fn skill_root(app: &AppAi, workspace: &str, scope: &str) -> Result<PathBuf> {
    if scope == "global" {
        Ok(app.runtime_paths()?.config_dir.join("opencode/skills"))
    } else {
        let workspace =
            std::fs::canonicalize(workspace).map_err(|e| anyhow!("{}: {e}", workspace))?;
        Ok(workspace.join(crate::skill::SKILLS_SUBDIR))
    }
}

fn load_permission_policy(store: &AiStore) -> std::result::Result<PermissionPolicy, AiError> {
    let defaults = PermissionPolicy::default();
    let get = |key: &str, default: &str| -> String {
        store
            .get_setting(key)
            .ok()
            .flatten()
            .filter(|value| PermissionPolicy::is_valid_effect(value))
            .unwrap_or_else(|| default.to_string())
    };
    Ok(PermissionPolicy {
        edit: get("permission.edit", &defaults.edit),
        shell: get("permission.shell", &defaults.shell),
        external_directory: get(
            "permission.external_directory",
            &defaults.external_directory,
        ),
        read_env: get("permission.read_env", &defaults.read_env),
    })
}

fn workspace_to_proto(workspace: &crate::store::WorkspaceRow) -> pb::Workspace {
    pb::Workspace {
        id: workspace.id,
        path: workspace.path.clone(),
        name: workspace.name.clone(),
        last_opened_at: workspace.last_opened_at,
        pinned: workspace.pinned,
        hidden: workspace.hidden,
        kind: workspace.kind.clone(),
    }
}

fn provider_to_proto(provider: &ProviderConfig, has_key: bool) -> pb::ProviderInfo {
    pb::ProviderInfo {
        id: provider.id.clone(),
        name: provider.name.clone(),
        base_url: provider.base_url.clone(),
        has_key,
        models: provider.models.iter().map(|m| m.id.clone()).collect(),
        npm: provider.npm.clone(),
    }
}

fn summary_to_proto(summary: &SessionSummary) -> pb::SessionSummary {
    pb::SessionSummary {
        id: summary.id.clone(),
        workspace_id: summary.workspace_id,
        title: summary.title.clone(),
        status: summary.status.clone(),
        model: summary.model.clone().unwrap_or_default(),
        mode: summary.mode.clone().unwrap_or_default(),
        pinned: summary.pinned,
        updated_at: summary.updated_at,
    }
}

fn prompt_result(value: &serde_json::Value, text: &str) -> pb::PromptResult {
    let usage = value.get("usage").map(|usage| pb::Usage {
        input_tokens: usage
            .get("inputTokens")
            .and_then(|v| v.as_i64())
            .unwrap_or(0),
        output_tokens: usage
            .get("outputTokens")
            .and_then(|v| v.as_i64())
            .unwrap_or(0),
        total_tokens: usage
            .get("totalTokens")
            .and_then(|v| v.as_i64())
            .unwrap_or(0),
        cost_amount: String::new(),
        cost_currency: String::new(),
    });
    pb::PromptResult {
        stop_reason: value
            .get("stopReason")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .to_string(),
        usage,
        text: text.to_string(),
    }
}

fn ok_response(payload: Vec<u8>) -> (i32, Vec<u8>) {
    (
        200,
        pb::AiLocalResponse {
            code: 0,
            message: String::new(),
            payload,
        }
        .encode_to_vec(),
    )
}

fn error_response(message: &str) -> (i32, Vec<u8>) {
    (
        500,
        pb::AiLocalResponse {
            code: 500,
            message: message.to_string(),
            payload: Vec::new(),
        }
        .encode_to_vec(),
    )
}

fn err(error: AiError) -> anyhow::Error {
    anyhow!(error.to_string())
}

fn non_empty(value: &str) -> Option<&str> {
    if value.is_empty() {
        None
    } else {
        Some(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use prost::Message;

    fn init_req(root: &std::path::Path) -> InitRequest {
        InitRequest {
            device_type: 1,
            app_id: "test".into(),
            app_version: "0.1.0".into(),
            device_id: "m1-test".into(),
            log_path: root.join("logs").display().to_string(),
            storage_path: root.display().to_string(),
            locale: "zh-CN".into(),
            common_data_path: root.join("common").display().to_string(),
        }
    }

    async fn call(ai: &AppAi, cmd: pb::AiLocalCmd, payload: Vec<u8>) -> pb::AiLocalResponse {
        let req = pb::AiLocalRequest {
            cmd: cmd as i32,
            payload,
        };
        let command = command_for(cmd);
        let (code, bytes) = ai
            .on_ffi_command(command as i32, &req.encode_to_vec())
            .await
            .unwrap();
        let response = pb::AiLocalResponse::decode(bytes.as_slice()).unwrap();
        assert_eq!(code, 200, "{}", response.message);
        response
    }

    fn command_for(cmd: pb::AiLocalCmd) -> Command {
        match cmd {
            pb::AiLocalCmd::AiLocalModelList => Command::AiLocalModelList,
            pb::AiLocalCmd::AiLocalSessionCreate => Command::AiLocalSessionCreate,
            pb::AiLocalCmd::AiLocalSessionList => Command::AiLocalSessionList,
            pb::AiLocalCmd::AiLocalSessionPin => Command::AiLocalSessionPin,
            pb::AiLocalCmd::AiLocalConfigGet => Command::AiLocalConfigGet,
            pb::AiLocalCmd::AiLocalPermissionGet => Command::AiLocalPermissionGet,
            pb::AiLocalCmd::AiLocalPermissionSet => Command::AiLocalPermissionSet,
            pb::AiLocalCmd::AiLocalRuntimeDiagnose => Command::AiLocalRuntimeDiagnose,
            pb::AiLocalCmd::AiLocalPromptSend => Command::AiLocalPromptSend,
            pb::AiLocalCmd::AiLocalAttachmentAdd => Command::AiLocalAttachmentAdd,
            pb::AiLocalCmd::AiLocalSkillList => Command::AiLocalSkillList,
            pb::AiLocalCmd::AiLocalSkillAdd => Command::AiLocalSkillAdd,
            pb::AiLocalCmd::AiLocalSkillEnable => Command::AiLocalSkillEnable,
            pb::AiLocalCmd::AiLocalSkillRemove => Command::AiLocalSkillRemove,
            pb::AiLocalCmd::AiLocalRevertFile => Command::AiLocalRevertFile,
            pb::AiLocalCmd::AiLocalFsList => Command::AiLocalFsList,
            pb::AiLocalCmd::AiLocalFsSearch => Command::AiLocalFsSearch,
            pb::AiLocalCmd::AiLocalFsGrep => Command::AiLocalFsGrep,
            pb::AiLocalCmd::AiLocalFsTree => Command::AiLocalFsTree,
            pb::AiLocalCmd::AiLocalWorkspaceOpen => Command::AiLocalWorkspaceOpen,
            pb::AiLocalCmd::AiLocalWorkspaceGroups => Command::AiLocalWorkspaceGroups,
            pb::AiLocalCmd::AiLocalWorkspacePin => Command::AiLocalWorkspacePin,
            pb::AiLocalCmd::AiLocalWorkspaceRename => Command::AiLocalWorkspaceRename,
            pb::AiLocalCmd::AiLocalWorkspaceRemove => Command::AiLocalWorkspaceRemove,
            pb::AiLocalCmd::AiLocalWorkspaceGroups => Command::AiLocalWorkspaceGroups,
            pb::AiLocalCmd::AiLocalWorkspacePin => Command::AiLocalWorkspacePin,
            pb::AiLocalCmd::AiLocalWorkspaceRename => Command::AiLocalWorkspaceRename,
            pb::AiLocalCmd::AiLocalWorkspaceRemove => Command::AiLocalWorkspaceRemove,
            pb::AiLocalCmd::AiLocalWorkspaceReveal => Command::AiLocalWorkspaceReveal,
            pb::AiLocalCmd::AiLocalRuntimeStatus => Command::AiLocalRuntimeStatus,
            pb::AiLocalCmd::AiLocalProviderList => Command::AiLocalProviderList,
            pb::AiLocalCmd::AiLocalProviderSet => Command::AiLocalProviderSet,
            pb::AiLocalCmd::AiLocalProviderDelete => Command::AiLocalProviderDelete,
            _ => panic!("test command not mapped"),
        }
    }

    #[test]
    fn maps_stream_event_to_local_push() {
        let event = AcpEvent::AgentMessageChunk {
            session_id: "ses_1".into(),
            message_id: Some("m1".into()),
            text: "hello".into(),
        };
        let local = to_local_event(&event);
        assert_eq!(local.event_type, "agent_message_chunk");
        assert_eq!(local.session_id, "ses_1");
        assert!(local.payload_json.contains("hello"));
    }

    #[tokio::test]
    async fn ffi_attachment_add_validates_local_file() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();
        let file = temp.path().join("note.md");
        std::fs::write(&file, "hello").unwrap();

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalAttachmentAdd,
            pb::AttachmentAddRequest {
                path: file.display().to_string(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0, "{}", response.message);
        let attachment = pb::AttachmentRef::decode(response.payload.as_slice()).unwrap();
        assert_eq!(attachment.mime, "text/markdown");
        assert_eq!(attachment.size_bytes, 5);
        assert_eq!(attachment.sha256.len(), 64);

        let request = pb::AiLocalRequest {
            cmd: pb::AiLocalCmd::AiLocalAttachmentAdd as i32,
            payload: pb::AttachmentAddRequest {
                path: temp.path().join("missing.txt").display().to_string(),
            }
            .encode_to_vec(),
        };
        let (code, _) = ai
            .on_ffi_command(
                Command::AiLocalAttachmentAdd as i32,
                &request.encode_to_vec(),
            )
            .await
            .unwrap();
        assert_ne!(code, 200);
    }

    #[tokio::test]
    async fn ffi_global_skill_roundtrip() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSkillAdd,
            pb::SkillAddRequest {
                workspace_path: String::new(),
                id: "global-helper".into(),
                name: "Global Helper".into(),
                description: "Installed globally".into(),
                content: "Reply GLOBAL.".into(),
                scope: "global".into(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0, "{}", response.message);
        let installed = temp
            .path()
            .join("ai/config/opencode/skills/global-helper/SKILL.md");
        assert!(installed.exists());

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSkillList,
            pb::SkillListRequest {
                workspace_path: String::new(),
                scope: "global".into(),
            }
            .encode_to_vec(),
        )
        .await;
        let list = pb::SkillList::decode(response.payload.as_slice()).unwrap();
        assert_eq!(list.skills.len(), 1);

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSkillRemove,
            pb::SkillRef {
                workspace_path: String::new(),
                id: "global-helper".into(),
                scope: "global".into(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        assert!(!installed.exists());
    }

    #[tokio::test]
    async fn ffi_skill_roundtrip() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();
        let workspace = temp.path().join("workspace");
        std::fs::create_dir_all(&workspace).unwrap();

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSkillAdd,
            pb::SkillAddRequest {
                workspace_path: workspace.display().to_string(),
                id: "hello".into(),
                name: "Hello".into(),
                description: "Says hello".into(),
                content: "Reply with HELLO.".into(),
                scope: String::new(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0, "{}", response.message);
        let skill = pb::SkillInfo::decode(response.payload.as_slice()).unwrap();
        assert!(skill.enabled);
        assert!(skill.content.contains("HELLO"));

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSkillList,
            pb::SkillListRequest {
                workspace_path: workspace.display().to_string(),
                scope: String::new(),
            }
            .encode_to_vec(),
        )
        .await;
        let list = pb::SkillList::decode(response.payload.as_slice()).unwrap();
        assert_eq!(list.skills.len(), 1);

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSkillEnable,
            pb::SkillSetEnabled {
                workspace_path: workspace.display().to_string(),
                id: "hello".into(),
                enabled: false,
                scope: String::new(),
            }
            .encode_to_vec(),
        )
        .await;
        let skill = pb::SkillInfo::decode(response.payload.as_slice()).unwrap();
        assert!(!skill.enabled);

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSkillRemove,
            pb::SkillRef {
                workspace_path: workspace.display().to_string(),
                id: "hello".into(),
                scope: String::new(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
    }

    #[tokio::test]
    async fn ffi_fs_grep_finds_content() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();
        let workspace = temp.path().join("workspace");
        std::fs::create_dir_all(&workspace).unwrap();
        std::fs::write(workspace.join("a.txt"), "alpha\nneedle here\n").unwrap();

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalFsGrep,
            pb::FsGrepRequest {
                workspace_path: workspace.display().to_string(),
                query: "needle".into(),
                limit: 10,
                case_sensitive: false,
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0, "{}", response.message);
        let result = pb::FsGrepResult::decode(response.payload.as_slice()).unwrap();
        assert_eq!(result.matches.len(), 1);
        assert_eq!(result.matches[0].line, 2);
        assert!(result.matches[0].preview.contains("needle here"));
    }

    #[tokio::test]
    async fn ffi_workspace_groups_and_fs_tree() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();
        let workspace = temp.path().join("workspace");
        std::fs::create_dir_all(workspace.join("src")).unwrap();
        std::fs::write(workspace.join("src/main.rs"), "fn main() {}").unwrap();
        std::fs::write(workspace.join("README.md"), "hi").unwrap();

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalWorkspaceOpen,
            pb::Workspace {
                path: workspace.display().to_string(),
                name: "demo".into(),
                ..pb::Workspace::default()
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0, "{}", response.message);
        let opened = pb::Workspace::decode(response.payload.as_slice()).unwrap();
        assert_eq!(opened.kind, "project");

        let response = call(&ai, pb::AiLocalCmd::AiLocalWorkspaceGroups, Vec::new()).await;
        assert_eq!(response.code, 0);
        let groups = pb::WorkspaceGroupList::decode(response.payload.as_slice()).unwrap();
        assert_eq!(groups.groups.len(), 2);
        assert_eq!(groups.groups[0].workspace.as_ref().unwrap().kind, "global");

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalWorkspacePin,
            pb::WorkspacePinRequest {
                path: workspace.display().to_string(),
                pinned: true,
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        let response = call(&ai, pb::AiLocalCmd::AiLocalWorkspaceGroups, Vec::new()).await;
        let groups = pb::WorkspaceGroupList::decode(response.payload.as_slice()).unwrap();
        assert!(groups.groups[1].workspace.as_ref().unwrap().pinned);

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalFsTree,
            pb::FsTreeRequest {
                workspace_path: workspace.display().to_string(),
                max_depth: 2,
                max_entries: 100,
            }
            .encode_to_vec(),
        )
        .await;
        let tree = pb::FsTreeResult::decode(response.payload.as_slice()).unwrap();
        assert!(tree.entries.iter().any(|e| e.path == "README.md"));
        assert!(tree.entries.iter().any(|e| e.path == "src/main.rs"));
        assert!(!tree.truncated);
    }

    #[tokio::test]
    async fn ffi_fs_search_finds_files() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();
        let workspace = temp.path().join("workspace");
        std::fs::create_dir_all(workspace.join("src")).unwrap();
        std::fs::write(workspace.join("src/main.rs"), "fn main() {}").unwrap();
        std::fs::write(workspace.join("README.md"), "hi").unwrap();

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalFsSearch,
            pb::FsSearchRequest {
                workspace_path: workspace.display().to_string(),
                query: "main".into(),
                limit: 10,
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0, "{}", response.message);
        let result = pb::FsSearchResult::decode(response.payload.as_slice()).unwrap();
        assert_eq!(result.entries.len(), 1);
        assert_eq!(result.entries[0].name, "main.rs");
        assert!(!result.truncated);
    }

    #[tokio::test]
    async fn ffi_fs_list_is_workspace_scoped() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();
        let workspace = temp.path().join("workspace");
        std::fs::create_dir_all(workspace.join("src")).unwrap();
        std::fs::write(workspace.join("src/main.rs"), "fn main() {}").unwrap();
        std::fs::write(workspace.join("README.md"), "hi").unwrap();

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalFsList,
            pb::FsListRequest {
                workspace_path: workspace.display().to_string(),
                relative_path: String::new(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0, "{}", response.message);
        let list = pb::FsList::decode(response.payload.as_slice()).unwrap();
        assert_eq!(list.entries.len(), 2);
        assert!(list.entries[0].is_dir);
        assert_eq!(list.entries[0].name, "src");

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalFsList,
            pb::FsListRequest {
                workspace_path: workspace.display().to_string(),
                relative_path: "src".into(),
            }
            .encode_to_vec(),
        )
        .await;
        let list = pb::FsList::decode(response.payload.as_slice()).unwrap();
        assert_eq!(list.entries.len(), 1);
        assert_eq!(list.entries[0].name, "main.rs");

        let request = pb::AiLocalRequest {
            cmd: pb::AiLocalCmd::AiLocalFsList as i32,
            payload: pb::FsListRequest {
                workspace_path: workspace.display().to_string(),
                relative_path: "../../etc".into(),
            }
            .encode_to_vec(),
        };
        let (code, _) = ai
            .on_ffi_command(Command::AiLocalFsList as i32, &request.encode_to_vec())
            .await
            .unwrap();
        assert_ne!(code, 200);
    }

    #[tokio::test]
    async fn ffi_revert_file_restores_old_text() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();
        let workspace = temp.path().join("workspace");
        std::fs::create_dir_all(&workspace).unwrap();
        let file = workspace.join("hello.txt");
        std::fs::write(&file, "changed").unwrap();

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalRevertFile,
            pb::RevertFileRequest {
                workspace_path: workspace.display().to_string(),
                path: file.display().to_string(),
                old_text: "original".into(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0, "{}", response.message);
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "original");

        // Empty old text means the tool created the file, so revert deletes it.
        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalRevertFile,
            pb::RevertFileRequest {
                workspace_path: workspace.display().to_string(),
                path: file.display().to_string(),
                old_text: String::new(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        assert!(!file.exists());

        // Paths outside the workspace are rejected.
        let outside = temp.path().join("outside.txt");
        std::fs::write(&outside, "x").unwrap();
        let request = pb::AiLocalRequest {
            cmd: pb::AiLocalCmd::AiLocalRevertFile as i32,
            payload: pb::RevertFileRequest {
                workspace_path: workspace.display().to_string(),
                path: outside.display().to_string(),
                old_text: "y".into(),
            }
            .encode_to_vec(),
        };
        let (code, _) = ai
            .on_ffi_command(Command::AiLocalRevertFile as i32, &request.encode_to_vec())
            .await
            .unwrap();
        assert_ne!(code, 200);
        assert_eq!(std::fs::read_to_string(&outside).unwrap(), "x");
    }

    #[tokio::test]
    async fn ffi_provider_registry_roundtrip() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();

        let set = pb::ProviderSetRequest {
            id: "company".into(),
            name: "Company AI".into(),
            base_url: "https://ai.example/v1".into(),
            api_key: String::new(),
            models: vec!["model-a".into()],
        };
        let response = call(&ai, pb::AiLocalCmd::AiLocalProviderSet, set.encode_to_vec()).await;
        assert_eq!(response.code, 0, "{}", response.message);
        let info = pb::ProviderInfo::decode(response.payload.as_slice()).unwrap();
        assert_eq!(info.id, "company");
        assert_eq!(info.models, vec!["company/model-a"]);
        assert!(!info.has_key);

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalProviderList,
            pb::ProviderList::default().encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        let list = pb::ProviderList::decode(response.payload.as_slice()).unwrap();
        assert_eq!(list.providers.len(), 1);

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalProviderDelete,
            pb::ProviderRef {
                id: "company".into(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalProviderList,
            pb::ProviderList::default().encode_to_vec(),
        )
        .await;
        let list = pb::ProviderList::decode(response.payload.as_slice()).unwrap();
        assert!(list.providers.is_empty());
    }

    #[tokio::test]
    async fn ffi_model_list_without_runtime() {
        let temp = tempfile::tempdir().unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();
        let response = call(&ai, pb::AiLocalCmd::AiLocalModelList, vec![]).await;
        assert_eq!(response.code, 0);
        let list = pb::ModelList::decode(response.payload.as_slice()).unwrap();
        assert!(list
            .models
            .iter()
            .any(|m| m.id == "opencode/deepseek-v4.1-flash-free"));
    }

    #[tokio::test]
    async fn ffi_session_roundtrip_with_runtime() {
        if std::env::var("M1_TEST_RUNTIME").is_err() {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let work = temp.path().join("work");
        std::fs::create_dir_all(&work).unwrap();
        let ai = AppAi::new();
        ai.init(&init_req(temp.path())).unwrap();

        let create = pb::SessionCreateRequest {
            workspace_path: work.display().to_string(),
            model: "opencode/deepseek-v4.1-flash-free".into(),
            mode: "build".into(),
        };
        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSessionCreate,
            create.encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        let summary = pb::SessionSummary::decode(response.payload.as_slice()).unwrap();
        assert!(!summary.id.is_empty());

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalConfigGet,
            pb::ConfigGet {
                session_id: summary.id.clone(),
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        let config = pb::ConfigResult::decode(response.payload.as_slice()).unwrap();
        assert_eq!(config.model, "opencode/deepseek-v4.1-flash-free");
        assert_eq!(config.mode, "build");

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSessionPin,
            pb::SessionPinRequest {
                session_id: summary.id.clone(),
                pinned: true,
            }
            .encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        let pinned = pb::SessionSummary::decode(response.payload.as_slice()).unwrap();
        assert!(pinned.pinned);

        let response = call(&ai, pb::AiLocalCmd::AiLocalRuntimeDiagnose, Vec::new()).await;
        assert_eq!(response.code, 0);
        let diagnose = pb::DiagnoseResult::decode(response.payload.as_slice()).unwrap();
        assert!(diagnose.json.contains("runtime"));
        assert!(!diagnose.json.contains("FFI_OK"));

        let prompt = pb::PromptRequest {
            session_id: summary.id.clone(),
            text: "Reply with exactly: FFI_OK".into(),
            attachments: vec![],
        };
        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalPromptSend,
            prompt.encode_to_vec(),
        )
        .await;
        assert_eq!(response.code, 0);
        let result = pb::PromptResult::decode(response.payload.as_slice()).unwrap();
        assert_eq!(result.stop_reason, "end_turn");
        assert!(!result.text.is_empty(), "prompt text should not be empty");

        let response = call(
            &ai,
            pb::AiLocalCmd::AiLocalSessionList,
            pb::SessionListRequest {
                workspace_path: work.display().to_string(),
            }
            .encode_to_vec(),
        )
        .await;
        let list = pb::SessionList::decode(response.payload.as_slice()).unwrap();
        assert_eq!(list.sessions.len(), 1);
    }
}
