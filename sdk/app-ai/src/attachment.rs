use crate::error::{AiError, AiResult};
use sha2::{Digest, Sha256};
use std::io::Read;
use std::path::{Path, PathBuf};

/// Same cap as the ACP text block we generate; larger files stay references.
const MAX_INLINE_BYTES: u64 = 128 * 1024;
const MAX_ATTACHMENTS: usize = 10;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attachment {
    pub path: String,
    pub mime: String,
    pub size_bytes: i64,
    pub sha256: String,
}

/// Validate a local file reference and collect metadata. Directories and
/// missing paths are rejected so the UI can show a clear error before sending.
pub fn inspect(path: &Path) -> AiResult<Attachment> {
    let canonical = std::fs::canonicalize(path)
        .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", path.display())))?;
    let metadata = std::fs::metadata(&canonical)
        .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", canonical.display())))?;
    if !metadata.is_file() {
        return Err(AiError::WorkspaceInvalid(format!(
            "{} is not a file",
            canonical.display()
        )));
    }
    let mime = mime_for(&canonical).to_string();
    let mut file = std::fs::File::open(&canonical)
        .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", canonical.display())))?;
    let mut hasher = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let read = file
            .read(&mut buffer)
            .map_err(|e| AiError::WorkspaceInvalid(format!("{}: {e}", canonical.display())))?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }
    let digest = hasher.finalize();
    let sha256 = digest.iter().map(|b| format!("{b:02x}")).collect();
    Ok(Attachment {
        path: canonical.display().to_string(),
        mime,
        size_bytes: metadata.len() as i64,
        sha256,
    })
}

/// Build the prompt text sent to ACP. Small text files are inlined so the
/// model sees them immediately; binaries and large files are passed as
/// references for the agent's own file tools.
pub fn append_to_prompt(text: &str, attachments: &[Attachment]) -> AiResult<String> {
    if attachments.len() > MAX_ATTACHMENTS {
        return Err(AiError::Internal(format!(
            "too many attachments: {} (max {MAX_ATTACHMENTS})",
            attachments.len()
        )));
    }
    if attachments.is_empty() {
        return Ok(text.to_string());
    }
    let mut out = String::from(text);
    out.push_str("\n\nReferenced local files:\n");
    for attachment in attachments {
        out.push_str(&format!(
            "- {} ({}, {} bytes, sha256 {})\n",
            attachment.path, attachment.mime, attachment.size_bytes, attachment.sha256
        ));
    }
    let mut inlined = 0usize;
    for attachment in attachments {
        if !is_text_like(&attachment.mime, &attachment.path) {
            continue;
        }
        if attachment.size_bytes < 0 || attachment.size_bytes as u64 > MAX_INLINE_BYTES {
            continue;
        }
        let content = match std::fs::read_to_string(&attachment.path) {
            Ok(content) => content,
            Err(_) => continue,
        };
        if content.len() > MAX_INLINE_BYTES as usize {
            continue;
        }
        out.push_str(&format!(
            "\n--- {} ---\n```\n{}\n```\n",
            attachment.path, content
        ));
        inlined += 1;
    }
    tracing::debug!(attachments = attachments.len(), inlined, "built prompt");
    Ok(out)
}

fn is_text_like(mime: &str, path: &str) -> bool {
    if mime.starts_with("text/") {
        return true;
    }
    matches!(
        PathBuf::from(path)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or_default()
            .to_ascii_lowercase()
            .as_str(),
        "json"
            | "yaml"
            | "yml"
            | "toml"
            | "rs"
            | "dart"
            | "ts"
            | "tsx"
            | "js"
            | "jsx"
            | "vue"
            | "py"
            | "go"
            | "java"
            | "kt"
            | "c"
            | "h"
            | "cpp"
            | "hpp"
            | "cs"
            | "rb"
            | "php"
            | "sh"
            | "zsh"
            | "sql"
            | "md"
            | "txt"
            | "log"
            | "csv"
            | "xml"
            | "html"
            | "css"
            | "scss"
    )
}

fn mime_for(path: &Path) -> &'static str {
    match PathBuf::from(path)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase()
        .as_str()
    {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "svg" => "image/svg+xml",
        "pdf" => "application/pdf",
        "json" => "application/json",
        "md" => "text/markdown",
        "txt" | "log" => "text/plain",
        "csv" => "text/csv",
        "html" => "text/html",
        "css" => "text/css",
        "js" => "text/javascript",
        "ts" => "text/typescript",
        "rs" => "text/x-rust",
        "dart" => "text/x-dart",
        "py" => "text/x-python",
        "go" => "text/x-go",
        "java" => "text/x-java",
        "yaml" | "yml" => "application/yaml",
        "toml" => "application/toml",
        "zip" => "application/zip",
        _ => "application/octet-stream",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_file(name: &str, content: &[u8]) -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(name);
        std::fs::write(&path, content).unwrap();
        (dir, path)
    }

    #[test]
    fn inspects_and_inlines_text() {
        let (_dir, path) = temp_file("notes.md", b"hello attachment");
        let attachment = inspect(&path).unwrap();
        assert_eq!(attachment.mime, "text/markdown");
        assert_eq!(attachment.size_bytes, 16);
        assert_eq!(attachment.sha256.len(), 64);

        let prompt = append_to_prompt("summarize", &[attachment]).unwrap();
        assert!(prompt.contains("Referenced local files"));
        assert!(prompt.contains("hello attachment"));
    }

    #[test]
    fn rejects_missing_and_directories() {
        let dir = tempfile::tempdir().unwrap();
        assert!(inspect(&dir.path().join("missing.txt")).is_err());
        assert!(inspect(dir.path()).is_err());
    }

    #[test]
    fn binaries_are_referenced_only() {
        let (_dir, path) = temp_file("blob.bin", &[0u8, 159, 146, 150]);
        let attachment = inspect(&path).unwrap();
        let prompt = append_to_prompt("read", &[attachment]).unwrap();
        assert!(prompt.contains("blob.bin"));
        assert!(!prompt.contains("```"));
    }
}
