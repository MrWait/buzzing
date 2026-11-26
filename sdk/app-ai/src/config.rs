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

    let config = json!({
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
}
