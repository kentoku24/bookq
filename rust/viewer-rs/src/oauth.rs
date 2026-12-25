//! The `auth` gate — OAuth + native-token surface (issue #400).
//!
//! Ports `app/auth.py`'s three auth routes and `app/auth_token.py`'s
//! `/api/v1/auth/token` under a single native id so the whole surface
//! crosses backends together (the callback mints the one-time codes the
//! token endpoint consumes — splitting them across processes 401s every
//! login).
//!
//! Google round-trip differences vs authlib, and why they are safe:
//!
//! * `authorize_access_token` verifies the `id_token` signature via
//!   Google's JWKS. This port fetches `/v1/userinfo` with the access
//!   token instead — the token endpoint exchange is client-secret
//!   authenticated and TLS-pinned, and only Google answers userinfo for
//!   a valid token, so origin assurance is equivalent without a JWKS
//!   round-trip.
//! * authlib binds the OAuth `state` to the browser through the signed
//!   `session` cookie (`_state_google_*` + `bookq_native_pkce` ride
//!   inside it). This port carries the same data in a dedicated
//!   `bookq_oauth` cookie signed with the same itsdangerous scheme —
//!   same browser binding, same tamper evidence, and it survives
//!   restarts exactly like the session cookie. A bare server-side state
//!   map would drop the browser binding (login CSRF).
//! * One-time codes live in process memory (they last two minutes);
//!   refresh tokens are kept in [`RefreshTokens`] so a restart does not
//!   sign the native apps out (#690).
//! * The tx cookie is deliberately tighter than authlib's: one
//!   `bookq_oauth` slot per browser (a second login supersedes the
//!   first) and a 600 s TTL (authlib's `_state_*` rides the 7-day
//!   session). Both shrink the attack surface; a stalled or
//!   superseded flow just retries.
//! * `nonce` is not sent on the authorize URL — authlib includes it to
//!   bind the `id_token` it verifies; this port never reads `id_token`
//!   (userinfo path above), so a nonce would bind nothing.
//!
//! Cookie attributes mirror `SessionMiddleware`: login emits
//! `bookq_oauth=<signed>; path=/; Max-Age=600; httponly; samesite=lax;
//! secure`, the callback mints `session=<signed>; path=/; Max-Age=604800;
//! httponly; samesite=lax; secure`, and clears emit `name=null; path=/;
//! expires=Thu, 01 Jan 1970 00:00:00 GMT; <flags>`. `Vary: Cookie` is
//! appended on every endpoint that touches the session upstream — all
//! three `/auth/*` routes do; the token endpoint does not.
//!
//! Config: `GOOGLE_CLIENT_ID`/`GOOGLE_CLIENT_SECRET`/`BASE_URL`/
//! `SECRET_KEY` are all required — the gate
//! is atomic, so missing config disables the whole auth surface: it is
//! warned at startup and the routes answer 501 locally (#532 — no
//! upstream fallback exists anymore). Dev/test rigs run with dummy
//! `ci-dummy` creds or `BOOKQ_TEST_MODE` to keep the surface live.
//!
//! Any signed `session` cookie whose payload won't parse (starlette's
//! `json.loads` raising → HTTP 500 before the handler runs) answers 500
//! locally — the callers check `SessionLookup::Corrupt`.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::{
    body::Body,
    http::{header, HeaderMap, HeaderValue, Method, StatusCode},
    response::Response,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use hmac::{Hmac, Mac};
use rand::RngCore;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::auth::{self, SessionKey, SessionLookup};
use crate::refresh_tokens::RefreshTokens;
use crate::state;
use crate::users::{UserDirectory, UserStore};

const AUTH_ENDPOINT: &str = "https://accounts.google.com/o/oauth2/v2/auth";
const TOKEN_ENDPOINT: &str = "https://oauth2.googleapis.com/token";
const USERINFO_ENDPOINT: &str = "https://openidconnect.googleapis.com/v1/userinfo";

/// Signed-cookie transaction store replacing the `_state_*` +
/// `bookq_native_pkce` session entries authlib maintains.
const OAUTH_COOKIE: &str = "bookq_oauth";
const OAUTH_TX_MAX_AGE_S: i64 = 600;

const ACCESS_TTL_S: i64 = 3600;
const CODE_TTL_S: f64 = 120.0;
const REFRESH_TTL_S: f64 = 30.0 * 86400.0;
/// `auth_token.py:_MAX_ENTRIES` — per-store bound.
const MAX_ENTRIES: usize = 10_000;

/// `exchange_token` principal — `name`/`picture` stay `Value` so a JSON
/// null survives into the session/JWT exactly like Python's `None`.
struct Principal {
    email: String,
    name: Value,
    picture: Value,
}

struct CodeEntry {
    principal: Principal,
    challenge: String,
    exp: f64,
}

/* #559 (AUTH-01): per-client-IP throttling for the auth surface.
 * viewer-rs has no host port — every request arrives via the
 * tailscale/cloudflared sidecar, so the client identity comes only
 * from proxy-set headers (the TCP peer is the sidecar for everyone).
 * Two fixed windows: token-exchange FAILURES (legit traffic never
 * accrues them, so native-app retries can't false-positive) and login
 * initiations (generous — only script floods reach it). */
const AUTH_FAIL_WINDOW_S: f64 = 60.0;
const AUTH_FAIL_MAX: u32 = 20;
const AUTH_LOGIN_WINDOW_S: f64 = 60.0;
const AUTH_LOGIN_MAX: u32 = 120;
/// Bound on tracked IPs — evict windows that lapsed long ago.
const AUTH_RATE_MAX_IPS: usize = 4096;

#[derive(Default)]
struct HitEntry {
    start: f64,
    count: u32,
}

pub struct AuthRateLimit {
    fails: Mutex<HashMap<String, HitEntry>>,
    logins: Mutex<HashMap<String, HitEntry>>,
}

impl AuthRateLimit {
    pub fn new() -> Self {
        Self {
            fails: Mutex::new(HashMap::new()),
            logins: Mutex::new(HashMap::new()),
        }
    }

    /// Over the token-failure budget? Peek only — does not count.
    /// `Some(retry_after_secs)` while throttled.
    pub fn token_throttled(&self, ip: &str) -> Option<u32> {
        let now = now_secs_f64();
        let map = self.fails.lock().unwrap();
        let e = map.get(ip)?;
        if now - e.start >= AUTH_FAIL_WINDOW_S || e.count < AUTH_FAIL_MAX {
            return None;
        }
        Some(((e.start + AUTH_FAIL_WINDOW_S - now).ceil().max(1.0)) as u32)
    }

    /// Record one failed token exchange for `ip`.
    pub fn token_fail(&self, ip: &str) {
        let now = now_secs_f64();
        let mut map = self.fails.lock().unwrap();
        if map.len() > AUTH_RATE_MAX_IPS {
            map.retain(|_, v| now - v.start < AUTH_FAIL_WINDOW_S * 4.0);
        }
        // Hard cap: a flood of fresh IPs must not grow the map without
        // bound — the retain above only drops entries idle for 4
        // windows, so an all-fresh map would otherwise keep growing
        // (#599 review). Past the cap, untracked IPs simply aren't
        // counted: tracking them has diminishing value once an attacker
        // can rotate addresses anyway, and legit IPs are unaffected.
        if map.len() >= AUTH_RATE_MAX_IPS && !map.contains_key(ip) {
            return;
        }
        let e = map.entry(ip.to_string()).or_insert(HitEntry {
            start: now,
            count: 0,
        });
        if now - e.start >= AUTH_FAIL_WINDOW_S {
            e.start = now;
            e.count = 0;
        }
        e.count += 1;
    }

    /// Count one login initiation; `Some(retry_after_secs)` once the
    /// per-IP budget is spent.
    pub fn login_hit(&self, ip: &str) -> Option<u32> {
        let now = now_secs_f64();
        let mut map = self.logins.lock().unwrap();
        if map.len() > AUTH_RATE_MAX_IPS {
            map.retain(|_, v| now - v.start < AUTH_LOGIN_WINDOW_S * 4.0);
        }
        // Same hard cap as token_fail — see the comment there.
        if map.len() >= AUTH_RATE_MAX_IPS && !map.contains_key(ip) {
            return None;
        }
        let e = map.entry(ip.to_string()).or_insert(HitEntry {
            start: now,
            count: 0,
        });
        if now - e.start >= AUTH_LOGIN_WINDOW_S {
            e.start = now;
            e.count = 0;
        }
        if e.count >= AUTH_LOGIN_MAX {
            return Some(((e.start + AUTH_LOGIN_WINDOW_S - now).ceil().max(1.0)) as u32);
        }
        e.count += 1;
        None
    }
}

