use crate::error::{AiError, AiResult};
use crate::runtime::RuntimePaths;
use base_db::prelude::*;
use std::time::{SystemTime, UNIX_EPOCH};

pub const DB_NAME: &str = "ai.db";
const SCHEMA_VERSION: i64 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkspaceRow {
    pub id: i64,
    pub path: String,
    pub name: String,
    pub git_root: Option<String>,
    pub last_opened_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionIndexRow {
    pub id: String,
    pub workspace_id: i64,
    pub title: String,
    pub status: String,
    pub model: Option<String>,
    pub mode: Option<String>,
    pub pinned: bool,
    pub last_message_at: Option<i64>,
    pub updated_at: i64,
}

#[derive(Clone)]
pub struct AiStore {
    conn: DbConn,
}

impl AiStore {
    pub fn open(paths: &RuntimePaths) -> AiResult<Self> {
        let dir = paths
            .local_db
            .parent()
            .map(|p| p.to_path_buf())
            .unwrap_or_else(|| paths.root.join("local"));
        std::fs::create_dir_all(&dir)
            .map_err(|e| AiError::Storage(format!("create {}: {e}", dir.display())))?;
        let conn = DbConn::open(&dir, DB_NAME, None)
            .map_err(|e| AiError::Storage(format!("open {DB_NAME}: {e}")))?;
        migrate(&conn)?;
        Ok(Self {
            conn: DbConn::new(conn),
        })
    }

    pub fn schema_version(&self) -> AiResult<i64> {
        let conn = self.conn.inner().map_err(storage)?;
        user_version(&conn).map_err(storage)
    }

    pub fn upsert_workspace(
        &self,
        path: &str,
        name: &str,
        git_root: Option<&str>,
    ) -> AiResult<i64> {
        let now = now_ms();
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute(
            "INSERT INTO ai_workspace(path, name, git_root, last_opened_at, created_at)
             VALUES (?1, ?2, ?3, ?4, ?4)
             ON CONFLICT(path) DO UPDATE SET
               name = excluded.name,
               git_root = excluded.git_root,
               last_opened_at = excluded.last_opened_at",
            params![path, name, git_root, now],
        )
        .map_err(storage)?;
        conn.query_row(
            "SELECT id FROM ai_workspace WHERE path = ?1",
            params![path],
            |row| row.get(0),
        )
        .map_err(storage)
    }

    pub fn list_workspaces(&self) -> AiResult<Vec<WorkspaceRow>> {
        let conn = self.conn.inner().map_err(storage)?;
        let mut stmt = conn
            .prepare(
                "SELECT id, path, name, git_root, last_opened_at
                 FROM ai_workspace ORDER BY last_opened_at DESC",
            )
            .map_err(storage)?;
        let rows = stmt
            .query_map([], |row| {
                Ok(WorkspaceRow {
                    id: row.get(0)?,
                    path: row.get(1)?,
                    name: row.get(2)?,
                    git_root: row.get(3)?,
                    last_opened_at: row.get(4)?,
                })
            })
            .map_err(storage)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage)?;
        Ok(rows)
    }

    pub fn workspace_id_for_path(&self, path: &str) -> AiResult<Option<i64>> {
        let conn = self.conn.inner().map_err(storage)?;
        let mut stmt = conn
            .prepare("SELECT id FROM ai_workspace WHERE path = ?1")
            .map_err(storage)?;
        let mut rows = stmt.query(params![path]).map_err(storage)?;
        match rows.next().map_err(storage)? {
            Some(row) => Ok(Some(row.get(0).map_err(storage)?)),
            None => Ok(None),
        }
    }

    pub fn set_setting(&self, key: &str, value: &str) -> AiResult<()> {
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute(
            "INSERT INTO ai_setting(key, value, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
            params![key, value, now_ms()],
        )
        .map_err(storage)?;
        Ok(())
    }

    pub fn get_setting(&self, key: &str) -> AiResult<Option<String>> {
        let conn = self.conn.inner().map_err(storage)?;
        let mut stmt = conn
            .prepare("SELECT value FROM ai_setting WHERE key = ?1")
            .map_err(storage)?;
        let mut rows = stmt.query(params![key]).map_err(storage)?;
        match rows.next().map_err(storage)? {
            Some(row) => Ok(Some(row.get(0).map_err(storage)?)),
            None => Ok(None),
        }
    }

    pub fn upsert_session_index(
        &self,
        id: &str,
        workspace_id: i64,
        title: &str,
        status: &str,
        model: Option<&str>,
        mode: Option<&str>,
    ) -> AiResult<()> {
        let now = now_ms();
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute(
            "INSERT INTO ai_session_index(
               id, workspace_id, title, status, model, mode, last_message_at, created_at, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7, ?7)
             ON CONFLICT(id) DO UPDATE SET
               workspace_id = excluded.workspace_id,
               title = excluded.title,
               status = excluded.status,
               model = excluded.model,
               mode = excluded.mode,
               last_message_at = excluded.last_message_at,
               updated_at = excluded.updated_at",
            params![id, workspace_id, title, status, model, mode, now],
        )
        .map_err(storage)?;
        Ok(())
    }

    pub fn list_session_index(&self, workspace_id: i64) -> AiResult<Vec<SessionIndexRow>> {
        let conn = self.conn.inner().map_err(storage)?;
        let mut stmt = conn
            .prepare(
                "SELECT id, workspace_id, title, status, model, mode, pinned, last_message_at, updated_at
                 FROM ai_session_index WHERE workspace_id = ?1
                 ORDER BY pinned DESC, updated_at DESC",
            )
            .map_err(storage)?;
        let rows = stmt
            .query_map(params![workspace_id], |row| {
                Ok(SessionIndexRow {
                    id: row.get(0)?,
                    workspace_id: row.get(1)?,
                    title: row.get(2)?,
                    status: row.get(3)?,
                    model: row.get(4)?,
                    mode: row.get(5)?,
                    pinned: row.get::<_, i64>(6)? != 0,
                    last_message_at: row.get(7)?,
                    updated_at: row.get(8)?,
                })
            })
            .map_err(storage)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage)?;
        Ok(rows)
    }

    pub fn get_session_index(&self, id: &str) -> AiResult<Option<SessionIndexRow>> {
        let conn = self.conn.inner().map_err(storage)?;
        let mut stmt = conn
            .prepare(
                "SELECT id, workspace_id, title, status, model, mode, pinned, last_message_at, updated_at
                 FROM ai_session_index WHERE id = ?1",
            )
            .map_err(storage)?;
        let mut rows = stmt.query(params![id]).map_err(storage)?;
        match rows.next().map_err(storage)? {
            Some(row) => Ok(Some(SessionIndexRow {
                id: row.get(0).map_err(storage)?,
                workspace_id: row.get(1).map_err(storage)?,
                title: row.get(2).map_err(storage)?,
                status: row.get(3).map_err(storage)?,
                model: row.get(4).map_err(storage)?,
                mode: row.get(5).map_err(storage)?,
                pinned: row.get::<_, i64>(6).map_err(storage)? != 0,
                last_message_at: row.get(7).map_err(storage)?,
                updated_at: row.get(8).map_err(storage)?,
            })),
            None => Ok(None),
        }
    }

    pub fn rename_session_index(&self, id: &str, title: &str) -> AiResult<()> {
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute(
            "UPDATE ai_session_index SET title = ?2, updated_at = ?3 WHERE id = ?1",
            params![id, title, now_ms()],
        )
        .map_err(storage)?;
        Ok(())
    }

    pub fn update_session_status(&self, id: &str, status: &str) -> AiResult<()> {
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute(
            "UPDATE ai_session_index SET status = ?2, updated_at = ?3 WHERE id = ?1",
            params![id, status, now_ms()],
        )
        .map_err(storage)?;
        Ok(())
    }

    pub fn touch_session(&self, id: &str) -> AiResult<()> {
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute(
            "UPDATE ai_session_index SET last_message_at = ?2, updated_at = ?2 WHERE id = ?1",
            params![id, now_ms()],
        )
        .map_err(storage)?;
        Ok(())
    }

    /// Update the pinned flag of a session index row.
    pub fn set_session_pinned(&self, id: &str, pinned: bool) -> AiResult<()> {
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute(
            "UPDATE ai_session_index SET pinned = ?2, updated_at = ?3 WHERE id = ?1",
            params![id, pinned as i64, now_ms()],
        )
        .map_err(storage)?;
        Ok(())
    }

    pub fn delete_session_index(&self, id: &str) -> AiResult<()> {
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute("DELETE FROM ai_session_index WHERE id = ?1", params![id])
            .map_err(storage)?;
        Ok(())
    }

    pub fn search_sessions(&self, query: &str, limit: i64) -> AiResult<Vec<SessionIndexRow>> {
        let conn = self.conn.inner().map_err(storage)?;
        let pattern = format!("%{query}%");
        let mut stmt = conn
            .prepare(
                "SELECT id, workspace_id, title, status, model, mode, pinned, last_message_at, updated_at
                 FROM ai_session_index
                 WHERE title LIKE ?1 OR id LIKE ?1
                 ORDER BY updated_at DESC LIMIT ?2",
            )
            .map_err(storage)?;
        let rows = stmt
            .query_map(params![pattern, limit], |row| {
                Ok(SessionIndexRow {
                    id: row.get(0)?,
                    workspace_id: row.get(1)?,
                    title: row.get(2)?,
                    status: row.get(3)?,
                    model: row.get(4)?,
                    mode: row.get(5)?,
                    pinned: row.get::<_, i64>(6)? != 0,
                    last_message_at: row.get(7)?,
                    updated_at: row.get(8)?,
                })
            })
            .map_err(storage)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage)?;
        Ok(rows)
    }

    pub fn record_approval(
        &self,
        session_id: &str,
        action: &str,
        resource: &str,
        decision: &str,
        scope: &str,
    ) -> AiResult<()> {
        let conn = self.conn.inner().map_err(storage)?;
        conn.execute(
            "INSERT INTO ai_approval_log(session_id, action, resource, decision, scope, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![session_id, action, resource, decision, scope, now_ms()],
        )
        .map_err(storage)?;
        Ok(())
    }
}

