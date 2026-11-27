use crate::error::{AiError, AiResult};
use crate::runtime::RuntimePaths;
use serde_json::json;

/// Write the runtime config for the local opencode process.
///
/// This is intentionally conservative and explicit. It does not merge user
/// config yet; M1 can add merge semantics when the settings UI lands.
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

    // Preserve provider blocks written by the BYOK settings path; this file
    // is regenerated on every runtime start.
    if let Ok(existing) = std::fs::read_to_string(paths.opencode_config()) {
        if let Ok(existing) = serde_json::from_str::<serde_json::Value>(&existing) {
            if let Some(providers) = existing.get("provider") {
                config["provider"] = providers.clone();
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