/// #559: client identity for auth throttling/logging. Only proxy-set
/// headers are meaningful — `CF-Connecting-IP` is edge-managed on the
/// public (cloudflared) path; XFF's LAST entry is what our sidecar
/// appended. Everything else collapses to "unknown".
pub fn client_ip(headers: &HeaderMap) -> String {
    let pick = |name: &str| -> Option<&str> {
        headers
            .get(name)
            .and_then(|v| v.to_str().ok())
            .map(str::trim)
            .filter(|s| !s.is_empty())
    };
    // Prefer XFF's LAST entry over `cf-connecting-ip`: on the tailnet
    // path a client can spoof the CF header but cannot rewrite the
    // entry our sidecar appended — trusting CF first let tailnet
    // clients rotate fake IPs and bypass the auth throttle (#599
    // review). On the public (cloudflared) path CF edge manages both
    // headers so either order yields the same client IP.
    let ip = pick("x-forwarded-for")
        .and_then(|xff| xff.rsplit(',').map(str::trim).find(|s| !s.is_empty()))
        .or_else(|| pick("cf-connecting-ip"));
    ip.unwrap_or("unknown").chars().take(64).collect()
}

trait HasExp {
    fn exp(&self) -> f64;
}
impl HasExp for CodeEntry {
    fn exp(&self) -> f64 {
        self.exp
    }
}