fn migrate(conn: &Connection) -> AiResult<()> {
    let version = user_version(conn).map_err(storage)?;
    if version >= SCHEMA_VERSION {
        return Ok(());
    }
    conn.execute_batch(
        r#"
        PRAGMA foreign_keys = ON;

        CREATE TABLE IF NOT EXISTS ai_workspace (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          path TEXT NOT NULL UNIQUE,
          name TEXT NOT NULL,
          git_root TEXT,
          last_opened_at INTEGER NOT NULL,
          created_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS ai_session_index (
          id TEXT PRIMARY KEY,
          workspace_id INTEGER NOT NULL,
          title TEXT NOT NULL DEFAULT '',
          status TEXT NOT NULL DEFAULT 'idle',
          model TEXT,
          mode TEXT,
          pinned INTEGER NOT NULL DEFAULT 0,
          last_message_at INTEGER,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          FOREIGN KEY(workspace_id) REFERENCES ai_workspace(id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_ai_session_workspace
          ON ai_session_index(workspace_id, updated_at DESC);

        CREATE TABLE IF NOT EXISTS ai_setting (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL,
          updated_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS ai_approval_log (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          session_id TEXT NOT NULL,
          action TEXT NOT NULL,
          resource TEXT NOT NULL,
          decision TEXT NOT NULL,
          scope TEXT NOT NULL,
          created_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_ai_approval_session
          ON ai_approval_log(session_id, created_at DESC);

        CREATE TABLE IF NOT EXISTS ai_skill_install (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          skill_id TEXT NOT NULL,
          version TEXT NOT NULL,
          path TEXT NOT NULL,
          source TEXT NOT NULL,
          hash TEXT,
          enabled INTEGER NOT NULL DEFAULT 1,
          installed_at INTEGER NOT NULL,
          UNIQUE(skill_id, version)
        );

        CREATE TABLE IF NOT EXISTS ai_attachment (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          session_id TEXT NOT NULL,
          path TEXT NOT NULL,
          mime TEXT,
          size_bytes INTEGER NOT NULL,
          sha256 TEXT,
          created_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS ai_snapshot (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          workspace_id INTEGER NOT NULL,
          session_id TEXT,
          kind TEXT NOT NULL,
          ref TEXT NOT NULL,
          created_at INTEGER NOT NULL
        );
        "#,
    )
    .map_err(storage)?;
    conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION};"))
        .map_err(storage)?;
    Ok(())
}

fn user_version(conn: &Connection) -> std::result::Result<i64, base_db::prelude::Error> {
    conn.query_row("PRAGMA user_version", [], |row| row.get(0))
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn storage(err: impl std::fmt::Display) -> AiError {
    AiError::Storage(err.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn schema_and_roundtrip() {
        let temp = tempfile::tempdir().unwrap();
        let paths = RuntimePaths::new(temp.path().join("ai-home")).unwrap();
        let store = AiStore::open(&paths).unwrap();
        assert_eq!(store.schema_version().unwrap(), SCHEMA_VERSION);

        let ws = store
            .upsert_workspace("/tmp/project", "project", None)
            .unwrap();
        let ws2 = store
            .upsert_workspace("/tmp/project", "project-renamed", None)
            .unwrap();
        assert_eq!(ws, ws2);
        let list = store.list_workspaces().unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].name, "project-renamed");

        store.set_setting("model", "opencode/beam-free").unwrap();
        assert_eq!(
            store.get_setting("model").unwrap().as_deref(),
            Some("opencode/beam-free")
        );

        store
            .upsert_session_index(
                "ses_1",
                ws,
                "hello",
                "idle",
                Some("opencode/beam-free"),
                Some("build"),
            )
            .unwrap();
        let sessions = store.list_session_index(ws).unwrap();
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].id, "ses_1");
        assert_eq!(sessions[0].pinned, false);
        store.set_session_pinned("ses_1", true).unwrap();
        let sessions = store.list_session_index(ws).unwrap();
        assert!(sessions[0].pinned);
        store.set_session_pinned("ses_1", false).unwrap();
        assert!(!store.list_session_index(ws).unwrap()[0].pinned);
        assert_eq!(store.search_sessions("hell", 10).unwrap().len(), 1);
        assert_eq!(store.search_sessions("missing", 10).unwrap().len(), 0);

        store
            .record_approval("ses_1", "edit", "*", "allow_once", "project")
            .unwrap();
    }
}
