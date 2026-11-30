use crate::error::{AiError, AiResult};
use std::path::{Path, PathBuf};
use std::process::Command;

/// On-disk layout for the AI runtime. The Flutter/SDK host passes a user-level
/// root; everything else is derived from it.
#[derive(Debug, Clone)]
pub struct RuntimePaths {
    pub root: PathBuf,
    pub config_dir: PathBuf,
    pub data_dir: PathBuf,
    pub state_dir: PathBuf,
    pub cache_dir: PathBuf,
    pub work_dir: PathBuf,
    pub log_dir: PathBuf,
    pub opencode_db: PathBuf,
    pub local_db: PathBuf,
}

impl RuntimePaths {
    pub fn new(root: impl Into<PathBuf>) -> AiResult<Self> {
        let root = root.into();
        let paths = Self {
            config_dir: root.join("config"),
            data_dir: root.join("data"),
            state_dir: root.join("state"),
            cache_dir: root.join("cache"),
            work_dir: root.join("work"),
            log_dir: root.join("logs"),
            opencode_db: root.join("opencode.db"),
            local_db: root.join("local/ai.db"),
            root,
        };
        paths.ensure_dirs()?;
        Ok(paths)
    }

    /// Default app-support location. The host can override this later; this is
    /// only a fallback for CLI/spike usage.
    pub fn default_root() -> PathBuf {
        if let Ok(v) = std::env::var("BUZZING_AI_HOME") {
            return PathBuf::from(v);
        }
        let home = std::env::var("HOME")
            .or_else(|_| std::env::var("USERPROFILE"))
            .unwrap_or_else(|_| ".".to_string());
        #[cfg(target_os = "macos")]
        {
            PathBuf::from(home).join("Library/Application Support/Buzzing/ai")
        }
        #[cfg(target_os = "windows")]
        {
            std::env::var("APPDATA")
                .map(PathBuf::from)
                .unwrap_or_else(|_| PathBuf::from(home))
                .join("Buzzing/ai")
        }
        #[cfg(all(unix, not(target_os = "macos")))]
        {
            std::env::var("XDG_DATA_HOME")
                .map(PathBuf::from)
                .unwrap_or_else(|_| PathBuf::from(home).join(".local/share"))
                .join("buzzing/ai")
        }
    }

    /// BYOK provider metadata (no secrets).
    pub fn providers_file(&self) -> PathBuf {
        self.root.join("providers.json")
    }

    pub fn ensure_dirs(&self) -> AiResult<()> {
        for dir in [
            &self.root,
            &self.config_dir,
            &self.data_dir,
            &self.state_dir,
            &self.cache_dir,
            &self.work_dir,
            &self.log_dir,
            &self.root.join("local"),
        ] {
            std::fs::create_dir_all(dir)
                .map_err(|e| AiError::Storage(format!("create {}: {e}", dir.display())))?;
        }
        std::fs::create_dir_all(self.config_dir.join("opencode"))
            .map_err(|e| AiError::Storage(format!("create opencode config dir: {e}")))?;
        Ok(())
    }

    pub fn opencode_config(&self) -> PathBuf {
        self.config_dir.join("opencode/opencode.jsonc")
    }

    pub fn runtime_bin(&self) -> PathBuf {
        self.root.join("runtime/opencode")
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RuntimeStatus {
    NotStarted,
    Starting,
    Ready,
    Unavailable(String),
    Crashed(String),
}

impl RuntimeStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::NotStarted => "not_started",
            Self::Starting => "starting",
            Self::Ready => "ready",
            Self::Unavailable(_) => "unavailable",
            Self::Crashed(_) => "crashed",
        }
    }
}

/// Resolve the opencode binary in this order:
/// 1) `OPENCODE_BIN`
/// 2) PATH (`opencode`)
/// 3) common user-local install locations
///
/// GUI apps on macOS are started with a minimal PATH, so relying on `which`
/// alone makes an installed opencode look missing.
pub fn resolve_opencode_bin() -> AiResult<PathBuf> {
    if let Ok(v) = std::env::var("OPENCODE_BIN") {
        let p = PathBuf::from(v);
        if p.is_file() {
            return Ok(p);
        }
        return Err(AiError::RuntimeUnavailable(format!(
            "OPENCODE_BIN does not exist: {}",
            p.display()
        )));
    }
    if let Some(path) = which("opencode") {
        return Ok(path);
    }
    for candidate in user_local_candidates() {
        if candidate.is_file() {
            return Ok(candidate);
        }
    }
    Err(AiError::RuntimeUnavailable(
        "opencode not found; set OPENCODE_BIN or install opencode".to_string(),
    ))
}

fn user_local_candidates() -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("USERPROFILE").map(PathBuf::from));
    if let Some(home) = home {
        candidates.push(home.join(".opencode/bin/opencode"));
        candidates.push(home.join(".local/bin/opencode"));
        candidates.push(home.join("bin/opencode"));
    }
    #[cfg(target_os = "macos")]
    {
        candidates.push(PathBuf::from("/opt/homebrew/bin/opencode"));
        candidates.push(PathBuf::from("/usr/local/bin/opencode"));
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        candidates.push(PathBuf::from("/usr/local/bin/opencode"));
        candidates.push(PathBuf::from("/usr/bin/opencode"));
    }
    candidates
}

pub fn opencode_version(bin: &Path) -> String {
    Command::new(bin)
        .arg("--version")
        .output()
        .ok()
        .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "unknown".to_string())
}

pub fn which(name: &str) -> Option<PathBuf> {
    let out = Command::new("which").arg(name).output().ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if s.is_empty() {
        None
    } else {
        Some(PathBuf::from(s))
    }
}