/// `_evict_expired`: drop `exp <= now` first, then bound the store by
/// evicting the earliest-expiry entry.
fn evict_expired<V: HasExp>(store: &mut HashMap<String, V>) {
    let now = now_secs_f64();
    store.retain(|_, v| v.exp() > now);
    if store.len() > MAX_ENTRIES {
        if let Some(oldest) = store
            .iter()
            .min_by(|a, b| {
                a.1.exp()
                    .partial_cmp(&b.1.exp())
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
            .map(|(k, _)| k.clone())
        {
            store.remove(&oldest);
        }
    }
}

/// What `from_env` resolved for the auth surface (#532: always native).
pub enum Configured {
    /// Config complete — `/auth/*` and `/api/v1/auth/token` are served.
    Ready(AuthFlow),
    /// Required env is missing — the surface answers 501 locally.
    Missing(Vec<&'static str>),
}

/// Everything the native auth surface needs. Constructed once at
/// startup; `AppState.auth_flow` holds `Option<Arc<AuthFlow>>` where
/// `Some` implies configured, `None` answers 501.
pub struct AuthFlow {
    http: reqwest::Client,
    client_id: String,
    client_secret: String,
    /// `BASE_URL.rstrip("/") + "/auth/callback"` — rs cannot derive the
    /// public URL from behind the sidecar, so BASE_URL is required.
    redirect_uri: String,
    /// Optional native-only OAuth redirect URI on a WebAPK-scope-external
    /// auth host. Google requires the token exchange to repeat exactly the
    /// redirect URI used for authorization.
    native_redirect_uri: String,
    session_key: SessionKey,
    secret_key: String,
    /// Membership is DB-authoritative; the callback checks this store
    /// directly so a just-added member can log in without waiting for the
    /// directory refresh.
    users: Arc<UserStore>,
    directory: Arc<UserDirectory>,
    /// `app.state.auth_codes` — one-time PKCE codes (`token_urlsafe(32)`).
    codes: Mutex<HashMap<String, CodeEntry>>,
    /// Rotating refresh tokens (`token_urlsafe(48)`).
    refresh: RefreshTokens,
    /// #559: per-IP auth throttling (token failures + login hits).
    rate: AuthRateLimit,
}

fn valid_https_base(raw: &str) -> bool {
    raw.parse::<axum::http::Uri>().ok().is_some_and(|u| {
        u.scheme_str() == Some("https") && u.host().is_some() && u.query().is_none()
    })
}

fn native_redirect_uri(base_url: &str) -> String {
    let configured = std::env::var("BOOKQ_NATIVE_AUTH_BASE_URL")
        .ok()
        .filter(|v| !v.trim().is_empty());
    let base = match configured {
        Some(v) if valid_https_base(v.trim()) => v.trim().to_string(),
        Some(_) => {
            tracing::warn!(
                "ignoring malformed BOOKQ_NATIVE_AUTH_BASE_URL; using BASE_URL for native auth"
            );
            base_url.trim_end_matches('/').to_string()
        }
        None => base_url.trim_end_matches('/').to_string(),
    };
    format!("{}/auth/callback", base.trim_end_matches('/'))
}

impl AuthFlow {
    pub fn from_env(
        users: Arc<UserStore>,
        directory: Arc<UserDirectory>,
        state_dir: &std::path::Path,
    ) -> Configured {
        let mut missing = Vec::new();
        let mut get = |name: &'static str| match std::env::var(name) {
            Ok(v) if !v.is_empty() => Some(v),
            _ => {
                missing.push(name);
                None
            }
        };
        let client_id = get("GOOGLE_CLIENT_ID");
        let client_secret = get("GOOGLE_CLIENT_SECRET");
        let base_url = get("BASE_URL");
        let secret_key = get("SECRET_KEY");
        drop(get);
        let (Some(client_id), Some(client_secret), Some(base_url), Some(secret_key)) =
            (client_id, client_secret, base_url, secret_key)
        else {
            return Configured::Missing(missing);
        };
        // `session_key` returns None only on an empty secret, already
        // excluded by the non-empty check above.
        let Some(session_key) = auth::session_key(&secret_key) else {
            return Configured::Missing(vec!["SECRET_KEY"]);
        };
        Configured::Ready(Self {
            http: reqwest::Client::builder()
                .timeout(Duration::from_secs(15))
                .build()
                .expect("reqwest client"),
            client_id,
            client_secret,
            redirect_uri: format!("{}/auth/callback", base_url.trim_end_matches('/')),
            native_redirect_uri: native_redirect_uri(&base_url),
            session_key,
            refresh: RefreshTokens::new(state_dir, &secret_key),
            secret_key,
            users,
            directory,
            codes: Mutex::new(HashMap::new()),
            rate: AuthRateLimit::new(),
        })
    }

    /// End every sign-in of a member's native apps.
    pub(crate) fn revoke(&self, email: &str) -> rusqlite::Result<usize> {
        self.refresh.revoke(email)
    }

    /// Nobody gets back in with what they were given while a member. The store
    /// decides, not the directory: one that could not be read yet has no members,
    /// and a 401 is final to the apps.
    fn refusal(&self, email: &str) -> Option<(StatusCode, Value)> {
        match self.users.is_active(email) {
            Ok(true) => None,
            Ok(false) => {
                let _ = self.refresh.revoke(email);
                Some((StatusCode::UNAUTHORIZED, json!({"detail": "not a member"})))
            }
            Err(_) => Some(store_unavailable()),
        }
    }

    /// `issue_auth_code` — mint a one-time code bound to the PKCE
    /// challenge the callback carried in its tx cookie.
    fn issue_code(&self, principal: Principal, challenge: &str) -> String {
        let mut codes = self.codes.lock().unwrap();
        evict_expired(&mut codes);
        let code = token_urlsafe(32);
        codes.insert(
            code.clone(),
            CodeEntry {
                principal,
                challenge: challenge.to_string(),
                exp: now_secs_f64() + CODE_TTL_S,
            },
        );
        code
    }

    /// `_issue_pair` — refresh token + HS256 access JWT, py's literal
    /// response dict order. The refresh token has been stored already.
    fn pair(&self, principal: &Principal, refresh: &str) -> Value {
        json!({
            "access_token": mint_access(&self.secret_key, principal),
            "token_type": "Bearer",
            "expires_in": ACCESS_TTL_S,
            "refresh_token": refresh,
        })
    }

    /// `exchange_token` — verbatim port: consume code (PKCE-verified) or
    /// rotate a refresh token; return (status, payload).
    fn exchange(&self, body: &Value) -> (StatusCode, Value) {
        if !body.is_object() {
            return (
                StatusCode::BAD_REQUEST,
                json!({"detail": "expected JSON object"}),
            );
        }
        let refresh = token_urlsafe(48);
        let now = now_secs_f64();
        let principal = match body.get("grant_type").and_then(Value::as_str) {
            Some("authorization_code") => {
                let code = body.get("code").and_then(Value::as_str).unwrap_or("");
                let verifier = body
                    .get("code_verifier")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                if code.is_empty() || verifier.is_empty() {
                    return (
                        StatusCode::BAD_REQUEST,
                        json!({"detail": "code and code_verifier required"}),
                    );
                }
                // Pop first: one-time even when the verifier is wrong —
                // guessing attempts get no second shot at the same code.
                let entry = self.codes.lock().unwrap().remove(code);
                let Some(entry) = entry.filter(|e| e.exp > now_secs_f64()) else {
                    return (
                        StatusCode::UNAUTHORIZED,
                        json!({"detail": "invalid or expired code"}),
                    );
                };
                if !ct_eq(&s256(verifier), &entry.challenge) {
                    return (
                        StatusCode::UNAUTHORIZED,
                        json!({"detail": "PKCE verification failed"}),
                    );
                }
                let p = entry.principal;
                if let Some(refused) = self.refusal(&p.email) {
                    return refused;
                }
                let who = json!([p.email, p.name, p.picture]).to_string();
                let stored = self.refresh.put(&refresh, &who, now + REFRESH_TTL_S, now);
                if stored.is_err() {
                    return store_unavailable();
                }
                p
            }
            Some("refresh_token") => {
                let token = body
                    .get("refresh_token")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                if token.is_empty() {
                    return (
                        StatusCode::BAD_REQUEST,
                        json!({"detail": "refresh_token required"}),
                    );
                }
                let principal = |who: String| serde_json::from_str::<[Value; 3]>(&who).ok();
                let Ok(owner) = self.refresh.owner(token, now) else {
                    return store_unavailable();
                };
                if let Some([Value::String(email), ..]) = owner.and_then(principal) {
                    if let Some(refused) = self.refusal(&email) {
                        return refused;
                    }
                }
                // Rotation: the presented token is consumed whether or
                // not it was still valid — a replayed old token dies. If its
                // successor cannot be stored it stays, for the next try.
                let exp = now + REFRESH_TTL_S;
                let Ok(who) = self.refresh.rotate(token, &refresh, exp, now) else {
                    return store_unavailable();
                };
                let Some([Value::String(email), name, picture]) = who.and_then(principal) else {
                    return (
                        StatusCode::UNAUTHORIZED,
                        json!({"detail": "invalid or expired refresh_token"}),
                    );
                };
                Principal {
                    email,
                    name,
                    picture,
                }
            }
            _ => {
                return (
                    StatusCode::BAD_REQUEST,
                    json!({"detail": "unsupported grant_type"}),
                )
            }
        };
        (StatusCode::OK, self.pair(&principal, &refresh))
    }
}

/// Not a 401: the app must try again rather than sign the reader out.
fn store_unavailable() -> (StatusCode, Value) {
    (
        StatusCode::SERVICE_UNAVAILABLE,
        json!({"detail": "token store unavailable"}),
    )
}

fn now_secs_f64() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn now_secs_i64() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// `secrets.token_urlsafe(n)` — n random bytes, urlsafe-b64 without
/// padding (n=32 → 43 chars).
fn token_urlsafe(nbytes: usize) -> String {
    let mut b = vec![0u8; nbytes];
    rand::rng().fill_bytes(&mut b);
    URL_SAFE_NO_PAD.encode(b)
}

/// `urllib.parse.quote_plus(s, safe="")` — alnum + `_.-~` pass through,
/// space → `+`, everything else `%XX` uppercase on the UTF-8 bytes.
fn quote_plus(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for &b in s.as_bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'_' | b'.' | b'-' | b'~' => {
                out.push(b as char)
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

/// `_s256` — base64url(SHA256(verifier)) without padding. Non-ASCII
/// verifiers make Python's `.encode("ascii")` raise → `ok=False`; here
/// UTF-8 bytes hash the same way and simply mismatch, so both 401.
fn s256(verifier: &str) -> String {
    URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()))
}

/// `hmac.compare_digest` — constant-time over equal lengths.
fn ct_eq(a: &str, b: &str) -> bool {
    let (a, b) = (a.as_bytes(), b.as_bytes());
    if a.len() != b.len() {
        return false;
    }
    a.iter()
        .zip(b.iter())
        .fold(0u8, |acc, (x, y)| acc | (x ^ y))
        == 0
}

/// `_mint_access` — HS256 compact JWT, claims `{sub,name,picture,iat,exp}`.
fn mint_access(secret: &str, principal: &Principal) -> String {
    let now = now_secs_i64();
    let header = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let claims = json!({
        "sub": principal.email,
        "name": principal.name,
        "picture": principal.picture,
        "iat": now,
        "exp": now + ACCESS_TTL_S,
    });
    let payload = URL_SAFE_NO_PAD.encode(serde_json::to_string(&claims).unwrap());
    let input = format!("{header}.{payload}");
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(secret.as_bytes()).expect("hmac key");
    mac.update(input.as_bytes());
    let sig = URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes());
    format!("{input}.{sig}")
}

// ── responses ───────────────────────────────────────────────────────────────

fn redirect(location: &str, status: StatusCode) -> Response {
    Response::builder()
        .status(status)
        .header(header::LOCATION, location)
        .body(Body::empty())
        .unwrap()
}

fn append_set_cookie(res: &mut Response, value: String) {
    res.headers_mut()
        .append(header::SET_COOKIE, HeaderValue::from_str(&value).unwrap());
}

fn append_vary_cookie(res: &mut Response) {
    res.headers_mut()
        .append(header::VARY, HeaderValue::from_static("Cookie"));
}

/// `SessionMiddleware` set-cookie for a non-empty modified session:
/// `session=<signed>; path=/; Max-Age=604800; httponly; samesite=lax;
/// secure` (https_only=True in main.py → `secure` always).
fn session_set_value(key: &SessionKey, payload: &[u8]) -> String {
    format!(
        "session={}; path=/; Max-Age={}; httponly; samesite=lax; secure",
        auth::sign_session(key, payload, now_secs_i64() as u64),
        auth::SESSION_MAX_AGE,
    )
}

/// Starlette's clear-cookie emission: `name=null; path=/;
/// expires=Thu, 01 Jan 1970 00:00:00 GMT; <security_flags>`.
fn cookie_clear_value(name: &str) -> String {
    format!(
        "{name}=null; path=/; expires=Thu, 01 Jan 1970 00:00:00 GMT; httponly; samesite=lax; secure"
    )
}

/// The `bookq_oauth` tx cookie — same signer/flags as `session`, shorter
/// lifetime (the consent round-trip should not linger for a week).
fn oauth_tx_set_value(key: &SessionKey, payload: &[u8]) -> String {
    format!(
        "{OAUTH_COOKIE}={}; path=/; Max-Age={OAUTH_TX_MAX_AGE_S}; httponly; samesite=lax; secure",
        auth::sign_session(key, payload, now_secs_i64() as u64),
    )
}

/// `RedirectResponse(url="/?error=access_denied", status_code=303)` —
/// authlib's OAuthError path (bad/absent state, missing code, `error`
/// param, token-exchange failure all land here upstream). The tx cookie
/// is cleared so a rejected attempt can't be replayed.
fn access_denied() -> Response {
    access_denied_with(true)
}

/// `clear_tx=false` mirrors upstream's non-GET path: authlib rejects
/// before touching the session, so the pending tx survives and a GET
/// retry still completes.
fn access_denied_with(clear_tx: bool) -> Response {
    let mut res = redirect("/?error=access_denied", StatusCode::SEE_OTHER);
    if clear_tx {
        append_set_cookie(&mut res, cookie_clear_value(OAUTH_COOKIE));
    }
    append_vary_cookie(&mut res);
    res
}

// ── handlers ────────────────────────────────────────────────────────────────

/// `_native_login_params` → `Some` for `?client=native`, `Err` on the
/// three 400s, `Ok(None)` for a browser login.
#[derive(Debug)]
struct NativeParams {
    code_challenge: String,
    state: String,
    https_redirect: bool,
}

fn native_params(query: &HashMap<String, String>) -> Result<Option<NativeParams>, Response> {
    if query.get("client").map(String::as_str) != Some("native") {
        return Ok(None);
    }
    let challenge = query.get("code_challenge").cloned().unwrap_or_default();
    let method = query
        .get("code_challenge_method")
        .cloned()
        .unwrap_or_else(|| "S256".into());
    let client_state = query.get("state").cloned().unwrap_or_default();
    let https_redirect = match query.get("redirect_mode").map(String::as_str) {
        None => false,
        Some("https") => true,
        Some(_) => {
            return Err(state::detail(
                StatusCode::BAD_REQUEST,
                "invalid redirect_mode",
            ));
        }
    };
    if !(43..=128).contains(&challenge.chars().count()) {
        return Err(state::detail(
            StatusCode::BAD_REQUEST,
            "invalid code_challenge",
        ));
    }
    if method != "S256" {
        return Err(state::detail(
            StatusCode::BAD_REQUEST,
            "code_challenge_method must be S256",
        ));
    }
    if client_state.chars().count() > 256 {
        return Err(state::detail(StatusCode::BAD_REQUEST, "invalid state"));
    }
    Ok(Some(NativeParams {
        code_challenge: challenge,
        state: client_state,
        https_redirect,
    }))
}

/// Fetch-Metadata/Origin gate for the state-changing GETs `/auth/login`
/// and `/auth/logout` (#373): a cross-site initiation must neither write
/// the `bookq_oauth` tx cookie — a login-CSRF plants an attacker PKCE
/// `code_challenge` in the victim's browser — nor clear `session`
/// (forced logout). Only `Sec-Fetch-Site: same-origin`/`none` (or an
/// absent header — older WebKit, curl, native clients) passes; a present
/// `Origin` must name this host. The gate narrows, never widens: it does
/// not apply to `/auth/callback`, which Google reaches cross-site by
/// design.
pub fn same_site_initiation(headers: &HeaderMap) -> bool {
    if let Some(site) = headers.get("sec-fetch-site").and_then(|v| v.to_str().ok()) {
        if !site.eq_ignore_ascii_case("same-origin") && !site.eq_ignore_ascii_case("none") {
            return false;
        }
    }
    valid_origin(headers)
}

fn valid_origin(headers: &HeaderMap) -> bool {
    match (
        headers.get(header::ORIGIN).and_then(|v| v.to_str().ok()),
        headers.get(header::HOST).and_then(|v| v.to_str().ok()),
    ) {
        (Some(origin), Some(host)) => {
            match (uri_host(origin), uri_host(&format!("http://{host}"))) {
                (Some(o), Some(h)) => o.eq_ignore_ascii_case(&h),
                _ => false,
            }
        }
        (Some(_), None) => false,
        (None, _) => true,
    }
}

/// `/auth/login` variant of the initiation gate (#701). HTTPS App Links
/// native callbacks are safe to initiate cross-site because ownership of
/// the redirect target is verified by Android/Auth Tab and the app still
/// validates `state`; legacy custom-scheme native flows remain strict.
pub fn login_initiation_allowed(headers: &HeaderMap, query: &HashMap<String, String>) -> bool {
    let https_native = matches!(native_params(query), Ok(Some(n)) if n.https_redirect);
    if !https_native {
        return same_site_initiation(headers);
    }
    if !valid_origin(headers) {
        return false;
    }
    // `redirect_mode=https` is a new protocol, so it deliberately does not
    // inherit the legacy metadataless escape hatch. Require the complete
    // top-level-navigation tuple: without it a malicious page could use
    // background requests to consume the victim IP's login budget, and a
    // bogus/unknown Fetch-Site value must fail closed (#701 review).
    let site_ok = headers
        .get("sec-fetch-site")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|site| {
            site.eq_ignore_ascii_case("same-origin")
                || site.eq_ignore_ascii_case("none")
                || site.eq_ignore_ascii_case("cross-site")
                || site.eq_ignore_ascii_case("same-site")
        });
    let top_level_navigation = headers
        .get("sec-fetch-mode")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.eq_ignore_ascii_case("navigate"))
        && headers
            .get("sec-fetch-dest")
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.eq_ignore_ascii_case("document"));
    site_ok && top_level_navigation
}

