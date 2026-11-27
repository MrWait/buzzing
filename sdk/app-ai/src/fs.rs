use crate::error::{AiError, AiResult};
use proto::idl::ai_local as pb;
use std::path::Path;

const MAX_DEPTH: usize = 8;
const MAX_VISITED: usize = 50_000;

const IGNORED_DIRS: &[&str] = &[
    ".git",
    ".hg",
    ".svn",
    "node_modules",
    "target",
    "build",
    "dist",
    ".dart_tool",
    ".gradle",
    ".venv",
    "venv",
    "__pycache__",
    ".idea",
    ".cache",
];

/// Filename search under the workspace. Content grep/symbol search is a later
/// step; this keeps the traversal bounded and skips heavy build directories.
pub fn search(workspace: &Path, query: &str, limit: i32) -> AiResult<(Vec<pb::FsEntry>, bool)> {
    let workspace = std::fs::canonicalize(workspace)
        .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", workspace.display())))?;
    let query = query.trim().to_lowercase();
    if query.is_empty() {
        return Ok((Vec::new(), false));
    }
    let limit = if limit <= 0 { 100 } else { limit.min(500) } as usize;
    let mut entries = Vec::new();
    let mut truncated = false;
    let mut visited = 0usize;
    let mut stack = vec![(workspace.clone(), 0usize)];

    'walk: while let Some((dir, depth)) = stack.pop() {
        let read = match std::fs::read_dir(&dir) {
            Ok(read) => read,
            Err(_) => continue,
        };
        for entry in read.flatten() {
            visited += 1;
            if visited > MAX_VISITED {
                truncated = true;
                break 'walk;
            }
            let file_type = match entry.file_type() {
                Ok(value) => value,
                Err(_) => continue,
            };
            if file_type.is_symlink() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            if file_type.is_dir() {
                if depth + 1 <= MAX_DEPTH && !IGNORED_DIRS.contains(&name.as_str()) {
                    stack.push((entry.path(), depth + 1));
                }
                continue;
            }
            if name.to_lowercase().contains(&query) {
                let metadata = match entry.metadata() {
                    Ok(value) => value,
                    Err(_) => continue,
                };
                entries.push(pb::FsEntry {
                    name,
                    path: entry.path().display().to_string(),
                    is_dir: false,
                    size_bytes: metadata.len() as i64,
                });
                if entries.len() >= limit {
                    truncated = true;
                    break 'walk;
                }
            }
        }
    }

    entries.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    Ok((entries, truncated))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_files_and_skips_build_dirs() {
        let temp = tempfile::tempdir().unwrap();
        let workspace = temp.path().join("project");
        std::fs::create_dir_all(workspace.join("src")).unwrap();
        std::fs::create_dir_all(workspace.join("node_modules/pkg")).unwrap();
        std::fs::write(workspace.join("src/main.rs"), "fn main() {}").unwrap();
        std::fs::write(workspace.join("src/lib.rs"), "").unwrap();
        std::fs::write(workspace.join("node_modules/pkg/main.js"), "").unwrap();

        let (entries, truncated) = search(&workspace, "MAIN", 10).unwrap();
        assert!(!truncated);
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "main.rs");

        let (entries, truncated) = search(&workspace, "rs", 1).unwrap();
        assert!(truncated);
        assert_eq!(entries.len(), 1);
    }
}
