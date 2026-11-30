use crate::error::{AiError, AiResult};

/// OS-keychain namespace for BYOK provider keys. Each provider is an account.
pub const KEYCHAIN_SERVICE: &str = "ai.buzzing.opencode";

/// Thin wrapper over the OS credential store. No secret is ever written to a
/// config file or log; the runtime receives it via a child-process env var.
#[derive(Debug, Default, Clone, Copy)]
pub struct KeychainStore;

impl KeychainStore {
    pub fn new() -> Self {
        Self
    }

    pub fn set(&self, account: &str, secret: &str) -> AiResult<()> {
        let entry = keyring::Entry::new(KEYCHAIN_SERVICE, account)
            .map_err(|e| AiError::Storage(format!("keychain entry: {e}")))?;
        entry
            .set_password(secret)
            .map_err(|e| AiError::Storage(format!("keychain set: {e}")))
    }

    pub fn get(&self, account: &str) -> AiResult<Option<String>> {
        let entry = keyring::Entry::new(KEYCHAIN_SERVICE, account)
            .map_err(|e| AiError::Storage(format!("keychain entry: {e}")))?;
        match entry.get_password() {
            Ok(secret) => Ok(Some(secret)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(e) => Err(AiError::Storage(format!("keychain get: {e}"))),
        }
    }

    pub fn delete(&self, account: &str) -> AiResult<()> {
        let entry = keyring::Entry::new(KEYCHAIN_SERVICE, account)
            .map_err(|e| AiError::Storage(format!("keychain entry: {e}")))?;
        match entry.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(e) => Err(AiError::Storage(format!("keychain delete: {e}"))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_when_keychain_test_enabled() {
        if std::env::var("M1_TEST_KEYCHAIN").is_err() {
            return;
        }
        let store = KeychainStore::new();
        let account = "m1-test-provider";
        store.set(account, "test-secret").unwrap();
        assert_eq!(store.get(account).unwrap().as_deref(), Some("test-secret"));
        store.delete(account).unwrap();
        assert_eq!(store.get(account).unwrap(), None);
    }
}