/// Whether this login initiation negotiated the HTTPS App Links callback.
pub fn https_native_requested(query: &HashMap<String, String>) -> bool {
    query.get("client").map(String::as_str) == Some("native")
        && query.get("redirect_mode").map(String::as_str) == Some("https")
}

/// Bare host of an absolute URI or `//authority` reference — `Uri::host`
/// already strips `:port` and IPv6 brackets. Unparseable → `None`
/// (`Origin: null` included → fail closed).
fn uri_host(s: &str) -> Option<String> {
    s.parse::<axum::http::Uri>()
        .ok()
        .and_then(|u| u.host().map(str::to_owned))
}

/// `GET /auth/login` — validate native params (400s first), then 302 to
/// Google's consent screen with the tx state in `bookq_oauth`.
pub fn login(flow: &AuthFlow, query: &HashMap<String, String>, client_ip: &str) -> Response {
    // #559: unlimited `bookq_oauth` issuance was part of AUTH-01 — cap
    // initiations per client IP (generous: legit logins never reach it).
    if let Some(retry) = flow.rate.login_hit(client_ip) {
        let mut res = state::detail(StatusCode::TOO_MANY_REQUESTS, "too many login attempts");
        if let Ok(v) = HeaderValue::from_str(&retry.to_string()) {
            res.headers_mut().insert(header::RETRY_AFTER, v);
        }
        return res;
    }
    let native = match native_params(query) {
        Ok(n) => n,
        Err(resp) => return resp,
    };
    let oauth_state = token_urlsafe(32);
    let tx = match &native {
        Some(n) if n.https_redirect => json!({
            "st": oauth_state,
            "n": {"cc": n.code_challenge, "s": n.state, "r": "https"},
        }),
        Some(n) => json!({
            "st": oauth_state,
            "n": {"cc": n.code_challenge, "s": n.state},
        }),
        None => json!({"st": oauth_state}),
    };
    let url = format!(
        "{AUTH_ENDPOINT}?response_type=code&client_id={}&redirect_uri={}&scope=openid+email+profile&state={}",
        quote_plus(&flow.client_id),
        quote_plus(if native.as_ref().is_some_and(|n| n.https_redirect) {
            &flow.native_redirect_uri
        } else {
            &flow.redirect_uri
        }),
        quote_plus(&oauth_state),
    );
    let mut res = redirect(&url, StatusCode::FOUND);
    append_set_cookie(
        &mut res,
        oauth_tx_set_value(
            &flow.session_key,
            serde_json::to_string(&tx).unwrap().as_bytes(),
        ),
    );
    append_vary_cookie(&mut res);
    res
}

pub const NATIVE_HTTPS_CALLBACK_PATH: &str = "/auth/native-callback";
const OAUTH_CALLBACK_PATH: &str = "/auth/callback";

fn native_https_callback_uri(redirect_uri: &str) -> String {
    let base = redirect_uri
        .strip_suffix(OAUTH_CALLBACK_PATH)
        .unwrap_or(redirect_uri)
        .trim_end_matches('/');
    format!("{base}{NATIVE_HTTPS_CALLBACK_PATH}")
}

/// Canonical callback URL derived only from configured auth origins — never
/// from request Host/forwarded headers. A path prefix in the configured base
/// is preserved because `native_redirect_uri` already contains it.
pub fn native_https_callback_url(flow: &AuthFlow) -> String {
    native_https_callback_uri(&flow.native_redirect_uri)
}

fn native_redirect_location(flow: &AuthFlow, code: &str, native: &NativeParams) -> String {
    let encoded_code = quote_plus(code);
    let encoded_state = quote_plus(&native.state);
    if native.https_redirect {
        // Fragments never reach the HTTP server, so a failed interception
        // does not expose the one-time code in access logs (#701).
        let mut loc = format!(
            "{}#code={encoded_code}",
            native_https_callback_uri(&flow.native_redirect_uri)
        );
        if !native.state.is_empty() {
            loc.push_str(&format!("&state={encoded_state}"));
        }
        loc
    } else {
        // Legacy custom-scheme path retained for iOS and older Android builds.
        let mut loc = format!("bookq://auth?code={encoded_code}");
        if !native.state.is_empty() {
            loc.push_str(&format!("&state={encoded_state}"));
        }
        loc
    }
}

/// Fallback document for `/auth/native-callback`. In the successful path
/// Auth Tab/Android App Links intercepts the navigation before network;
/// code/state stay in the fragment and therefore never reach this handler.
pub fn native_callback_landing() -> Response {
    let html = r#"<!doctype html><html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>bookq ログイン</title></head><body><main style="max-width:32rem;margin:4rem auto;padding:0 1rem;font-family:system-ui,sans-serif"><h1>ログインを完了できませんでした</h1><p>bookq アプリに戻れませんでした。アプリを最新版に更新して、もう一度ログインしてください。</p></main></body></html>"#;
    let mut res = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "text/html; charset=utf-8")
        .body(Body::from(html))
        .unwrap();
    res.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    // The fallback page must stay inert even if service-worker/browser
    // fallback behavior changes: no script may read the credential-bearing
    // fragment and no subresource may leak it through constructed URLs.
    res.headers_mut().insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static(
            "default-src 'none'; script-src 'none'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'",
        ),
    );
    res
}

