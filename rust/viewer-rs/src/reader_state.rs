//! `/api/v1/reader-state` — small per-user facts a reader leaves in books:
//! bookmarks and spread corrections.
//!
//! The server does not know what an item means. An item is a key, a JSON value
//! (or `null` once removed) and the time the reader set it; the newer one
//! wins, so any device can send what it has in any order. `rev` counts writes,
//! which lets a device ask only for what changed since it last looked.
//!
//! Its own SQLite file rather than a table in the user-state DB: that schema
//! is shared and versioned, and losing bookmarks must never be able to take
//! membership or hidden folders with it.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use axum::body::Body;
use axum::extract::{Query, Request, State};
use axum::http::{header, HeaderValue, Method, StatusCode};
use axum::response::Response;
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde_json::{json, Value};

use crate::state::{as_int, detail, json_response, now_secs, POSITION_TS_FUTURE_SLACK_MS};
use crate::{caller, method_not_allowed, serve, AppState};

const MAX_KEY_CHARS: usize = 1024;
const MAX_VALUE_BYTES: usize = 4096;
const MAX_ITEMS_PER_PUT: usize = 500;
const MAX_ITEMS_PER_USER: i64 = 50_000;

#[derive(Clone, Debug, PartialEq)]
pub struct Item {
    pub key: String,
    /// `None` is a removal; it is kept so an older device cannot undo it.
    pub value: Option<String>,
    pub ts: i64,
}

pub struct Store {
    path: PathBuf,
    ready: Mutex<bool>,
}

