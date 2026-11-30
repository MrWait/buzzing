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

/// Content search across text files. Bounded by file size, visited entries and
/// match count; build directories and binaries are skipped.
pub fn grep(
    workspace: &Path,
    query: &str,
    limit: i32,
    case_sensitive: bool,
) -> AiResult<(Vec<pb::FsGrepMatch>, bool)> {
    let workspace = std::fs::canonicalize(workspace)
        .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", workspace.display())))?;
    let needle = if case_sensitive {
        query.trim().to_string()
    } else {
        query.trim().to_lowercase()
    };
    if needle.is_empty() {
        return Ok((Vec::new(), false));
    }
    let limit = if limit <= 0 { 100 } else { limit.min(500) } as usize;
    let mut matches = Vec::new();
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
            let metadata = match entry.metadata() {
                Ok(value) => value,
                Err(_) => continue,
            };
            if metadata.len() > 1024 * 1024 {
                continue;
            }
            let bytes = match std::fs::read(entry.path()) {
                Ok(value) => value,
                Err(_) => continue,
            };
            if bytes.iter().take(8192).any(|b| *b == 0) {
                continue;
            }
            let text = match String::from_utf8(bytes) {
                Ok(value) => value,
                Err(_) => continue,
            };
            for (index, line) in text.lines().enumerate() {
                let haystack = if case_sensitive {
                    line.to_string()
                } else {
                    line.to_lowercase()
                };
                if haystack.contains(&needle) {
                    matches.push(pb::FsGrepMatch {
                        path: entry.path().display().to_string(),
                        line: (index + 1) as i32,
                        preview: line.trim().chars().take(240).collect(),
                    });
                    if matches.len() >= limit {
                        truncated = true;
                        break 'walk;
                    }
                }
            }
        }
    }

    matches.sort_by(|a, b| a.path.cmp(&b.path).then(a.line.cmp(&b.line)));
    Ok((matches, truncated))
}

/// Small directory tree used as optional context for new-task templates.
pub fn tree(
    workspace: &Path,
    max_depth: i32,
    max_entries: i32,
) -> AiResult<(Vec<pb::FsTreeEntry>, bool)> {
    let workspace = std::fs::canonicalize(workspace)
        .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", workspace.display())))?;
    let max_depth = if max_depth <= 0 { 2 } else { max_depth.min(4) } as usize;
    let max_entries = if max_entries <= 0 {
        200
    } else {
        max_entries.min(1000)
    } as usize;
    let mut entries = Vec::new();
    let mut truncated = false;
    let mut stack = vec![(workspace.clone(), 1usize)];
    while let Some((dir, depth)) = stack.pop() {
        let mut children: Vec<_> = match std::fs::read_dir(&dir) {
            Ok(read) => read.flatten().collect(),
            Err(_) => continue,
        };
        children.sort_by_key(|entry| entry.file_name());
        for entry in children {
            let file_type = match entry.file_type() {
                Ok(value) => value,
                Err(_) => continue,
            };
            if file_type.is_symlink() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            if file_type.is_dir() && IGNORED_DIRS.contains(&name.as_str()) {
                continue;
            }
            let relative = entry
                .path()
                .strip_prefix(&workspace)
                .map(|p| p.display().to_string())
                .unwrap_or_else(|_| name.clone());
            entries.push(pb::FsTreeEntry {
                path: relative,
                is_dir: file_type.is_dir(),
                depth: depth as i32,
            });
            if entries.len() >= max_entries {
                truncated = true;
                return Ok((entries, truncated));
            }
            if file_type.is_dir() && depth < max_depth {
                stack.push((entry.path(), depth + 1));
            }
        }
    }
    entries.sort_by(|a, b| a.path.cmp(&b.path));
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

    #[test]
    fn builds_bounded_tree() {
        let temp = tempfile::tempdir().unwrap();
        let workspace = temp.path().join("project");
        std::fs::create_dir_all(workspace.join("src/deep")).unwrap();
        std::fs::create_dir_all(workspace.join("node_modules/pkg")).unwrap();
        std::fs::write(workspace.join("README.md"), "hi").unwrap();
        std::fs::write(workspace.join("src/main.rs"), "fn main() {}").unwrap();
        std::fs::write(workspace.join("src/deep/x.rs"), "").unwrap();

        let (entries, truncated) = tree(&workspace, 2, 100).unwrap();
        assert!(!truncated);
        assert!(entries.iter().any(|e| e.path == "README.md"));
        assert!(entries.iter().any(|e| e.path == "src/main.rs"));
        assert!(!entries.iter().any(|e| e.path.starts_with("node_modules")));
        assert!(!entries.iter().any(|e| e.path == "src/deep/x.rs"));

        let (entries, truncated) = tree(&workspace, 2, 2).unwrap();
        assert!(truncated);
        assert_eq!(entries.len(), 2);
    }

    #[test]
    fn greps_text_and_skips_binaries() {
        let temp = tempfile::tempdir().unwrap();
        let workspace = temp.path().join("project");
        std::fs::create_dir_all(workspace.join("src")).unwrap();
        std::fs::create_dir_all(workspace.join("node_modules/pkg")).unwrap();
        std::fs::write(
            workspace.join("src/main.rs"),
            "fn main() {\n  let Needle = 1;\n}\n",
        )
        .unwrap();
        std::fs::write(workspace.join("node_modules/pkg/main.js"), "needle").unwrap();
        std::fs::write(workspace.join("blob.bin"), [0u8, 1, 2, 3]).unwrap();

        let (matches, truncated) = grep(&workspace, "needle", 10, false).unwrap();
        assert!(!truncated);
        assert_eq!(matches.len(), 1);
        assert_eq!(matches[0].line, 2);
        assert!(matches[0].preview.contains("Needle"));

        let (matches, _) = grep(&workspace, "Needle", 10, false).unwrap();
        assert_eq!(matches.len(), 1);
        let (matches, _) = grep(&workspace, "needle", 10, true).unwrap();
        assert!(matches.is_empty());
    }
}
