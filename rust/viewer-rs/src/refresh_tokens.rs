//! Refresh tokens of the native apps, on disk so that a server restart does
//! not sign every reader out (#690).
//!
//! Only a hash of each token is stored: a copy of the file cannot be used to
//! sign in. The rotation rule is unchanged — a presented token is consumed
//! whether or not it was still valid.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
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
        Self::insert(&tx, token, principal, exp, now)?;
        tx.commit()
    }

    fn insert(
        conn: &Connection,
        token: &str,
        principal: &str,
        exp: f64,
        now: f64,
    ) -> rusqlite::Result<()> {
        conn.execute("DELETE FROM tokens WHERE exp <= ?1", [now])?;
        conn.execute(
            "DELETE FROM tokens WHERE hash IN \
             (SELECT hash FROM tokens ORDER BY exp DESC LIMIT -1 OFFSET ?1)",
            [MAX_TOKENS - 1],
        )?;
        conn.execute(
            "INSERT INTO tokens (hash, principal, exp) VALUES (?1, ?2, ?3)",
            params![hash(token), principal, exp],
        )?;
        Ok(())
    }

    /// Consume a token and, if it was still valid, store the one that takes its
    /// place until `exp`; the principal of both. When this fails nothing has
    /// happened: the client was given nothing and has to come back with the
    /// token it has.
    pub fn rotate(
        &self,
        token: &str,
        next: &str,
        exp: f64,
        now: f64,
    ) -> rusqlite::Result<Option<String>> {
        let mut conn = self.connect()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let found: Option<(String, f64)> = tx
            .query_row(
                "DELETE FROM tokens WHERE hash = ?1 RETURNING principal, exp",
                [hash(token)],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let who = found.filter(|(_, exp)| *exp > now).map(|(who, _)| who);
        if let Some(who) = &who {
            Self::insert(&tx, next, who, exp, now)?;
        }
        tx.commit()?;
        Ok(who)
    }

    /// Let every new token be refused, as a full disk does.
    #[cfg(test)]
    pub fn refuse_new(&self, refused: bool) {
        let conn = self.connect().unwrap();
        conn.execute_batch(if refused {
            "CREATE TRIGGER full BEFORE INSERT ON tokens
             BEGIN SELECT RAISE(FAIL, 'disk full'); END;"
        } else {
            "DROP TRIGGER full;"
        })
        .unwrap();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!(
            "bookq-refresh-tokens-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }

    #[test]
    fn a_token_outlives_the_process_and_works_once() {
        let dir = state_dir("once");
        RefreshTokens::new(&dir)
            .put("first-token", "someone", 100.0, 1.0)
            .unwrap();
        let restarted = RefreshTokens::new(&dir);
        let rotate = |token, next, now| restarted.rotate(token, next, 100.0, now).unwrap();
        assert_eq!(rotate("other", "a", 2.0), None);
        assert_eq!(rotate("first-token", "b", 2.0).as_deref(), Some("someone"));
        assert_eq!(rotate("first-token", "c", 2.0), None);
        assert_eq!(rotate("b", "d", 2.0).as_deref(), Some("someone"));

        restarted.put("old", "someone", 3.0, 2.0).unwrap();
        assert_eq!(rotate("old", "e", 4.0), None, "expired");
        assert_eq!(rotate("old", "f", 2.0), None, "used up all the same");
        for unused in ["a", "c", "e", "f"] {
            assert_eq!(rotate(unused, "g", 2.0), None, "{unused} was never valid");
        }
        for file in std::fs::read_dir(&dir).unwrap().flatten() {
            let bytes = std::fs::read(file.path()).unwrap();
            assert!(
                !bytes.windows(11).any(|w| w == b"first-token"),
                "only hashes"
            );
        }
    }

    #[test]
    fn a_token_that_could_not_be_replaced_still_works() {
        let tokens = RefreshTokens::new(&state_dir("full"));
        tokens.put("mine", "someone", 100.0, 1.0).unwrap();
        tokens.refuse_new(true);
        assert!(tokens.rotate("mine", "lost", 100.0, 2.0).is_err());
        tokens.refuse_new(false);
        assert_eq!(tokens.rotate("lost", "x", 100.0, 2.0).unwrap(), None);
        let who = tokens.rotate("mine", "next", 100.0, 2.0).unwrap();
        assert_eq!(who.as_deref(), Some("someone"));
    }

    #[test]
    fn of_two_requests_with_one_token_one_succeeds() {
        let tokens = RefreshTokens::new(&state_dir("race"));
        for round in 0..20 {
            let token = format!("token {round}");
            tokens.put(&token, "someone", 100.0, 1.0).unwrap();
            let start = std::sync::Barrier::new(4);
            let won = std::thread::scope(|scope| {
                let tries: Vec<_> = (0..4)
                    .map(|i| {
                        let (tokens, token, start) = (&tokens, &token, &start);
                        scope.spawn(move || {
                            start.wait();
                            let next = format!("next {round} {i}");
                            tokens.rotate(token, &next, 100.0, 2.0).unwrap()
                        })
                    })
                    .collect();
                tries.into_iter().filter_map(|t| t.join().unwrap()).count()
            });
            assert_eq!(won, 1);
        }
    }
}
