//! Refresh tokens of the native apps, on disk so that a server restart does
//! not sign every reader out (#690).
//!
//! Only a hash of each token is stored: a copy of the file cannot be used to
//! sign in. The rotation rule is unchanged — a presented token is consumed
//! whether or not it was still valid.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use rusqlite::{params, Connection, OptionalExtension};
use sha2::{Digest, Sha256};

/// Sign-ins kept at once; the ones that expire first make room.
const MAX_TOKENS: i64 = 10_000;

pub struct RefreshTokens {
    path: PathBuf,
    ready: Mutex<bool>,
}

fn hash(token: &str) -> Vec<u8> {
    Sha256::digest(token.as_bytes()).to_vec()
}

impl RefreshTokens {
    pub fn new(state_dir: &Path) -> Self {
        Self {
            path: state_dir.join("refresh-tokens.sqlite3"),
            ready: Mutex::new(false),
        }
    }

    fn connect(&self) -> rusqlite::Result<Connection> {
        let mut ready = self.ready.lock().unwrap();
        if !*ready {
            if let Some(dir) = self.path.parent() {
                let _ = std::fs::create_dir_all(dir);
            }
        }
        let conn = Connection::open(&self.path)?;
        conn.pragma_update(None, "busy_timeout", 5000)?;
        if !*ready {
            let _ = std::fs::set_permissions(
                &self.path,
                std::os::unix::fs::PermissionsExt::from_mode(0o600),
            );
            conn.pragma_update(None, "journal_mode", "WAL")?;
            conn.execute_batch(
                "CREATE TABLE IF NOT EXISTS tokens (
                   hash      BLOB PRIMARY KEY,
                   principal TEXT NOT NULL,
                   exp       REAL NOT NULL
                 ) WITHOUT ROWID;",
            )?;
            *ready = true;
        }
        Ok(conn)
    }

    pub fn put(&self, token: &str, principal: &str, exp: f64, now: f64) -> rusqlite::Result<()> {
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;
        tx.execute("DELETE FROM tokens WHERE exp <= ?1", [now])?;
        tx.execute(
            "DELETE FROM tokens WHERE hash IN \
             (SELECT hash FROM tokens ORDER BY exp DESC LIMIT -1 OFFSET ?1)",
            [MAX_TOKENS - 1],
        )?;
        tx.execute(
            "INSERT INTO tokens (hash, principal, exp) VALUES (?1, ?2, ?3)",
            params![hash(token), principal, exp],
        )?;
        tx.commit()
    }

    /// Consume a token; its principal if it was still valid.
    pub fn take(&self, token: &str, now: f64) -> rusqlite::Result<Option<String>> {
        let found: Option<(String, f64)> = self
            .connect()?
            .query_row(
                "DELETE FROM tokens WHERE hash = ?1 RETURNING principal, exp",
                [hash(token)],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        Ok(found.filter(|(_, exp)| *exp > now).map(|(p, _)| p))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_token_outlives_the_process_and_works_once() {
        let dir = std::env::temp_dir().join(format!(
            "bookq-refresh-tokens-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        RefreshTokens::new(&dir)
            .put("first-token", "someone", 100.0, 1.0)
            .unwrap();
        let restarted = RefreshTokens::new(&dir);
        assert_eq!(restarted.take("other", 2.0).unwrap(), None);
        assert_eq!(
            restarted.take("first-token", 2.0).unwrap().as_deref(),
            Some("someone")
        );
        assert_eq!(restarted.take("first-token", 2.0).unwrap(), None);

        restarted.put("old", "someone", 3.0, 2.0).unwrap();
        assert_eq!(restarted.take("old", 4.0).unwrap(), None, "expired");
        for file in std::fs::read_dir(&dir).unwrap().flatten() {
            let bytes = std::fs::read(file.path()).unwrap();
            assert!(
                !bytes.windows(11).any(|w| w == b"first-token"),
                "only hashes"
            );
        }
    }
}
