use crate::error::{AiError, AiResult};
use crate::keychain::KeychainStore;
use crate::model::ModelInfo;
use crate::runtime::RuntimePaths;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

/// BYOK provider definition. The secret itself is never stored here: the
/// generated config references an env var, and the value is injected into the
/// opencode child process from the OS keychain.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderConfig {
    pub id: String,
    pub name: String,
    pub npm: String,
    pub base_url: String,
    pub api_key_env: String,
    pub models: Vec<ModelInfo>,
}

impl ProviderConfig {
    pub fn openai_compatible(
        id: impl Into<String>,
        name: impl Into<String>,
        base_url: impl Into<String>,
        models: Vec<ModelInfo>,
    ) -> Self {
        let id = id.into();
        Self {
            api_key_env: provider_env_key(&id),
            id,
            name: name.into(),
            npm: "@ai-sdk/openai".into(),
            base_url: base_url.into(),
            models,
        }
    }

    /// Child-process env for opencode. Keep the returned value out of logs.
    pub fn env(&self, secret: &str) -> Vec<(String, String)> {
        vec![(self.api_key_env.clone(), secret.to_string())]
    }

    pub fn store_key(&self, store: &KeychainStore, secret: &str) -> AiResult<()> {
        store.set(&self.id, secret)
    }

    pub fn load_key(&self, store: &KeychainStore) -> AiResult<Option<String>> {
        store.get(&self.id)
    }

    pub fn delete_key(&self, store: &KeychainStore) -> AiResult<()> {
        store.delete(&self.id)
    }

    pub fn to_config_value(&self) -> Value {
        let mut models = Map::new();
        for model in &self.models {
            let model_id = model
                .id
                .split_once('/')
                .map(|(_, id)| id)
                .unwrap_or(&model.id);
            models.insert(
                model_id.to_string(),
                json!({
                    "name": model.name,
                }),
            );
        }
        json!({
            "npm": self.npm,
            "name": self.name,
            "options": {
                "baseURL": self.base_url,
                // opencode resolves {env:...} at runtime. The actual value is
                // injected into the child process from the keychain.
                "apiKey": format!("{{env:{}}}", self.api_key_env),
            },
            "models": models,
        })
    }

    /// Merge this provider into the isolated opencode.jsonc, preserving other
    /// keys such as update/snapshots/permissions.
    pub fn write(&self, paths: &RuntimePaths) -> AiResult<()> {
        let path = paths.opencode_config();
        let mut root: Value = if path.exists() {
            let text = std::fs::read_to_string(&path)
                .map_err(|e| AiError::Storage(format!("read {}: {e}", path.display())))?;
            serde_json::from_str(&text)
                .map_err(|e| AiError::Storage(format!("parse {}: {e}", path.display())))?
        } else {
            json!({})
        };
        if !root.is_object() {
            return Err(AiError::Storage("opencode config is not an object".into()));
        }
        let object = root.as_object_mut().unwrap();
        let providers = object
            .entry("provider")
            .or_insert_with(|| Value::Object(Map::new()));
        if !providers.is_object() {
            *providers = Value::Object(Map::new());
        }
        providers
            .as_object_mut()
            .unwrap()
            .insert(self.id.clone(), self.to_config_value());
        let text = serde_json::to_vec_pretty(&root)
            .map_err(|e| AiError::Internal(format!("serialize provider config: {e}")))?;
        std::fs::write(&path, text)
            .map_err(|e| AiError::Storage(format!("write {}: {e}", path.display())))?;
        Ok(())
    }
}

/// On-disk registry of BYOK providers. Secrets live in the OS keychain, so
/// this file only holds endpoint/model metadata.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ProviderRegistry {
    #[serde(default)]
    pub providers: Vec<ProviderConfig>,
}

impl ProviderRegistry {
    pub fn load(paths: &RuntimePaths) -> AiResult<Self> {
        let path = paths.providers_file();
        if !path.exists() {
            return Ok(Self::default());
        }
        let text = std::fs::read_to_string(&path)
            .map_err(|e| AiError::Storage(format!("read {}: {e}", path.display())))?;
        serde_json::from_str(&text)
            .map_err(|e| AiError::Storage(format!("parse {}: {e}", path.display())))
    }

    pub fn save(&self, paths: &RuntimePaths) -> AiResult<()> {
        let text = serde_json::to_vec_pretty(self)
            .map_err(|e| AiError::Internal(format!("serialize providers: {e}")))?;
        std::fs::write(paths.providers_file(), text)
            .map_err(|e| AiError::Storage(format!("write providers: {e}")))
    }

    pub fn get(&self, id: &str) -> Option<&ProviderConfig> {
        self.providers.iter().find(|p| p.id == id)
    }

    pub fn upsert(&mut self, provider: ProviderConfig) {
        match self.providers.iter_mut().find(|p| p.id == provider.id) {
            Some(existing) => *existing = provider,
            None => self.providers.push(provider),
        }
    }

