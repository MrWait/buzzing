use crate::error::{AiError, AiResult};
use proto::idl::ai_local as pb;
use std::path::{Path, PathBuf};

/// Skills live where opencode discovers them:
/// - workspace: `<workspace>/.opencode/skills/<id>/SKILL.md`
/// - global: `<AI_HOME>/config/opencode/skills/<id>/SKILL.md`
pub const SKILLS_SUBDIR: &str = ".opencode/skills";
const SKILL_FILE: &str = "SKILL.md";
const DISABLED_FILE: &str = "SKILL.md.disabled";

fn ensure_root(root: &Path) -> AiResult<PathBuf> {
    std::fs::create_dir_all(root)
        .map_err(|e| AiError::Storage(format!("create {}: {e}", root.display())))?;
    std::fs::canonicalize(root)
        .map_err(|e| AiError::Storage(format!("canonicalize {}: {e}", root.display())))
}

fn validate_id(id: &str) -> AiResult<()> {
    let ok = !id.is_empty()
        && id.len() <= 64
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
    if ok {
        Ok(())
    } else {
        Err(AiError::WorkspaceInvalid(format!(
            "invalid skill id: {id} (use letters, digits, '-' or '_')"
        )))
    }
}

fn skill_dir(root: &Path, id: &str) -> AiResult<PathBuf> {
    validate_id(id)?;
    Ok(root.join(id))
}

pub fn list(root: &Path) -> AiResult<Vec<pb::SkillInfo>> {
    let root = ensure_root(root)?;
    let mut skills = Vec::new();
    let entries = std::fs::read_dir(&root)
        .map_err(|e| AiError::Storage(format!("read {}: {e}", root.display())))?;
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let id = entry.file_name().to_string_lossy().to_string();
        let enabled_path = path.join(SKILL_FILE);
        let disabled_path = path.join(DISABLED_FILE);
        let (file, enabled) = if enabled_path.exists() {
            (enabled_path, true)
        } else if disabled_path.exists() {
            (disabled_path, false)
        } else {
            continue;
        };
        let content = std::fs::read_to_string(&file).unwrap_or_default();
        let (name, description) = parse_frontmatter(&content);
        skills.push(pb::SkillInfo {
            id: id.clone(),
            name: if name.is_empty() { id } else { name },
            version: "1".into(),
            description,
            enabled,
            content,
        });
    }
    skills.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    Ok(skills)
}

pub fn add(
    root: &Path,
    id: &str,
    name: &str,
    description: &str,
    content: &str,
) -> AiResult<pb::SkillInfo> {
    let root = ensure_root(root)?;
    let dir = skill_dir(&root, id)?;
    std::fs::create_dir_all(&dir)
        .map_err(|e| AiError::Storage(format!("create {}: {e}", dir.display())))?;
    let file = dir.join(SKILL_FILE);
    let body = if content.trim_start().starts_with("---") {
        content.to_string()
    } else {
        format!(
            "---\nname: {}\ndescription: {}\n---\n\n{}\n",
            if name.is_empty() { id } else { name },
            description,
            content.trim()
        )
    };
    std::fs::write(&file, body)
        .map_err(|e| AiError::Storage(format!("write {}: {e}", file.display())))?;
    // Adding a skill always re-enables it.
    let disabled = dir.join(DISABLED_FILE);
    if disabled.exists() {
        let _ = std::fs::remove_file(disabled);
    }
    let stored = std::fs::read_to_string(&file).unwrap_or_default();
    let (name, description) = parse_frontmatter(&stored);
    Ok(pb::SkillInfo {
        id: id.to_string(),
        name: if name.is_empty() {
            id.to_string()
        } else {
            name
        },
        version: "1".into(),
        description,
        enabled: true,
        content: stored,
    })
}

pub fn remove(root: &Path, id: &str) -> AiResult<()> {
    let root = ensure_root(root)?;
    let dir = skill_dir(&root, id)?;
    if dir.exists() {
        std::fs::remove_dir_all(&dir)
            .map_err(|e| AiError::Storage(format!("remove {}: {e}", dir.display())))?;
    }
    Ok(())
}

pub fn set_enabled(root: &Path, id: &str, enabled: bool) -> AiResult<pb::SkillInfo> {
    let root = ensure_root(root)?;
    let dir = skill_dir(&root, id)?;
    let active = dir.join(SKILL_FILE);
    let disabled = dir.join(DISABLED_FILE);
    if enabled && disabled.exists() {
        std::fs::rename(&disabled, &active)
            .map_err(|e| AiError::Storage(format!("enable {}: {e}", dir.display())))?;
    } else if !enabled && active.exists() {
        std::fs::rename(&active, &disabled)
            .map_err(|e| AiError::Storage(format!("disable {}: {e}", dir.display())))?;
    }
    let content =
        std::fs::read_to_string(dir.join(if enabled { SKILL_FILE } else { DISABLED_FILE }))
            .unwrap_or_default();
    let (name, description) = parse_frontmatter(&content);
    Ok(pb::SkillInfo {
        id: id.to_string(),
        name: if name.is_empty() {
            id.to_string()
        } else {
            name
        },
        version: "1".into(),
        description,
        enabled,
        content,
    })
}

/// Minimal frontmatter reader for the `name` and `description` keys. We avoid
/// a YAML dependency because SKILL.md frontmatter is intentionally simple.
fn parse_frontmatter(content: &str) -> (String, String) {
    let mut lines = content.lines();
    if lines.next().map(str::trim) != Some("---") {
        return (String::new(), String::new());
    }
    let mut name = String::new();
    let mut description = String::new();
    for line in lines {
        let line = line.trim();
        if line == "---" {
            break;
        }
        if let Some((key, value)) = line.split_once(':') {
            let value = value
                .trim()
                .trim_matches('"')
                .trim_matches('\'')
                .to_string();
            match key.trim() {
                "name" => name = value,
                "description" => description = value,
                _ => {}
            }
        }
    }
    (name, description)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn add_list_toggle_remove() {
        let temp = tempfile::tempdir().unwrap();
        let workspace = temp.path().join("project");
        std::fs::create_dir_all(&workspace).unwrap();

        let root = workspace.join(SKILLS_SUBDIR);
        let skill = add(&root, "hello", "Hello", "Says hello", "Reply with HELLO.").unwrap();
        assert!(skill.enabled);
        assert_eq!(skill.name, "Hello");

        let skills = list(&root).unwrap();
        assert_eq!(skills.len(), 1);
        assert_eq!(skills[0].description, "Says hello");

        let disabled = set_enabled(&root, "hello", false).unwrap();
        assert!(!disabled.enabled);
        assert!(!list(&root).unwrap()[0].enabled);

        let enabled = set_enabled(&root, "hello", true).unwrap();
        assert!(enabled.enabled);

        remove(&root, "hello").unwrap();
        assert!(list(&root).unwrap().is_empty());
    }

    #[test]
    fn rejects_path_traversal() {
        let temp = tempfile::tempdir().unwrap();
        let workspace = temp.path().join("project");
        std::fs::create_dir_all(&workspace).unwrap();
        let root = workspace.join(SKILLS_SUBDIR);
        assert!(add(&root, "../evil", "x", "", "x").is_err());
        assert!(remove(&root, "../evil").is_err());
    }
}
