use std::fmt;

/// Stable error categories for the AI runtime / UI. Keep these broad: the UI
/// decides which recovery action to show, while details stay in logs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AiError {
    RuntimeUnavailable(String),
    RuntimeCrashed(String),
    ModelNotConfigured,
    ModelAuth(String),
    ModelRateLimited(String),
    ContextLimit(String),
    PermissionDenied(String),
    WorkspaceInvalid(String),
    Storage(String),
    Internal(String),
}

impl AiError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::RuntimeUnavailable(_) => "runtime_unavailable",
            Self::RuntimeCrashed(_) => "runtime_crashed",
            Self::ModelNotConfigured => "model_not_configured",
            Self::ModelAuth(_) => "model_auth",
            Self::ModelRateLimited(_) => "model_rate_limited",
            Self::ContextLimit(_) => "context_limit",
            Self::PermissionDenied(_) => "permission_denied",
            Self::WorkspaceInvalid(_) => "workspace_invalid",
            Self::Storage(_) => "storage",
            Self::Internal(_) => "internal",
        }
    }

    pub fn detail(&self) -> &str {
        match self {
            Self::RuntimeUnavailable(v)
            | Self::RuntimeCrashed(v)
            | Self::ModelAuth(v)
            | Self::ModelRateLimited(v)
            | Self::ContextLimit(v)
            | Self::PermissionDenied(v)
            | Self::WorkspaceInvalid(v)
            | Self::Storage(v)
            | Self::Internal(v) => v,
            Self::ModelNotConfigured => "",
        }
    }
}

impl fmt::Display for AiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.detail().is_empty() {
            write!(f, "{}", self.code())
        } else {
            write!(f, "{}: {}", self.code(), self.detail())
        }
    }
}

impl std::error::Error for AiError {}

pub type AiResult<T> = Result<T, AiError>;
