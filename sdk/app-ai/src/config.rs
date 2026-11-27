use crate::error::{AiError, AiResult};
use crate::runtime::RuntimePaths;
use serde_json::json;

/// Write the runtime config for the local opencode process.
///
/// This is intentionally conservative and explicit. It does not merge user
/// config yet; M1 can add merge semantics when the settings UI lands.
/// User-configurable effects for the main permission categories. Dangerous
/// shell patterns are always denied regardless of this policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionPolicy {
    pub edit: String,
    pub shell: String,
    pub external_directory: String,
    pub read_env: String,
}

impl Default for PermissionPolicy {
    fn default() -> Self {
        Self {
            edit: "allow".into(),
            shell: "ask".into(),
            external_directory: "ask".into(),
            read_env: "ask".into(),
        }
    }
}

impl PermissionPolicy {
    pub fn is_valid_effect(value: &str) -> bool {
        matches!(value, "allow" | "ask" | "deny")
    }

    pub fn validate(&self) -> AiResult<()> {
        for (name, value) in [
            ("edit", &self.edit),
            ("shell", &self.shell),
            ("external_directory", &self.external_directory),
            ("read_env", &self.read_env),
        ] {
            if !Self::is_valid_effect(value) {
                return Err(AiError::Internal(format!(
                    "invalid permission effect for {name}: {value} (use allow/ask/deny)"
                )));
            }
        }
        Ok(())
    }

    fn permissions(&self) -> serde_json::Value {
        json!([
            { "action": "read", "resource": "*", "effect": "allow" },
            { "action": "glob", "resource": "*", "effect": "allow" },
            { "action": "grep", "resource": "*", "effect": "allow" },
            { "action": "edit", "resource": "*", "effect": self.edit },
            { "action": "shell", "resource": "*", "effect": self.shell },
            { "action": "external_directory", "resource": "*", "effect": self.external_directory },
            { "action": "read", "resource": "*.env", "effect": self.read_env },
            { "action": "read", "resource": "*.env.*", "effect": self.read_env },
            { "action": "shell", "resource": "rm -rf *", "effect": "deny" },
            { "action": "shell", "resource": "git push --force *", "effect": "deny" },
            { "action": "shell", "resource": "sudo *", "effect": "deny" }
        ])
    }
}

/// Merge the user's permission policy into the existing config (or create it).
pub fn write_permissions(paths: &RuntimePaths, policy: &PermissionPolicy) -> AiResult<()> {
    policy.validate()?;
    let path = paths.opencode_config();
    let mut root: serde_json::Value = if path.exists() {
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
    root["permissions"] = policy.permissions();
    let text = serde_json::to_vec_pretty(&root)
        .map_err(|e| AiError::Internal(format!("serialize permissions: {e}")))?;
    std::fs::write(&path, text)
        .map_err(|e| AiError::Storage(format!("write {}: {e}", path.display())))?;
    Ok(())
}

pub fn write_default_config(paths: &RuntimePaths) -> AiResult<()> {
    let skills_dir = paths.config_dir.join("opencode/skills");
    std::fs::create_dir_all(&skills_dir)
        .map_err(|e| AiError::Storage(format!("create skills dir: {e}")))?;

    let mut config = json!({
        "$schema": "https://opencode.ai/config.json",
        "update": "disable",
        "snapshots": true,
        "permissions": [
            { "action": "read", "resource": "*", "effect": "allow" },
            { "action": "glob", "resource": "*", "effect": "allow" },
            { "action": "grep", "resource": "*", "effect": "allow" },
            { "action": "edit", "resource": "*", "effect": "allow" },
            { "action": "shell", "resource": "*", "effect": "ask" },
            { "action": "external_directory", "resource": "*", "effect": "ask" },
            { "action": "read", "resource": "*.env", "effect": "ask" },
            { "action": "read", "resource": "*.env.*", "effect": "ask" },
            { "action": "shell", "resource": "rm -rf *", "effect": "deny" },
            { "action": "shell", "resource": "git push --force *", "effect": "deny" },
            { "action": "shell", "resource": "sudo *", "effect": "deny" }
        ]
    });

    // Preserve provider blocks and the user's permission policy; this file is
    // regenerated on every runtime start.
    if let Ok(existing) = std::fs::read_to_string(paths.opencode_config()) {
        if let Ok(existing) = serde_json::from_str::<serde_json::Value>(&existing) {
            if let Some(providers) = existing.get("provider") {
                config["provider"] = providers.clone();
            }
            if let Some(permissions) = existing.get("permissions") {
                config["permissions"] = permissions.clone();
            }
        }
    }

    let text = serde_json::to_vec_pretty(&config)
        .map_err(|e| AiError::Internal(format!("serialize opencode config: {e}")))?;
    std::fs::write(paths.opencode_config(), text)
        .map_err(|e| AiError::Storage(format!("write opencode config: {e}")))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn writes_valid_config() {
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        write_default_config(&paths).unwrap();
        let text = std::fs::read_to_string(paths.opencode_config()).unwrap();
        let value: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(value["update"], "disable");
        assert_eq!(value["snapshots"], true);
        assert!(value["permissions"].as_array().unwrap().len() >= 5);
        assert!(paths.config_dir.join("opencode/skills").is_dir());
    }

    #[test]
    fn permissions_policy_roundtrip() {
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        let policy = PermissionPolicy {
            edit: "ask".into(),
            shell: "deny".into(),
            external_directory: "deny".into(),
            read_env: "ask".into(),
        };
        write_permissions(&paths, &policy).unwrap();
        write_default_config(&paths).unwrap();
        let text = std::fs::read_to_string(paths.opencode_config()).unwrap();
        let value: Value = serde_json::from_str(&text).unwrap();
        let permissions = value["permissions"].as_array().unwrap();
        let effect = |action: &str, resource: &str| {
            permissions
                .iter()
                .find(|p| p["action"] == action && p["resource"] == resource)
                .and_then(|p| p["effect"].as_str())
                .unwrap_or_default()
                .to_string()
        };
        assert_eq!(effect("edit", "*"), "ask");
        assert_eq!(effect("shell", "*"), "deny");
        assert_eq!(effect("external_directory", "*"), "deny");
        assert_eq!(effect("shell", "sudo *"), "deny");

        let invalid = PermissionPolicy {
            edit: "sometimes".into(),
            ..PermissionPolicy::default()
        };
        assert!(write_permissions(&paths, &invalid).is_err());
    }

    #[test]
    fn rewrite_preserves_provider_blocks() {
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        write_default_config(&paths).unwrap();
        let mut value: Value =
            serde_json::from_str(&std::fs::read_to_string(paths.opencode_config()).unwrap())
                .unwrap();
        value["provider"] = serde_json::json!({ "company": { "npm": "@ai-sdk/openai" } });
        std::fs::write(
            paths.opencode_config(),
            serde_json::to_vec_pretty(&value).unwrap(),
        )
        .unwrap();

        write_default_config(&paths).unwrap();
        let text = std::fs::read_to_string(paths.opencode_config()).unwrap();
        let value: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(value["provider"]["company"]["npm"], "@ai-sdk/openai");
        assert_eq!(value["update"], "disable");
    }
}