    pub fn remove(&mut self, id: &str) -> Option<ProviderConfig> {
        let index = self.providers.iter().position(|p| p.id == id)?;
        Some(self.providers.remove(index))
    }

    pub fn models(&self) -> Vec<ModelInfo> {
        self.providers
            .iter()
            .flat_map(|p| p.models.iter().cloned())
            .collect()
    }
}

/// Remove a provider entry from the generated opencode config.
pub fn remove_provider_config(paths: &RuntimePaths, id: &str) -> AiResult<()> {
    let path = paths.opencode_config();
    if !path.exists() {
        return Ok(());
    }
    let text = std::fs::read_to_string(&path)
        .map_err(|e| AiError::Storage(format!("read {}: {e}", path.display())))?;
    let mut root: Value = serde_json::from_str(&text)
        .map_err(|e| AiError::Storage(format!("parse {}: {e}", path.display())))?;
    if let Some(providers) = root.get_mut("provider").and_then(Value::as_object_mut) {
        providers.remove(id);
    }
    let text = serde_json::to_vec_pretty(&root)
        .map_err(|e| AiError::Internal(format!("serialize provider config: {e}")))?;
    std::fs::write(&path, text)
        .map_err(|e| AiError::Storage(format!("write {}: {e}", path.display())))?;
    Ok(())
}

pub fn provider_env_key(provider_id: &str) -> String {
    let sanitized: String = provider_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_uppercase()
            } else {
                '_'
            }
        })
        .collect();
    format!("BUZZING_AI_{sanitized}_KEY")
}

/// Normalize provider/HTTP failures into UI action categories.
pub fn classify_error(status: u16, body: &str) -> AiError {
    let lower = body.to_ascii_lowercase();
    match status {
        401 | 403 => AiError::ModelAuth(body.to_string()),
        429 => AiError::ModelRateLimited(body.to_string()),
        408 | 504 => AiError::ModelRateLimited("request timed out".into()),
        _ if lower.contains("context") && lower.contains("length") => {
            AiError::ContextLimit(body.to_string())
        }
        _ => AiError::Internal(format!("provider status {status}: {body}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::RuntimePaths;

    fn model() -> ModelInfo {
        ModelInfo {
            id: "company/model-a".into(),
            provider: "company".into(),
            name: "Model A".into(),
            capabilities: vec!["tool".into()],
            default: true,
        }
    }

    #[test]
    fn env_key_is_stable() {
        assert_eq!(provider_env_key("company-ai"), "BUZZING_AI_COMPANY_AI_KEY");
        assert_eq!(provider_env_key("a.b"), "BUZZING_AI_A_B_KEY");
    }

    #[test]
    fn writes_provider_with_env_reference() {
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("home")).unwrap();
        crate::config::write_default_config(&paths).unwrap();
        let provider = ProviderConfig::openai_compatible(
            "company",
            "Company AI",
            "https://ai.example/v1",
            vec![model()],
        );
        provider.write(&paths).unwrap();
        let text = std::fs::read_to_string(paths.opencode_config()).unwrap();
        let value: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(value["update"], "disable");
        assert_eq!(
            value["provider"]["company"]["options"]["apiKey"],
            "{env:BUZZING_AI_COMPANY_KEY}"
        );
        assert!(value["provider"]["company"]["models"]["model-a"].is_object());
        assert!(!text.contains("test-secret"));
    }

    #[test]
    fn registry_roundtrip_and_remove() {
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("home")).unwrap();
        let provider = ProviderConfig::openai_compatible(
            "company",
            "Company AI",
            "https://ai.example/v1",
            vec![model()],
        );
        let mut registry = ProviderRegistry::load(&paths).unwrap();
        assert!(registry.providers.is_empty());
        registry.upsert(provider.clone());
        registry.save(&paths).unwrap();

        let loaded = ProviderRegistry::load(&paths).unwrap();
        assert_eq!(loaded.get("company"), Some(&provider));
        assert_eq!(loaded.models().len(), 1);

        provider.write(&paths).unwrap();
        let text = std::fs::read_to_string(paths.opencode_config()).unwrap();
        assert!(text.contains("company"));
        remove_provider_config(&paths, "company").unwrap();
        let text = std::fs::read_to_string(paths.opencode_config()).unwrap();
        assert!(!text.contains("company"));

        let mut loaded = loaded;
        assert!(loaded.remove("company").is_some());
        assert!(loaded.get("company").is_none());
    }

    #[test]
    fn classifies_common_errors() {
        assert_eq!(classify_error(401, "bad key").code(), "model_auth");
        assert_eq!(
            classify_error(429, "slow down").code(),
            "model_rate_limited"
        );
        assert_eq!(
            classify_error(400, "context length exceeded").code(),
            "context_limit"
        );
        assert_eq!(classify_error(500, "boom").code(), "internal");
    }
}
