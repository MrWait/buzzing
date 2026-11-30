use crate::error::{AiError, AiResult};
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Scene {
    Chat,
    Plan,
    Code,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ModelInfo {
    pub id: String,
    pub provider: String,
    pub name: String,
    #[serde(default)]
    pub capabilities: Vec<String>,
    #[serde(default)]
    pub default: bool,
}

impl ModelInfo {
    pub fn has(&self, capability: &str) -> bool {
        self.capabilities.iter().any(|c| c == capability)
    }

    pub fn supports_scene(&self, scene: Scene) -> bool {
        match scene {
            Scene::Chat | Scene::Plan => true,
            Scene::Code => self.has("tool"),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct ModelCatalog {
    pub models: Vec<ModelInfo>,
}

impl ModelCatalog {
    /// Built-in free models available in an isolated opencode home. These are
    /// the safe default for local/CI use before BYOK is configured.
    pub fn builtin() -> Self {
        let ids = [
            "opencode/beam-free",
            "opencode/big-pickle",
            "opencode/deepseek-v4.1-flash-free",
            "opencode/flint-40b-free",
            "opencode/hy4-flash-free",
            "opencode/iceman-free",
            "opencode/mimo-v2.6-flash-free",
            "opencode/nemotron-3.5-lightning-free",
            "opencode/nemotron-3.5-super-vl-free",
            "opencode/qwen4-max-free",
            "opencode/tidepool-alpha-free",
        ];
        let models = ids
            .iter()
            .map(|id| {
                let (provider, name) = id.split_once('/').unwrap_or(("opencode", id));
                ModelInfo {
                    id: (*id).to_string(),
                    provider: provider.to_string(),
                    name: name.to_string(),
                    capabilities: vec!["text".into(), "tool".into()],
                    default: *id == "opencode/deepseek-v4.1-flash-free",
                }
            })
            .collect();
        Self { models }
    }

    pub fn from_json(text: &str) -> AiResult<Self> {
        if let Ok(catalog) = serde_json::from_str::<ModelCatalog>(text) {
            return Ok(catalog);
        }
        let models: Vec<ModelInfo> = serde_json::from_str(text)
            .map_err(|e| AiError::Internal(format!("model catalog: {e}")))?;
        Ok(Self { models })
    }

    pub fn load(path: &Path) -> AiResult<Self> {
        let text = std::fs::read_to_string(path)
            .map_err(|e| AiError::Storage(format!("read {}: {e}", path.display())))?;
        Self::from_json(&text)
    }

    pub fn default_model(&self) -> Option<&ModelInfo> {
        self.models
            .iter()
            .find(|m| m.default)
            .or_else(|| self.models.first())
    }

    pub fn find(&self, id: &str) -> Option<&ModelInfo> {
        self.models.iter().find(|m| m.id == id)
    }

    pub fn validate(&self, id: &str, scene: Scene) -> AiResult<&ModelInfo> {
        let model = self.find(id).ok_or_else(|| AiError::ModelNotConfigured)?;
        if !model.supports_scene(scene) {
            return Err(AiError::ModelNotConfigured);
        }
        Ok(model)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builtin_has_default_and_free_models() {
        let catalog = ModelCatalog::builtin();
        assert!(catalog.models.len() >= 5);
        let default = catalog.default_model().unwrap();
        assert_eq!(default.id, "opencode/deepseek-v4.1-flash-free");
        assert!(default.supports_scene(Scene::Code));
    }

    #[test]
    fn parses_array_and_object() {
        let array = r#"[{"id":"x/y","provider":"x","name":"Y","capabilities":["tool"]}]"#;
        let catalog = ModelCatalog::from_json(array).unwrap();
        assert_eq!(catalog.models.len(), 1);
        let object = r#"{"models":[{"id":"a/b","provider":"a","name":"B","capabilities":[]}]}"#;
        let catalog = ModelCatalog::from_json(object).unwrap();
        assert!(!catalog.models[0].supports_scene(Scene::Code));
    }

    #[test]
    fn code_requires_tool_capability() {
        let catalog = ModelCatalog {
            models: vec![ModelInfo {
                id: "x/no-tools".into(),
                provider: "x".into(),
                name: "No Tools".into(),
                capabilities: vec!["text".into()],
                default: false,
            }],
        };
        assert!(catalog.validate("x/no-tools", Scene::Code).is_err());
        assert!(catalog.validate("x/no-tools", Scene::Chat).is_ok());
    }
}