/// `GET /auth/callback` — verify the tx cookie binds `?state=`, exchange
/// the code, fetch userinfo, then either mint `session` (browser) or
/// hand the native app a one-time code (PKCE).
///
/// `session_lookup` is the caller's already-computed resolution —
/// `User`/`NoUser` means a session was present so `session.clear()`
/// semantics emit the null cookie (403 path).
pub async fn callback(
    flow: &AuthFlow,
    method: &Method,
    headers: &HeaderMap,
    query: &HashMap<String, String>,
    session_lookup: &SessionLookup,
) -> Response {
    // authlib only processes GET — every other method falls into its
    // form branch and answers access_denied *without* consuming the tx
    // cookie or the code. HEAD reaching this route must not mint a
    // session.
    if *method != Method::GET {
        return access_denied_with(false);
    }
    // `error` param, missing `code`/`state`, or a tx mismatch all raise
    // OAuthError upstream → the same denial redirect.
    if query.contains_key("error") {
        return access_denied();
    }
    let (Some(code), Some(oauth_state)) = (query.get("code"), query.get("state")) else {
        return access_denied();
    };
    let tx = auth::cookie_value(headers, OAUTH_COOKIE)
        .and_then(|raw| {
            auth::unsign_session(&flow.session_key, &raw, OAUTH_TX_MAX_AGE_S, now_secs_i64())
        })
        .and_then(|payload| serde_json::from_slice::<Value>(&payload).ok());
    let tx_valid = tx
        .as_ref()
        .and_then(|t| t.get("st"))
        .and_then(Value::as_str)
        == Some(oauth_state.as_str());
    if !tx_valid {
        // #559 telemetry: forged/expired/replayed tx cookies are an
        // auth anomaly — previously invisible in logs.
        tracing::warn!(
            client_ip = %client_ip(headers),
            reason = "oauth_tx_mismatch",
            "auth callback rejected"
        );
        return access_denied();
    }
    let native = tx
        .as_ref()
        .and_then(|t| t.get("n"))
        .filter(|n| n.is_object())
        .map(|n| NativeParams {
            code_challenge: n
                .get("cc")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string(),
            state: n
                .get("s")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string(),
            https_redirect: n.get("r").and_then(Value::as_str) == Some("https"),
        });

    let token_resp = flow
        .http
        .post(TOKEN_ENDPOINT)
        .form(&[
            ("client_id", flow.client_id.as_str()),
            ("client_secret", flow.client_secret.as_str()),
            ("code", code.as_str()),
            ("grant_type", "authorization_code"),
            (
                "redirect_uri",
                if native.as_ref().is_some_and(|n| n.https_redirect) {
                    flow.native_redirect_uri.as_str()
                } else {
                    flow.redirect_uri.as_str()
                },
            ),
        ])
        .send()
        .await;
    let access_token = match token_resp {
        Ok(r) if r.status().is_success() => r.json::<Value>().await.ok().and_then(|t| {
            t.get("access_token")
                .and_then(Value::as_str)
                .map(str::to_string)
        }),
        _ => None,
    };
    let Some(access_token) = access_token else {
        tracing::warn!(
            client_ip = %client_ip(headers),
            reason = "provider_token_exchange_failed",
            "auth callback rejected"
        );
        return access_denied();
    };
    let userinfo_resp = flow
        .http
        .get(USERINFO_ENDPOINT)
        .bearer_auth(&access_token)
        .send()
        .await;
    let userinfo = match userinfo_resp {
        Ok(r) if r.status().is_success() => r.json::<Value>().await.ok(),
        _ => None,
    };
    let Some(userinfo) = userinfo.filter(|u| u.is_object()) else {
        // authlib fills token["userinfo"] from verified claims; a
        // provider answer with no usable userinfo is upstream's 502.
        tracing::warn!(
            client_ip = %client_ip(headers),
            reason = "userinfo_failed",
            "auth callback rejected"
        );
        let mut res = state::detail(StatusCode::BAD_GATEWAY, "Auth provider error: no userinfo");
        append_set_cookie(&mut res, cookie_clear_value(OAUTH_COOKIE));
        append_vary_cookie(&mut res);
        return res;
    };

    let email = userinfo
        .get("email")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_lowercase();
    // Membership is DB-authoritative. Check the store (not the second-older
    // directory cache) so an operator's `users add` works on the first login.
    let users = flow.users.clone();
    let email_for_check = email.clone();
    let membership = tokio::task::spawn_blocking(move || users.is_active(&email_for_check)).await;
    // Fail closed on lookup errors, but keep the cause distinct from a
    // genuine non-member denial — #559 telemetry exists to spot probing,
    // and a store outage must not read like one.
    let (active, lookup_error) = match membership {
        Ok(Ok(v)) => (v, None),
        Ok(Err(e)) => (false, Some(e.to_string())),
        Err(e) => (false, Some(e.to_string())),
    };
    if !active {
        // #559 telemetry: membership denials were invisible — the exact
        // signal needed to spot credential-stuffing against real
        // Google accounts.
        if let Some(err) = &lookup_error {
            tracing::warn!(
                client_ip = %client_ip(headers),
                email = %email,
                error = %err,
                reason = "membership_check_failed",
                "auth callback rejected"
            );
        } else {
            tracing::warn!(
                client_ip = %client_ip(headers),
                email = %email,
                reason = "email_not_allowed",
                "auth callback rejected"
            );
        }
        // `session.clear()` → the null cookie only when a session was
        // actually present (initial_session_was_empty == False).
        let mut res = state::detail(StatusCode::FORBIDDEN, "Email not allowed");
        if matches!(
            session_lookup,
            SessionLookup::User(_) | SessionLookup::NoUser
        ) {
            append_set_cookie(&mut res, cookie_clear_value("session"));
        }
        append_set_cookie(&mut res, cookie_clear_value(OAUTH_COOKIE));
        append_vary_cookie(&mut res);
        return res;
    }
    // The browser redirects to `/` immediately after this; refresh before
    // minting the session so the new member does not see the login page.
    let directory = flow.directory.clone();
    let _ = tokio::task::spawn_blocking(move || directory.refresh()).await;

    let principal = Principal {
        email: email.clone(),
        // `.get(key, default)` parity: missing → default, null → null.
        name: userinfo
            .get("name")
            .cloned()
            .unwrap_or(Value::String(email.clone())),
        picture: userinfo
            .get("picture")
            .cloned()
            .unwrap_or(Value::String(String::new())),
    };

    if let Some(n) = native {
        let code = flow.issue_code(principal, &n.code_challenge);
        let loc = native_redirect_location(&flow, &code, &n);
        let mut res = redirect(&loc, StatusCode::SEE_OTHER);
        append_set_cookie(&mut res, cookie_clear_value(OAUTH_COOKIE));
        append_vary_cookie(&mut res);
        return res;
    }

    let payload = json!({"user": {
        "email": principal.email,
        "name": principal.name,
        "picture": principal.picture,
    }});
    let mut res = redirect("/", StatusCode::SEE_OTHER);
    append_set_cookie(
        &mut res,
        session_set_value(
            &flow.session_key,
            serde_json::to_string(&payload).unwrap().as_bytes(),
        ),
    );
    append_set_cookie(&mut res, cookie_clear_value(OAUTH_COOKIE));
    append_vary_cookie(&mut res);
    res
}

/// `GET /auth/logout` — `session.clear()` + 303 `/`. The null cookie is
/// emitted only when a session existed (starlette's
/// `initial_session_was_empty` rule); `bookq_oauth` clears too since a
/// session clear also wipes pending authorize data upstream.
pub fn logout(_flow: &AuthFlow, session_lookup: &SessionLookup) -> Response {
    let mut res = redirect("/", StatusCode::SEE_OTHER);
    if matches!(
        session_lookup,
        SessionLookup::User(_) | SessionLookup::NoUser
    ) {
        append_set_cookie(&mut res, cookie_clear_value("session"));
    }
    append_set_cookie(&mut res, cookie_clear_value(OAUTH_COOKIE));
    append_vary_cookie(&mut res);
    res
}

/// `POST /api/v1/auth/token` — public bootstrap; `exchange_token` +
/// `Cache-Control: no-store` on the JSONResponse.
pub fn token(flow: &AuthFlow, body_bytes: &[u8], client_ip: &str) -> Response {
    // #559: repeated failed exchanges are throttled per client IP —
    // legit traffic never produces 401s, so the budget can't
    // false-positive on normal app retries.
    if let Some(retry) = flow.rate.token_throttled(client_ip) {
        let mut res = state::detail(
            StatusCode::TOO_MANY_REQUESTS,
            "too many failed token exchanges",
        );
        if let Ok(v) = HeaderValue::from_str(&retry.to_string()) {
            res.headers_mut().insert(header::RETRY_AFTER, v);
        }
        return no_store(res);
    }
    let body: Value = match serde_json::from_slice(body_bytes) {
        Ok(v) => v,
        Err(_) => {
            return no_store(state::detail(StatusCode::BAD_REQUEST, "invalid JSON body"));
        }
    };
    let (status, payload) = flow.exchange(&body);
    if status == StatusCode::UNAUTHORIZED {
        // AUTH-01 telemetry: invalid code / invalid refresh / PKCE
        // failures were previously invisible — the `detail` string
        // distinguishes which check rejected the attempt.
        flow.rate.token_fail(client_ip);
        // NB: keep `Value::as_str` out of the macro args — inside
        // tracing! `Value` resolves to `tracing::field::Value`.
        let grant = body.get("grant_type").and_then(Value::as_str).unwrap_or("");
        let detail = payload.get("detail").and_then(Value::as_str).unwrap_or("");
        tracing::warn!(
            client_ip = %client_ip,
            grant = %grant,
            detail = %detail,
            "auth token exchange rejected"
        );
    }
    let res = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(serde_json::to_string(&payload).unwrap()))
        .unwrap();
    no_store(res)
}