impl Store {
    pub fn new(state_dir: &Path) -> Self {
        Self {
            path: state_dir.join("reader-state.sqlite3"),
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
            conn.pragma_update(None, "journal_mode", "WAL")?;
            conn.execute_batch(
                "CREATE TABLE IF NOT EXISTS items (
                   user_key TEXT NOT NULL,
                   key      TEXT NOT NULL,
                   value    TEXT,
                   ts       INTEGER NOT NULL,
                   rev      INTEGER NOT NULL,
                   PRIMARY KEY (user_key, key)
                 ) WITHOUT ROWID;
                 CREATE INDEX IF NOT EXISTS items_by_rev ON items (user_key, rev);",
            )?;
            let _ = std::fs::set_permissions(
                &self.path,
                std::os::unix::fs::PermissionsExt::from_mode(0o600),
            );
            *ready = true;
        }
        Ok(conn)
    }

    fn rev(conn: &Connection, user: &str) -> rusqlite::Result<i64> {
        conn.query_row(
            "SELECT COALESCE(MAX(rev), 0) FROM items WHERE user_key = ?1",
            [user],
            |r| r.get(0),
        )
    }

    /// Everything written after `since`, oldest write first.
    pub fn since(&self, user: &str, since: i64) -> rusqlite::Result<(i64, Vec<Item>)> {
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;
        let rev = Self::rev(&tx, user)?;
        // Counted in a database that has been lost since, or set back to a
        // backup: what this device knows of the present one is nothing.
        let since = if since > rev { 0 } else { since };
        let items = {
            let mut stmt = tx.prepare(
                "SELECT key, value, ts FROM items WHERE user_key = ?1 AND rev > ?2 ORDER BY rev",
            )?;
            let rows = stmt.query_map(params![user, since], |r| {
                Ok(Item {
                    key: r.get(0)?,
                    value: r.get(1)?,
                    ts: r.get(2)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
        };
        tx.commit()?;
        Ok((rev, items))
    }

    /// Store what is newer; return the items that lost to a newer one. `None`
    /// when the user is out of room.
    pub fn put(&self, user: &str, items: &[Item]) -> rusqlite::Result<Option<(i64, Vec<Item>)>> {
        let mut conn = self.connect()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut rev = Self::rev(&tx, user)?;
        let mut newer = Vec::new();
        for item in items {
            let have: Option<(Option<String>, i64)> = tx
                .query_row(
                    "SELECT value, ts FROM items WHERE user_key = ?1 AND key = ?2",
                    params![user, item.key],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            match have {
                Some((value, ts)) if ts > item.ts => newer.push(Item {
                    key: item.key.clone(),
                    value,
                    ts,
                }),
                // The same write sent twice is not a change.
                Some((value, ts)) if ts == item.ts && value == item.value => {}
                _ => {
                    rev += 1;
                    tx.execute(
                        "INSERT INTO items (user_key, key, value, ts, rev) VALUES (?1, ?2, ?3, ?4, ?5) \
                         ON CONFLICT (user_key, key) DO UPDATE \
                         SET value = excluded.value, ts = excluded.ts, rev = excluded.rev",
                        params![user, item.key, item.value, item.ts, rev],
                    )?;
                }
            }
        }
        let held: i64 = tx.query_row(
            "SELECT COUNT(*) FROM items WHERE user_key = ?1",
            [user],
            |r| r.get(0),
        )?;
        if held > MAX_ITEMS_PER_USER {
            return Ok(None); // drops the transaction
        }
        tx.commit()?;
        Ok(Some((rev, newer)))
    }
}

fn items_json(items: &[Item]) -> Value {
    items
        .iter()
        .map(|i| {
            let value = i
                .value
                .as_deref()
                .and_then(|v| serde_json::from_str::<Value>(v).ok());
            json!({"key": i.key, "value": value, "ts": i.ts})
        })
        .collect()
}

fn parse(body: &[u8], now_ms: i64) -> Result<Vec<Item>, &'static str> {
    let body: Value = serde_json::from_slice(body).map_err(|_| "invalid JSON body")?;
    let list = body["items"].as_array().ok_or("expected {items: [...]}")?;
    if list.len() > MAX_ITEMS_PER_PUT {
        return Err("too many items");
    }
    list.iter()
        .map(|item| {
            let key = item["key"].as_str().ok_or("invalid key")?;
            if key.is_empty() || key.chars().count() > MAX_KEY_CHARS || key.contains('\0') {
                return Err("invalid key");
            }
            let ts = as_int(&item["ts"])
                .filter(|&t| t >= 0)
                .ok_or("invalid ts")?;
            // A clock that runs ahead would win against every other device.
            if ts > now_ms + POSITION_TS_FUTURE_SLACK_MS {
                return Err("ts too far in the future");
            }
            let value = match item.get("value") {
                None => return Err("value required (null removes)"),
                Some(Value::Null) => None,
                Some(v) => Some(v.to_string()),
            };
            if value.as_ref().is_some_and(|v| v.len() > MAX_VALUE_BYTES) {
                return Err("value too large");
            }
            Ok(Item {
                key: key.to_string(),
                value,
                ts,
            })
        })
        .collect()
}

pub async fn handle(State(st): State<AppState>, req: Request<Body>) -> Response {
    let Some(user) = caller(&st, req.headers()) else {
        return detail(StatusCode::UNAUTHORIZED, "authentication required");
    };
    let user = user.email.trim().to_lowercase();
    if user.is_empty() {
        return detail(StatusCode::FORBIDDEN, "session has no usable identity");
    }
    let store = st.reader_state.clone();
    let headers = req.headers().clone();
    let answer = match *req.method() {
        Method::GET => {
            let q = Query::<std::collections::HashMap<String, String>>::try_from_uri(req.uri())
                .map(|q| q.0)
                .unwrap_or_default();
            let since = match q.get("since").map(|s| s.parse::<i64>()) {
                None => 0,
                Some(Ok(n @ 0..=9_007_199_254_740_991)) => n,
                Some(_) => return detail(StatusCode::BAD_REQUEST, "invalid since"),
            };
            tokio::task::spawn_blocking(move || store.since(&user, since).map(Some)).await
        }
        Method::PUT => {
            let Ok(body) = http_body_util::BodyExt::collect(req.into_body()).await else {
                return detail(StatusCode::BAD_REQUEST, "invalid body");
            };
            let items = match parse(&body.to_bytes(), (now_secs() * 1000.0) as i64) {
                Ok(items) => items,
                Err(why) => return detail(StatusCode::BAD_REQUEST, why),
            };
            tokio::task::spawn_blocking(move || store.put(&user, &items)).await
        }
        _ => return method_not_allowed("GET, PUT"),
    };
    match answer {
        Ok(Ok(Some((rev, items)))) => {
            let mut res = json_response(
                StatusCode::OK,
                &json!({"rev": rev, "items": items_json(&items)}),
            );
            res.headers_mut()
                .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
            serve::maybe_gzip(&headers, res, true).await
        }
        Ok(Ok(None)) => detail(StatusCode::INSUFFICIENT_STORAGE, "too many items"),
        _ => detail(
            StatusCode::SERVICE_UNAVAILABLE,
            "reader-state store unavailable",
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store(tag: &str) -> Store {
        let dir = std::env::temp_dir().join(format!(
            "bookq-reader-state-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        Store::new(&dir)
    }
    fn item(key: &str, value: Option<&str>, ts: i64) -> Item {
        Item {
            key: key.into(),
            value: value.map(str::to_string),
            ts,
        }
    }

    #[test]
    fn the_newer_write_wins_in_any_order() {
        let s = store("lww");
        s.put("a", &[item("k", Some("2"), 20)]).unwrap();
        let (_, lost) = s.put("a", &[item("k", Some("1"), 10)]).unwrap().unwrap();
        assert_eq!(
            lost,
            vec![item("k", Some("2"), 20)],
            "the sender learns the newer value"
        );
        s.put("a", &[item("k", None, 30)]).unwrap();
        s.put("a", &[item("k", Some("late"), 25)]).unwrap();
        assert_eq!(
            s.since("a", 0).unwrap().1,
            vec![item("k", None, 30)],
            "a removal is not undone"
        );
        assert!(
            s.since("b", 0).unwrap().1.is_empty(),
            "users do not see each other"
        );
    }

    #[test]
    fn since_returns_only_what_changed() {
        let s = store("since");
        let (rev, _) = s
            .put("a", &[item("x", Some("1"), 1), item("y", Some("1"), 1)])
            .unwrap()
            .unwrap();
        assert!(s.since("a", rev).unwrap().1.is_empty());
        let (again, _) = s.put("a", &[item("x", Some("1"), 1)]).unwrap().unwrap();
        assert_eq!(again, rev, "a repeated write is not news");
        s.put("a", &[item("x", Some("2"), 2)]).unwrap();
        assert_eq!(s.since("a", rev).unwrap().1, vec![item("x", Some("2"), 2)]);
    }

    #[test]
    fn a_device_that_is_ahead_of_the_database_gets_everything() {
        let s = store("set-back");
        assert_eq!(s.since("a", 7).unwrap(), (0, vec![]));
        let all = [item("x", Some("1"), 1), item("y", None, 1)];
        let (rev, _) = s.put("a", &all).unwrap().unwrap();
        assert_eq!(s.since("a", rev + 1).unwrap(), (rev, all.to_vec()));
        assert_eq!(s.since("a", rev).unwrap(), (rev, vec![]));
    }

    #[test]
    fn parse_refuses_what_would_poison_the_store() {
        let ok = |b: &str| parse(b.as_bytes(), 1_000_000);
        assert_eq!(
            ok(r#"{"items":[{"key":"k","value":{"a":1},"ts":5}]}"#).unwrap()[0]
                .value
                .as_deref(),
            Some(r#"{"a":1}"#)
        );
        assert_eq!(
            ok(r#"{"items":[{"key":"k","value":null,"ts":5}]}"#).unwrap()[0].value,
            None
        );
        for bad in [
            r#"[]"#,
            r#"{"items":[{"key":"","value":1,"ts":5}]}"#,
            r#"{"items":[{"key":"k","ts":5}]}"#,
            r#"{"items":[{"key":"k","value":1,"ts":-1}]}"#,
            r#"{"items":[{"key":"k","value":1,"ts":999999999}]}"#,
        ] {
            assert!(ok(bad).is_err(), "{bad}");
        }
    }
}