fn no_store(mut res: Response) -> Response {
    res.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    res
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::users::Role;

    fn flow() -> AuthFlow {
        let key = auth::session_key("test-secret").unwrap();
        let dir = std::env::temp_dir().join(format!(
            "bookq-oauth-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let users = Arc::new(UserStore::new(&dir));
        users.add("a@example.com", Role::Member, "t", "").unwrap();
        let directory = Arc::new(UserDirectory::new(users.clone()));
        AuthFlow {
            http: reqwest::Client::new(),
            client_id: "cid".into(),
            client_secret: "csec".into(),
            redirect_uri: "https://bookq.example/auth/callback".into(),
            native_redirect_uri: "https://bookq-auth.example/auth/callback".into(),
            session_key: key,
            secret_key: "test-secret".into(),
            users,
            directory,
            codes: Mutex::new(HashMap::new()),
            refresh: RefreshTokens::new(&dir, "test-secret"),
            rate: AuthRateLimit::new(),
        }
    }

    fn v64() -> String {
        "v".repeat(64)
    }

    #[test]
    fn token_urlsafe_shape() {
        let t = token_urlsafe(32);
        assert_eq!(t.len(), 43); // 32 bytes → 43 chars no-pad
        assert!(t
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'));
        assert_ne!(token_urlsafe(32), token_urlsafe(32));
    }

    #[test]
    fn quote_plus_matches_python() {
        assert_eq!(quote_plus("a b"), "a+b");
        assert_eq!(quote_plus("x&y=z"), "x%26y%3Dz");
        assert_eq!(quote_plus("_.-~"), "_.-~");
        // UTF-8 bytes encode per byte, uppercase hex.
        assert_eq!(quote_plus("あ"), "%E3%81%82");
    }

    #[test]
    fn code_exchange_roundtrip_and_one_time() {
        let f = flow();
        let code = f.issue_code(
            Principal {
                email: "a@example.com".into(),
                name: json!("A"),
                picture: json!(""),
            },
            &s256(&v64()),
        );
        let body = json!({
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": v64(),
        });
        let (status, pair) = f.exchange(&body);
        assert_eq!(status, StatusCode::OK);
        assert_eq!(pair["token_type"], "Bearer");
        assert_eq!(pair["expires_in"], 3600);
        assert!(pair["access_token"].as_str().unwrap().len() > 50);
        // replay → consumed
        let (status, _) = f.exchange(&body);
        assert_eq!(status, StatusCode::UNAUTHORIZED);
    }

    #[test]
    fn wrong_verifier_consumes_code() {
        let f = flow();
        let code = f.issue_code(
            Principal {
                email: "a@example.com".into(),
                name: json!("A"),
                picture: json!(""),
            },
            &s256("right"),
        );
        let bad = json!({
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": "wrong",
        });
        assert_eq!(f.exchange(&bad).0, StatusCode::UNAUTHORIZED);
        let good = json!({
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": "right",
        });
        assert_eq!(f.exchange(&good).0, StatusCode::UNAUTHORIZED);
    }

    #[test]
    fn refresh_rotation_kills_old_token() {
        let f = flow();
        let code = f.issue_code(
            Principal {
                email: "a@example.com".into(),
                name: json!("A"),
                picture: json!(""),
            },
            &s256(&v64()),
        );
        let first = json!({
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": v64(),
        });
        let (_, pair) = f.exchange(&first);
        let rt = pair["refresh_token"].as_str().unwrap().to_string();
        let second = json!({"grant_type": "refresh_token", "refresh_token": rt});
        let (status, pair2) = f.exchange(&second);
        assert_eq!(status, StatusCode::OK);
        assert_ne!(pair2["refresh_token"].as_str().unwrap(), rt);
        // replayed old token dies
        assert_eq!(f.exchange(&second).0, StatusCode::UNAUTHORIZED);

        // One that could not be replaced does not.
        let third = json!({"grant_type": "refresh_token", "refresh_token": pair2["refresh_token"]});
        f.refresh.refuse_new(true);
        assert_eq!(f.exchange(&third).0, StatusCode::SERVICE_UNAVAILABLE);
        f.refresh.refuse_new(false);
        assert_eq!(f.exchange(&third).0, StatusCode::OK);
        assert_eq!(f.exchange(&third).0, StatusCode::UNAUTHORIZED);
    }

    #[test]
    fn a_member_put_out_is_signed_out_for_good() {
        let f = flow();
        let code = || {
            let principal = Principal {
                email: "a@example.com".into(),
                name: json!("A"),
                picture: json!(""),
            };
            let code = f.issue_code(principal, &s256(&v64()));
            json!({"grant_type": "authorization_code", "code": code, "code_verifier": v64()})
        };
        let refresh = |pair: &Value| json!({"grant_type": "refresh_token", "refresh_token": pair["refresh_token"]});
        let (_, phone) = f.exchange(&code());
        let (_, tablet) = f.exchange(&code());
        let unused = code();

        // Not to know is no reason to sign anyone out.
        f.users.unreadable_for_test(true);
        assert_eq!(
            f.exchange(&refresh(&phone)).0,
            StatusCode::SERVICE_UNAVAILABLE
        );
        f.users.unreadable_for_test(false);
        let (status, phone) = f.exchange(&refresh(&phone));
        assert_eq!(status, StatusCode::OK);

        f.users.disable("a@example.com").unwrap();
        assert_eq!(f.exchange(&refresh(&phone)).0, StatusCode::UNAUTHORIZED);
        assert_eq!(f.exchange(&unused).0, StatusCode::UNAUTHORIZED);
        // Not even after being let in again, on no device.
        f.users.add("a@example.com", Role::Member, "t", "").unwrap();
        for pair in [&phone, &tablet] {
            assert_eq!(f.exchange(&refresh(pair)).0, StatusCode::UNAUTHORIZED);
        }
        assert_eq!(f.exchange(&code()).0, StatusCode::OK);
    }

    #[test]
    fn grant_and_field_validation() {
        let f = flow();
        assert_eq!(
            f.exchange(&json!("not an object")).0,
            StatusCode::BAD_REQUEST
        );
        assert_eq!(
            f.exchange(&json!({"grant_type": "bogus"})).0,
            StatusCode::BAD_REQUEST
        );
        assert_eq!(
            f.exchange(&json!({"grant_type": "authorization_code", "code": "x"}))
                .0,
            StatusCode::BAD_REQUEST
        );
        assert_eq!(
            f.exchange(&json!({"grant_type": "refresh_token"})).0,
            StatusCode::BAD_REQUEST
        );
        // expired code → 401
        let code = f.issue_code(
            Principal {
                email: "a@example.com".into(),
                name: json!("A"),
                picture: json!(""),
            },
            &s256(&v64()),
        );
        f.codes.lock().unwrap().get_mut(&code).unwrap().exp = 0.0;
        assert_eq!(
            f.exchange(&json!({
                "grant_type": "authorization_code",
                "code": code,
                "code_verifier": v64(),
            }))
            .0,
            StatusCode::UNAUTHORIZED
        );
    }

    #[test]
    fn minted_access_passes_bearer_validation() {
        let token = mint_access(
            "test-secret",
            &Principal {
                email: "a@example.com".into(),
                name: json!("A"),
                picture: json!(""),
            },
        );
        let members = UserDirectory::test_with(&[("a@example.com", crate::users::Role::Member)]);
        let id = auth::validate_bearer(&token, "test-secret", &members).unwrap();
        assert_eq!(id.email, "a@example.com");
    }

    #[test]
    fn native_params_validation_matrix() {
        let base: HashMap<String, String> = [
            ("client".into(), "native".into()),
            ("code_challenge".into(), "c".repeat(50)),
        ]
        .into_iter()
        .collect();
        assert!(native_params(&base).unwrap().is_some());
        // not native → None
        assert!(native_params(&HashMap::new()).unwrap().is_none());
        // short challenge → 400
        let mut q = base.clone();
        q.insert("code_challenge".into(), "c".repeat(42));
        assert!(native_params(&q).unwrap_err().status() == StatusCode::BAD_REQUEST);
        // plain method → 400
        let mut q = base.clone();
        q.insert("code_challenge_method".into(), "plain".into());
        let resp = native_params(&q).unwrap_err();
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        // oversized state → 400
        let mut q = base.clone();
        q.insert("state".into(), "s".repeat(257));
        assert!(native_params(&q).unwrap_err().status() == StatusCode::BAD_REQUEST);
        // #701: exactly `redirect_mode=https` opts into the App Links
        // callback; empty/unknown values are 400 rather than legacy mode.
        let mut q = base.clone();
        q.insert("redirect_mode".into(), "https".into());
        assert!(native_params(&q).unwrap().unwrap().https_redirect);
        for bad in ["", "true", "https ", "custom"] {
            let mut q = base.clone();
            q.insert("redirect_mode".into(), bad.into());
            assert_eq!(
                native_params(&q).unwrap_err().status(),
                StatusCode::BAD_REQUEST,
                "{bad:?}"
            );
        }
    }

    fn https_native_query() -> HashMap<String, String> {
        [
            ("client".into(), "native".into()),
            ("code_challenge".into(), "c".repeat(43)),
            ("code_challenge_method".into(), "S256".into()),
            ("state".into(), "client-state".into()),
            ("redirect_mode".into(), "https".into()),
        ]
        .into_iter()
        .collect()
    }

    fn header_map(pairs: &[(&'static str, &'static str)]) -> HeaderMap {
        let mut m = HeaderMap::new();
        for &(k, v) in pairs {
            m.insert(
                header::HeaderName::from_static(k),
                header::HeaderValue::from_static(v),
            );
        }
        m
    }

    /// #701: the HTTPS App Links mode may be initiated cross-site, but
    /// only with the complete browser top-level-navigation metadata tuple;
    /// the legacy metadataless escape hatch does not apply to the new mode.
    #[test]
    fn login_initiation_https_mode_requires_navigation_metadata() {
        let q = https_native_query();
        for site in ["cross-site", "same-site", "same-origin", "none"] {
            let h = header_map(&[
                ("sec-fetch-site", site),
                ("sec-fetch-mode", "navigate"),
                ("sec-fetch-dest", "document"),
            ]);
            assert!(login_initiation_allowed(&h, &q), "{site}");
        }
        for pairs in [
            &[][..],
            &[("sec-fetch-site", "cross-site")][..],
            &[
                ("sec-fetch-site", "cross-site"),
                ("sec-fetch-mode", "navigate"),
            ][..],
            &[
                ("sec-fetch-site", "cross-site"),
                ("sec-fetch-mode", "navigate"),
                ("sec-fetch-dest", "image"),
            ][..],
            &[
                ("sec-fetch-site", "bogus"),
                ("sec-fetch-mode", "navigate"),
                ("sec-fetch-dest", "document"),
            ][..],
        ] {
            assert!(
                !login_initiation_allowed(&header_map(pairs), &q),
                "{pairs:?}"
            );
        }
        // Legacy custom-scheme native login remains strict even with the
        // navigation tuple present.
        let mut legacy = q.clone();
        legacy.remove("redirect_mode");
        let navigation = header_map(&[
            ("sec-fetch-site", "cross-site"),
            ("sec-fetch-mode", "navigate"),
            ("sec-fetch-dest", "document"),
        ]);
        assert!(!login_initiation_allowed(&navigation, &legacy));
        // Origin mismatch still fails closed for the new mode.
        let evil_origin = header_map(&[
            ("sec-fetch-site", "cross-site"),
            ("sec-fetch-mode", "navigate"),
            ("sec-fetch-dest", "document"),
            ("origin", "https://evil.example"),
            ("host", "bookq.example"),
        ]);
        assert!(!login_initiation_allowed(&evil_origin, &q));
    }

    #[test]
    fn native_https_login_tx_carries_redirect_mode() {
        let f = flow();
        let res = login(&f, &https_native_query(), "1.1.1.1");
        assert_eq!(res.status(), StatusCode::FOUND);
        let cookie = res
            .headers()
            .get(header::SET_COOKIE)
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();
        let raw = cookie["bookq_oauth=".len()..].split(';').next().unwrap();
        let payload = auth::unsign_session(&f.session_key, raw, OAUTH_TX_MAX_AGE_S, now_secs_i64())
            .expect("tx cookie verifies");
        let tx: Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(tx["n"]["r"].as_str(), Some("https"));
        assert_eq!(tx["n"]["s"].as_str(), Some("client-state"));
    }

    #[test]
    fn native_https_login_authorize_url_uses_native_redirect_uri() {
        let f = flow();
        let res = login(&f, &https_native_query(), "1.1.1.1");
        assert_eq!(res.status(), StatusCode::FOUND);
        let loc = res
            .headers()
            .get(header::LOCATION)
            .unwrap()
            .to_str()
            .unwrap();
        assert!(
            loc.contains("redirect_uri=https%3A%2F%2Fbookq-auth.example%2Fauth%2Fcallback"),
            "{loc}"
        );
        assert!(!loc.contains("redirect_uri=https%3A%2F%2Fbookq.example%2Fauth%2Fcallback"));
    }

    #[test]
    fn legacy_native_login_authorize_url_keeps_base_redirect_uri() {
        let f = flow();
        let mut q = https_native_query();
        q.remove("redirect_mode");
        let res = login(&f, &q, "1.1.1.1");
        let loc = res
            .headers()
            .get(header::LOCATION)
            .unwrap()
            .to_str()
            .unwrap();
        assert!(
            loc.contains("redirect_uri=https%3A%2F%2Fbookq.example%2Fauth%2Fcallback"),
            "{loc}"
        );
    }

    #[test]
    fn native_https_callback_url_uses_native_auth_host() {
        let f = flow();
        assert_eq!(
            native_https_callback_url(&f),
            "https://bookq-auth.example/auth/native-callback"
        );
    }

    #[test]
    fn valid_https_base_requires_https_host_and_no_query() {
        assert!(valid_https_base("https://bookq-auth.example"));
        assert!(valid_https_base("https://bookq-auth.example/base"));
        assert!(!valid_https_base("http://bookq-auth.example"));
        assert!(!valid_https_base("https://bookq-auth.example?x=1"));
        assert!(!valid_https_base("not a uri"));
    }

    #[test]
    fn native_redirect_location_https_uses_native_auth_host() {
        let f = flow();
        let n = NativeParams {
            code_challenge: "c".into(),
            state: "s".into(),
            https_redirect: true,
        };
        assert!(native_redirect_location(&f, "code", &n)
            .starts_with("https://bookq-auth.example/auth/native-callback#"));
    }

    #[test]
    fn native_redirect_location_https_uses_fragment_and_preserves_prefix() {
        let mut f = flow();
        f.redirect_uri = "https://bookq.example/sub/auth/callback".into();
        f.native_redirect_uri = f.redirect_uri.clone();
        let n = NativeParams {
            code_challenge: "c".into(),
            state: "s t".into(),
            https_redirect: true,
        };
        let loc = native_redirect_location(&f, "co de", &n);
        assert_eq!(
            loc,
            "https://bookq.example/sub/auth/native-callback#code=co+de&state=s+t"
        );
        assert!(
            !loc.contains('?'),
            "credentials must not enter the query/logs"
        );

        let legacy = NativeParams {
            https_redirect: false,
            ..n
        };
        assert_eq!(
            native_redirect_location(&f, "co de", &legacy),
            "bookq://auth?code=co+de&state=s+t"
        );
    }

    #[test]
    fn native_callback_landing_is_inert_and_uncached() {
        let res = native_callback_landing();
        assert_eq!(res.status(), StatusCode::OK);
        assert_eq!(res.headers()[header::CACHE_CONTROL], "no-store");
        let csp = res.headers()[header::CONTENT_SECURITY_POLICY]
            .to_str()
            .unwrap();
        assert!(csp.contains("default-src 'none'"));
        assert!(csp.contains("script-src 'none'"));
    }

    /// #373: `same_site_initiation` — the CSRF gate on the state-changing
    /// GETs. Absent fetch metadata passes (older WebKit, curl, native
    /// clients); explicit cross-site/same-site and any value outside the
    /// spec pair fails; a present `Origin` must name this host.
    #[test]
    fn same_site_initiation_matrix() {
        fn h(pairs: &[(&'static str, &'static str)]) -> HeaderMap {
            let mut m = HeaderMap::new();
            for &(k, v) in pairs {
                m.insert(
                    header::HeaderName::from_static(k),
                    header::HeaderValue::from_static(v),
                );
            }
            m
        }
        assert!(same_site_initiation(&h(&[])));
        for site in ["same-origin", "none"] {
            assert!(
                same_site_initiation(&h(&[("sec-fetch-site", site)])),
                "{site}"
            );
        }
        for site in ["cross-site", "same-site", "bogus"] {
            assert!(
                !same_site_initiation(&h(&[("sec-fetch-site", site)])),
                "{site}"
            );
        }
        // Origin names this host → pass, port differences ignored.
        assert!(same_site_initiation(&h(&[
            ("origin", "https://bookq.example"),
            ("host", "bookq.example:443"),
        ])));
        for pairs in [
            [
                ("origin", "https://evil.example"),
                ("host", "bookq.example"),
            ],
            [
                ("origin", "https://sub.bookq.example"),
                ("host", "bookq.example"),
            ],
            [("origin", "null"), ("host", "bookq.example")],
        ] {
            assert!(!same_site_initiation(&h(&pairs)), "{pairs:?}");
        }
        // Origin with no Host fails closed.
        assert!(!same_site_initiation(&h(&[(
            "origin",
            "https://bookq.example"
        )])));
        // Fetch-site fires even when Origin matches.
        assert!(!same_site_initiation(&h(&[
            ("sec-fetch-site", "cross-site"),
            ("origin", "https://bookq.example"),
            ("host", "bookq.example"),
        ])));
    }

    #[test]
    fn login_redirects_and_sets_tx_cookie() {
        let f = flow();
        let res = login(&f, &HashMap::new(), "1.1.1.1");
        assert_eq!(res.status(), StatusCode::FOUND);
        let loc = res
            .headers()
            .get(header::LOCATION)
            .unwrap()
            .to_str()
            .unwrap();
        assert!(loc.starts_with(AUTH_ENDPOINT));
        assert!(loc.contains("redirect_uri=https%3A%2F%2Fbookq.example%2Fauth%2Fcallback"));
        assert!(loc.contains("scope=openid+email+profile"));
        let cookie = res
            .headers()
            .get(header::SET_COOKIE)
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();
        assert!(cookie.starts_with("bookq_oauth="));
        assert!(cookie.contains("Max-Age=600"));
        // the tx state must round-trip through unsign_session
        let raw = cookie["bookq_oauth=".len()..].split(';').next().unwrap();
        let payload = auth::unsign_session(&f.session_key, raw, OAUTH_TX_MAX_AGE_S, now_secs_i64())
            .expect("tx cookie verifies");
        let tx: Value = serde_json::from_slice(&payload).unwrap();
        let st = tx["st"].as_str().unwrap();
        assert!(loc.contains(&format!("state={st}")));
    }

    #[test]
    fn session_cookie_mint_verifies() {
        let f = flow();
        let payload = br#"{"user":{"email":"a@example.com","name":"A","picture":""}}"#;
        let val = session_set_value(&f.session_key, payload);
        let raw = val["session=".len()..].split(';').next().unwrap();
        let back = auth::unsign_session(&f.session_key, raw, auth::SESSION_MAX_AGE, now_secs_i64())
            .expect("verifies");
        assert_eq!(&back[..], payload);
        assert!(val.contains("httponly; samesite=lax; secure"));
    }

    #[test]
    fn logout_clears_only_when_session_present() {
        let f = flow();
        let res = logout(&f, &SessionLookup::Absent);
        assert_eq!(res.status(), StatusCode::SEE_OTHER);
        let cookies: Vec<_> = res
            .headers()
            .get_all(header::SET_COOKIE)
            .iter()
            .map(|v| v.to_str().unwrap().to_string())
            .collect();
        assert_eq!(cookies.len(), 1); // bookq_oauth clear only
        assert!(cookies[0].starts_with("bookq_oauth=null"));

        let res = logout(&f, &SessionLookup::User(json!({"email": "a@example.com"})));
        let cookies: Vec<_> = res
            .headers()
            .get_all(header::SET_COOKIE)
            .iter()
            .map(|v| v.to_str().unwrap().to_string())
            .collect();
        assert_eq!(cookies.len(), 2);
        assert!(cookies[0].starts_with("session=null"));
    }

    #[test]
    fn token_endpoint_response_shape() {
        let f = flow();
        let res = token(&f, b"not json", "unknown");
        assert_eq!(res.status(), StatusCode::BAD_REQUEST);
        assert_eq!(
            res.headers().get(header::CACHE_CONTROL).unwrap(),
            "no-store"
        );
    }

    #[tokio::test]
    async fn callback_non_get_denies_without_touching_tx() {
        let f = flow();
        // A HEAD callback upstream is authlib's form branch: 303
        // access_denied, tx cookie survives, nothing is minted.
        let query = HashMap::from([
            ("code".to_string(), "any".to_string()),
            ("state".to_string(), "any".to_string()),
        ]);
        let res = callback(
            &f,
            &Method::HEAD,
            &HeaderMap::new(),
            &query,
            &SessionLookup::Absent,
        )
        .await;
        assert_eq!(res.status(), StatusCode::SEE_OTHER);
        assert_eq!(
            res.headers().get(header::LOCATION).unwrap(),
            "/?error=access_denied"
        );
        // No bookq_oauth clear — the in-flight GET flow stays retriable.
        assert!(res
            .headers()
            .get_all(header::SET_COOKIE)
            .iter()
            .next()
            .is_none());
    }

    /* ── #559 AUTH-01: per-IP auth throttling ── */

    #[test]
    fn rate_limit_token_failures_throttle_per_ip() {
        let f = flow();
        // AUTH_FAIL_MAX failures from one IP trip the throttle; a
        // different IP is unaffected (no NAT collateral).
        for _ in 0..AUTH_FAIL_MAX {
            f.rate.token_fail("1.2.3.4");
        }
        assert!(f.rate.token_throttled("1.2.3.4").is_some());
        assert!(f.rate.token_throttled("5.6.7.8").is_none());
    }

    #[test]
    fn rate_limit_token_window_resets() {
        let f = flow();
        for _ in 0..AUTH_FAIL_MAX {
            f.rate.token_fail("1.2.3.4");
        }
        assert!(f.rate.token_throttled("1.2.3.4").is_some());
        // Age the window past AUTH_FAIL_WINDOW_S — the budget refills.
        {
            let mut m = f.rate.fails.lock().unwrap();
            m.get_mut("1.2.3.4").unwrap().start -= AUTH_FAIL_WINDOW_S + 1.0;
        }
        assert!(f.rate.token_throttled("1.2.3.4").is_none());
    }

    #[test]
    fn rate_limit_login_cap_is_generous() {
        let f = flow();
        for _ in 0..AUTH_LOGIN_MAX {
            assert!(f.rate.login_hit("9.9.9.9").is_none());
        }
        let retry = f.rate.login_hit("9.9.9.9");
        assert!(retry.is_some());
        assert!(retry.unwrap() >= 1);
    }

    #[test]
    fn token_endpoint_throttles_after_failures() {
        let f = flow();
        let body = br#"{"grant_type":"refresh_token","refresh_token":"bogus"}"#;
        // AUTH_FAIL_MAX bogus refresh attempts → 401 each, then 429.
        for _ in 0..AUTH_FAIL_MAX {
            let res = token(&f, body, "6.6.6.6");
            assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
        }
        let res = token(&f, body, "6.6.6.6");
        assert_eq!(res.status(), StatusCode::TOO_MANY_REQUESTS);
        assert!(res.headers().contains_key(header::RETRY_AFTER));
        assert_eq!(
            res.headers().get(header::CACHE_CONTROL).unwrap(),
            "no-store"
        );
        // A different IP still gets a normal 401 — the throttle is
        // per-client, not global.
        let res = token(&f, body, "7.7.7.7");
        assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
    }

    #[test]
    fn token_endpoint_success_does_not_consume_budget() {
        let f = flow();
        // Malformed requests (no grant_type match → 400) must not
        // accrue failure budget — only 401s count.
        for _ in 0..(AUTH_FAIL_MAX * 2) {
            let res = token(&f, b"{}", "8.8.8.8");
            assert_eq!(res.status(), StatusCode::BAD_REQUEST);
        }
        assert!(f.rate.token_throttled("8.8.8.8").is_none());
    }

    #[test]
    fn rate_limit_map_hard_caps_at_max_ips() {
        let f = flow();
        // Fill the map to the cap with distinct IPs, then verify a new
        // IP is not tracked (fail-open for untracked keys keeps memory
        // bounded under a fresh-IP flood — #599 review).
        for i in 0..AUTH_RATE_MAX_IPS {
            f.rate.token_fail(&format!("10.0.{}.{}", i / 256, i % 256));
        }
        assert_eq!(f.rate.fails.lock().unwrap().len(), AUTH_RATE_MAX_IPS);
        f.rate.token_fail("203.0.113.99");
        assert!(!f.rate.fails.lock().unwrap().contains_key("203.0.113.99"));
        // A tracked IP still counts normally at the cap.
        f.rate.token_fail("10.0.0.0");
        assert!(f.rate.fails.lock().unwrap().contains_key("10.0.0.0"));
        // login_hit has the same cap on its own map.
        for i in 0..AUTH_RATE_MAX_IPS {
            assert!(f
                .rate
                .login_hit(&format!("10.1.{}.{}", i / 256, i % 256))
                .is_none());
        }
        assert!(f.rate.login_hit("203.0.113.98").is_none());
        assert!(!f.rate.logins.lock().unwrap().contains_key("203.0.113.98"));
    }
}
