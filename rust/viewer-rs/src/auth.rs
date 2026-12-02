//! Bearer JWT validation — the native-auth half of `app/auth.py`.
//!
//! `_user_from_bearer` mirrors: `Authorization: Bearer <jwt>` where the JWT
//! is HMAC-signed with SECRET_KEY (joserfc `OctKey` accepts HS256/384/512),
//! `exp` is required, `sub` becomes the email (lowercased), and the email
//! must be an active member of the user directory — an empty directory
//! rejects everyone (fail-closed, never fail-open).
//!
//! Auth order matches `user_from_connection`: the signed session cookie
//! wins over Bearer. The cookie is verified natively via
//! `unsign_session` (itsdangerous.TimestampSigner, HMAC-SHA1 over a
//! django-concat derived key) — an invalid, expired, or userless cookie
//! falls through to Bearer exactly as Python's empty-session does. A
//! signed cookie we cannot interpret (unparseable payload, user without
//! an email) delegates rather than guessing — Python would still return
//! that user, and the Bearer on the wire may belong to someone else.
//! Everything we cannot positively identify delegates upstream so the
//! Python side produces its own byte-exact 401.

use std::time::{SystemTime, UNIX_EPOCH};

use axum::http::{header, HeaderMap};
use base64::{
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
    Engine,
};
use hmac::{Hmac, Mac};
use serde_json::Value;
use sha1::Sha1;
use sha2::{Sha256, Sha384, Sha512};

use crate::guest::GuestStore;
use crate::users::UserDirectory;

/// BOOKQ_TEST_MODE mock user (`app/auth.py:61`).
pub const TEST_USER_EMAIL: &str = "test@example.com";

/// A positively identified caller — the email doubles as the user key.
pub struct Identity {
    pub email: String,
}

pub enum Caller {
    /// Serve natively under this identity.
    User(Identity),
    /// Guest-link identity (`bookq_guest` cookie) — resolves to the pair
    /// leader's email but is read-only: `guest_write_guard` rejects its
    /// writes and `/admin` before handlers run.
    Guest(Identity),
    /// Not positively identified — proxy so upstream applies its own
    /// cookie → Bearer → 401 chain.
    Delegate,
}

fn now_secs_f64() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn b64url(data: &str) -> Option<Vec<u8>> {
    // joserfc tolerates missing padding; strip '=' so both forms decode.
    URL_SAFE_NO_PAD.decode(data.trim_end_matches('=')).ok()
}

fn mac_verify(alg: &str, secret: &[u8], signing_input: &[u8], sig: &[u8]) -> bool {
    fn check<M: Mac>(mut m: M, input: &[u8], sig: &[u8]) -> bool {
        m.update(input);
        m.verify_slice(sig).is_ok()
    }
    match alg {
        "HS256" => check(
            <Hmac<Sha256> as Mac>::new_from_slice(secret).expect("hmac key"),
            signing_input,
            sig,
        ),
        "HS384" => check(
            <Hmac<Sha384> as Mac>::new_from_slice(secret).expect("hmac key"),
            signing_input,
            sig,
        ),
        "HS512" => check(
            <Hmac<Sha512> as Mac>::new_from_slice(secret).expect("hmac key"),
            signing_input,
            sig,
        ),
        _ => false,
    }
}

/// `JWTClaimsRegistry().validate(claims)` — exp/nbf/iat checks with
/// leeway 0, plus the explicit `exp` requirement `_user_from_bearer` adds.
/// Numeric-date claims must be numbers; a present `iat`/`nbf` may not be
/// in the future, `exp` must still hold (`now <= exp`).
fn claims_valid(claims: &serde_json::Map<String, Value>, now: f64) -> bool {
    fn num(v: &Value) -> Option<f64> {
        match v {
            Value::Number(n) => n.as_f64().filter(|f| f.is_finite()),
            _ => None,
        }
    }
    let exp = match claims.get("exp") {
        Some(v) => match num(v) {
            Some(t) => t,
            None => return false,
        },
        None => return false,
    };
    if now > exp {
        return false;
    }
    if let Some(v) = claims.get("nbf") {
        match num(v) {
            Some(t) if now >= t => {}
            _ => return false,
        }
    }
    if let Some(v) = claims.get("iat") {
        match num(v) {
            Some(t) if now >= t => {}
            _ => return false,
        }
    }
    true
}

/// The validated JWT claims object — shared by `validate_bearer` and the
/// WebSocket handshake's `bearer_user`.
fn bearer_claims(
    token: &str,
    secret: &str,
    directory: &UserDirectory,
) -> Option<serde_json::Map<String, Value>> {
    if secret.is_empty() {
        return None;
    }
    let mut it = token.splitn(4, '.');
    let (h, p, s) = (it.next()?, it.next()?, it.next()?);
    if it.next().is_some() || s.is_empty() {
        return None;
    }
    let header: Value = serde_json::from_slice(&b64url(h)?).ok()?;
    let alg = header.get("alg")?.as_str()?;
    let signing_input = format!("{h}.{p}");
    let sig = b64url(s)?;
    if !mac_verify(alg, secret.as_bytes(), signing_input.as_bytes(), &sig) {
        return None;
    }
    let claims: Value = serde_json::from_slice(&b64url(p)?).ok()?;
    let obj = claims.as_object()?.clone();
    if !claims_valid(&obj, now_secs_f64()) {
        return None;
    }
    let email = obj.get("sub")?.as_str()?.to_lowercase();
    if email.is_empty() || !directory.is_member(&email) {
        return None;
    }
    Some(obj)
}

/// `_user_from_bearer` on an already-extracted token.
pub fn validate_bearer(token: &str, secret: &str, directory: &UserDirectory) -> Option<Identity> {
    let claims = bearer_claims(token, secret, directory)?;
    Some(Identity {
        email: claims.get("sub")?.as_str()?.to_lowercase(),
    })
}

/// The `bookq_guest` cookie's owner email when the grant is valid —
/// `None` for absent/invalid/expired tokens. Membership is NOT checked
/// here; callers apply `directory.is_member` like every other path.
pub(crate) fn guest_email(headers: &HeaderMap, store: &GuestStore) -> Option<String> {
    let token = cookie_value(headers, "bookq_guest")?;
    let grant = store.resolve(&token)?;
    let email = grant.owner_email.trim().to_lowercase();
    (!email.is_empty()).then_some(email)
}

/// `guest_email` ∩ active membership — the single membership re-check
/// every guest-identity path shares (`resolve`, `resolve_ws_user`,
/// `index_caller`): a removed owner invalidates every outstanding grant.
pub(crate) fn guest_member(
    headers: &HeaderMap,
    store: &GuestStore,
    directory: &UserDirectory,
) -> Option<String> {
    let email = guest_email(headers, store)?;
    directory.is_member(&email).then_some(email)
}

/// Resolve the caller for a native handler. `test_mode` returns the mock
/// user; a verifiable `session` cookie identifies the caller natively
/// (Python prefers it over Bearer); `Bearer` validates locally; a valid
/// `bookq_guest` grant identifies the caller as `Caller::Guest`; anything
/// else delegates upstream. `session_key` is `None` when SECRET_KEY is
/// empty — the single fail-closed guard shared with the WS handshake.
pub fn resolve(
    headers: &HeaderMap,
    test_mode: bool,
    secret: &str,
    session_key: Option<&SessionKey>,
    directory: &UserDirectory,
    guest: &GuestStore,
) -> Caller {
    if test_mode {
        return Caller::User(Identity {
            email: TEST_USER_EMAIL.to_string(),
        });
    }
    // Session cookie wins over Bearer, matching `user_from_connection`.
    // NoUser falls through to Bearer exactly as Python's empty-session
    // does; a signed user we cannot interpret delegates — Python would
    // still return it as the caller, and the Bearer may be someone else.
    match session_lookup(headers, session_key) {
        SessionLookup::User(u) => {
            match u
                .get("email")
                .and_then(|e| e.as_str())
                .filter(|e| !e.is_empty())
            {
                // #373: the Bearer path re-checks active membership on
                // every request; the session cookie gets the same evaluation
                // so a removed member loses access now, not at cookie
                // expiry. A non-member session yields no identity — fall to
                // Bearer exactly like `NoUser`.
                Some(email) => {
                    let email = email.to_lowercase();
                    if directory.is_member(&email) {
                        return Caller::User(Identity { email });
                    }
                }
                None => return Caller::Delegate,
            }
        }
        SessionLookup::Corrupt => return Caller::Delegate,
        SessionLookup::Absent | SessionLookup::NoUser => {}
    }
    match bearer_token(headers).and_then(|t| validate_bearer(t, secret, directory)) {
        Some(id) => Caller::User(id),
        None => match guest_member(headers, guest, directory) {
            Some(email) => Caller::Guest(Identity { email }),
            _ => Caller::Delegate,
        },
    }
}

/// The `Bearer` token portion of `Authorization`, if well-formed —
/// `partition(" ")` semantics: the scheme ends at the first space.
pub(crate) fn bearer_token(headers: &HeaderMap) -> Option<&str> {
    let auth = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    let (scheme, token) = auth.split_once(' ').unwrap_or((auth, ""));
    if !scheme.eq_ignore_ascii_case("bearer") || token.trim().is_empty() {
        return None;
    }
    Some(token.trim())
}

// ── WebSocket handshake auth (reader_sync) ────────────────────────────────
//
// `SessionMiddleware` cookie verification — starlette signs
// `base64url(json) + "." + ts_b64` with itsdangerous.TimestampSigner:
// salt `itsdangerous.Signer`, key derivation `django-concat`
// (`SHA1(salt + b"signer" + secret)` is the HMAC-SHA1 key), signature
// `b64url(HMAC-SHA1(key, payload + "." + ts))`. main.py overrides the
// default 14-day max_age with `86400 * 7`.

pub const SESSION_MAX_AGE: i64 = 86400 * 7;

fn now_secs_i64() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// itsdangerous `derive_key` (`django-concat`): `SHA1(salt + b"signer" +
/// secret)` is the HMAC-SHA1 key. One SHA1, derived once at startup —
/// per-request verification only needs the HMAC itself.
fn derive_session_key(secret: &str) -> [u8; 20] {
    use sha1::Digest;
    let mut kd = Sha1::new();
    kd.update(b"itsdangerous.Signer");
    kd.update(b"signer");
    kd.update(secret.as_bytes());
    kd.finalize().into()
}

/// The session-cookie signing key, derived once from SECRET_KEY.
/// `session_key()` returns `None` on an empty secret — the single
/// fail-closed guard for both HTTP `resolve` and the WS handshake (an
/// empty key would let a forged cookie identify anyone; Python refuses
/// to start with an empty SECRET_KEY).
#[derive(Clone)]
pub struct SessionKey([u8; 20]);

pub fn session_key(secret: &str) -> Option<SessionKey> {
    if secret.is_empty() {
        None
    } else {
        Some(SessionKey(derive_session_key(secret)))
    }
}

/// `.env.example`'s shipped SECRET_KEY placeholder. It is public knowledge,
/// so a deploy that forgets to change it hands out forgeable session
/// cookies and Bearer JWTs for any active member (#632).
pub const SECRET_KEY_PLACEHOLDER: &str = "change-me-to-a-random-64-char-string";

/// What startup should do with SECRET_KEY (#632, OWASP A07/A02).
pub enum SecretKeyPosture {
    /// Unset — fail-closed today (auth surface 501s, authed routes 401);
    /// warn so the lockout is visible in logs.
    Missing,
    /// Non-empty but short — functional, weaker key material.
    Weak,
    /// The publicly known placeholder — must not boot.
    Public,
    /// Acceptable.
    Strong,
}

pub fn secret_key_posture(secret: &str) -> SecretKeyPosture {
    // Trim applies to the placeholder comparison and the length check:
    // callers use the raw value, so a whitespace-padded placeholder is
    // still the publicly known key — but a whitespace-only key is *not*
    // missing. It is a weak non-empty key: auth stays enabled
    // (session_key/bearer_claims see a non-empty secret), so it must warn
    // as Weak, not claim fail-closed — and length must be measured on the
    // trimmed value or a 40-space key would pass as "Strong".
    if secret.trim() == SECRET_KEY_PLACEHOLDER {
        SecretKeyPosture::Public
    } else if secret.is_empty() {
        SecretKeyPosture::Missing
    } else if secret.trim().len() < 32 {
        SecretKeyPosture::Weak
    } else {
        SecretKeyPosture::Strong
    }
}

/// The raw `session` cookie value — last wins, matching starlette's
/// `HTTPConnection.cookies` (a dict update across all Cookie headers,
/// left to right). First-wins would let `session=<valid>; session=<x>`
/// authenticate where Python sees the tampered value and falls to 401.
fn session_cookie_value(headers: &HeaderMap) -> Option<String> {
    cookie_value(headers, "session")
}

/// `<name>=<value>` lookup over all Cookie headers — last wins (see
/// `session_cookie_value`).
pub(crate) fn cookie_value(headers: &HeaderMap, name: &str) -> Option<String> {
    let mut last = None;
    for v in headers.get_all(header::COOKIE) {
        let Ok(v) = v.to_str() else { continue };
        for kv in v.split(';') {
            let kv = kv.trim();
            if let Some(rest) = kv.strip_prefix(name) {
                if let Some(rest) = rest.strip_prefix('=') {
                    last = Some(rest.trim_matches('"').to_string());
                }
            }
        }
    }
    last
}

/// `TimestampSigner(secret).sign(data)` — mint the cookie value starlette
/// emits: `b64std(payload) + "." + b64url(ts) + "." + b64url(sig)`. The
/// payload base64 is STANDARD (`b64encode`, padding kept) — `+`/`/`/`=`
/// all appear; ts is the big-endian integer with leading zero bytes
/// stripped (`int_to_bytes`); the signature is URL_SAFE_NO_PAD HMAC-SHA1
/// over `value + "." + ts`.
pub fn sign_session(key: &SessionKey, payload: &[u8], ts: u64) -> String {
    let value_b64 = STANDARD.encode(payload);
    let ts_bytes = ts.to_be_bytes();
    let start = ts_bytes.iter().position(|&b| b != 0).unwrap_or(7);
    let ts_b64 = URL_SAFE_NO_PAD.encode(&ts_bytes[start..]);
    let mut mac = <Hmac<Sha1> as Mac>::new_from_slice(&key.0).expect("hmac key");
    mac.update(value_b64.as_bytes());
    mac.update(b".");
    mac.update(ts_b64.as_bytes());
    let sig = URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes());
    format!("{value_b64}.{ts_b64}.{sig}")
}

/// `TimestampSigner(secret).unsign(data, max_age)` → the session payload
/// bytes (the `{"user": {...}}` JSON document). Future timestamps and ages
/// over max_age are rejected, matching itsdangerous.
pub fn unsign_session(key: &SessionKey, data: &str, max_age: i64, now: i64) -> Option<Vec<u8>> {
    let mut parts = data.rsplitn(3, '.');
    let sig_b64 = parts.next()?;
    let ts_b64 = parts.next()?;
    let value_b64 = parts.next()?;
    let mut mac = <Hmac<Sha1> as Mac>::new_from_slice(&key.0).expect("hmac key");
    mac.update(value_b64.as_bytes());
    mac.update(b".");
    mac.update(ts_b64.as_bytes());
    let sig = b64url(sig_b64)?;
    if mac.verify_slice(&sig).is_err() {
        return None;
    }
    let ts_b = b64url(ts_b64)?;
    if ts_b.len() > 8 {
        return None;
    }
    let mut ts: u64 = 0;
    for &b in &ts_b {
        ts = (ts << 8) | b as u64;
    }
    let age = now - ts as i64;
    if age > max_age || age < 0 {
        return None;
    }
    // starlette stores the payload as STANDARD base64 (`b64encode`) —
    // `+`/`/`/`=` all appear (e.g. a `>` in a name). itsdangerous's own
    // ts/sig parts are urlsafe. Accept either alphabet for the payload.
    STANDARD
        .decode(value_b64)
        .or_else(|_| URL_SAFE_NO_PAD.decode(value_b64))
        .ok()
}

/// What the request's `session` cookie resolves to — mirrors starlette's
/// middleware load + `session.get("user")`.
pub(crate) enum SessionLookup {
    /// No cookie, bad signature, or expired — `session={}` upstream →
    /// the Bearer path applies.
    Absent,
    /// Signed cookie whose payload isn't a session object — starlette's
    /// `json.loads` (or `.get` on a non-dict) raises on load; delegate
    /// so upstream produces its own error rather than guessing.
    Corrupt,
    /// Valid session without `user` (absent or null) — Python falls
    /// through to Bearer.
    NoUser,
    /// `session["user"]`, non-null — Python returns it as the caller.
    User(Value),
}

pub(crate) fn session_lookup(headers: &HeaderMap, key: Option<&SessionKey>) -> SessionLookup {
    let Some(key) = key else {
        return SessionLookup::Absent;
    };
    let Some(raw) = session_cookie_value(headers) else {
        return SessionLookup::Absent;
    };
    let Some(payload) = unsign_session(key, &raw, SESSION_MAX_AGE, now_secs_i64()) else {
        return SessionLookup::Absent;
    };
    match serde_json::from_slice::<Value>(&payload) {
        // Absent key and explicit null both read as
        // `session.get("user")` → None → the Bearer path upstream.
        Ok(session) if session.is_object() => match session.get("user") {
            Some(u) if !u.is_null() => SessionLookup::User(u.clone()),
            _ => SessionLookup::NoUser,
        },
        // Valid JSON that isn't a dict makes `.get` raise upstream;
        // unparseable payloads fail `json.loads` — either way Python
        // errors on load rather than falling to Bearer.
        Ok(_) | Err(_) => SessionLookup::Corrupt,
    }
}

/// `user_from_connection` for the WS handshake: TEST_MODE mock → signed
/// session cookie's `user` → Bearer (returning the py-shaped
/// {email,name,picture} dict — member names come from `name`).
/// `(user, is_guest)` — the guest flag lets the WS handler key grant
/// handling off the SAME resolution instead of running a second
/// `resolve()` chain.
pub fn resolve_ws_user(
    headers: &HeaderMap,
    test_mode: bool,
    secret: &str,
    session_key: Option<&SessionKey>,
    directory: &UserDirectory,
    guest: &GuestStore,
) -> Option<(Value, bool)> {
    if test_mode {
        let mut u = serde_json::Map::new();
        u.insert("email".into(), Value::String(TEST_USER_EMAIL.into()));
        u.insert("name".into(), Value::String("Test User".into()));
        u.insert("picture".into(), Value::String("".into()));
        return Some((Value::Object(u), false));
    }
    match session_lookup(headers, session_key) {
        SessionLookup::User(u) => {
            match u
                .get("email")
                .and_then(|e| e.as_str())
                .filter(|e| !e.is_empty())
            {
                // #373: same membership re-evaluation as `resolve` — a
                // removed member fails the handshake; the Bearer fallback
                // below still applies.
                Some(e) if !directory.is_member(&e.to_lowercase()) => {}
                // Any other non-null `user` is the caller upstream —
                // return it whole.
                _ => return Some((u, false)),
            }
        }
        // Signed but not a session object — starlette raises on load and
        // the handshake dies; fail closed.
        SessionLookup::Corrupt => return None,
        SessionLookup::Absent | SessionLookup::NoUser => {}
    }
    if let Some(claims) = bearer_token(headers).and_then(|t| bearer_claims(t, secret, directory)) {
        let email = claims.get("sub")?.as_str()?.to_lowercase();
        let mut u = serde_json::Map::new();
        u.insert("email".into(), Value::String(email.clone()));
        let name = claims.get("name").and_then(|v| v.as_str()).unwrap_or("");
        u.insert(
            "name".into(),
            Value::String(if name.is_empty() {
                email.clone()
            } else {
                name.to_string()
            }),
        );
        let picture = claims.get("picture").and_then(|v| v.as_str()).unwrap_or("");
        u.insert("picture".into(), Value::String(picture.to_string()));
        return Some((Value::Object(u), false));
    }
    // Guest-link fallback — the grant's owner email becomes the identity
    // (membership re-checked like every other path); the display name is
    // fixed so the leader sees "ゲスト" in presence/JOIN_REQUEST.
    if let Some(email) = guest_member(headers, guest, directory) {
        let mut u = serde_json::Map::new();
        u.insert("email".into(), Value::String(email));
        u.insert("name".into(), Value::String("ゲスト".into()));
        u.insert("picture".into(), Value::String("".into()));
        return Some((Value::Object(u), true));
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    use hmac::{Hmac, Mac};
    use sha2::Sha256;

    const SECRET: &str = "dev-not-a-secret";

    /// #632: the shipped placeholder is public knowledge and must never
    /// boot; empty fails closed (Missing), short keys only warn (Weak) so
    /// dev's `dev-not-a-secret` keeps working.
    #[test]
    fn secret_key_posture_flags_public_missing_and_weak() {
        assert!(matches!(
            secret_key_posture(SECRET_KEY_PLACEHOLDER),
            SecretKeyPosture::Public
        ));
        // Copy-paste whitespace around the placeholder is still the
        // publicly known value.
        assert!(matches!(
            secret_key_posture("  change-me-to-a-random-64-char-string \n"),
            SecretKeyPosture::Public
        ));
        assert!(matches!(secret_key_posture(""), SecretKeyPosture::Missing));
        // Whitespace-only is NOT missing — the raw value is non-empty, so
        // session_key()/bearer_claims() keep auth enabled with a weak key.
        assert!(matches!(secret_key_posture("   "), SecretKeyPosture::Weak));
        // Whitespace-only is weak at ANY length — raw len() would call a
        // 40-space key "Strong" while it is trivially guessable.
        assert!(matches!(
            secret_key_posture(&" ".repeat(40)),
            SecretKeyPosture::Weak
        ));
        assert!(matches!(secret_key_posture(SECRET), SecretKeyPosture::Weak));
        assert!(matches!(
            secret_key_posture("0123456789abcdef0123456789abcdef"),
            SecretKeyPosture::Strong
        ));
    }

    fn members(emails: &[&str]) -> UserDirectory {
        let entries: Vec<(&str, crate::users::Role)> = emails
            .iter()
            .map(|e| (*e, crate::users::Role::Member))
            .collect();
        UserDirectory::test_with(&entries)
    }

    fn allowlist() -> UserDirectory {
        members(&["a@example.com"])
    }

    fn mint(claims: &str, alg: &str, secret: &str) -> String {
        let h = URL_SAFE_NO_PAD.encode(format!("{{\"alg\":\"{alg}\",\"typ\":\"JWT\"}}"));
        let p = URL_SAFE_NO_PAD.encode(claims);
        let input = format!("{h}.{p}");
        let sig = match alg {
            "HS256" => {
                let mut m = <Hmac<Sha256> as Mac>::new_from_slice(secret.as_bytes()).unwrap();
                m.update(input.as_bytes());
                URL_SAFE_NO_PAD.encode(m.finalize().into_bytes())
            }
            "HS384" => {
                let mut m = <Hmac<Sha384> as Mac>::new_from_slice(secret.as_bytes()).unwrap();
                m.update(input.as_bytes());
                URL_SAFE_NO_PAD.encode(m.finalize().into_bytes())
            }
            "HS512" => {
                let mut m = <Hmac<Sha512> as Mac>::new_from_slice(secret.as_bytes()).unwrap();
                m.update(input.as_bytes());
                URL_SAFE_NO_PAD.encode(m.finalize().into_bytes())
            }
            _ => URL_SAFE_NO_PAD.encode(b"bogus".as_slice()),
        };
        format!("{input}.{sig}")
    }

    fn fresh(exp_delta: i64) -> String {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        mint(
            &format!(
                "{{\"sub\":\"A@Example.com\",\"iat\":{},\"exp\":{}}}",
                now - 10,
                now + exp_delta
            ),
            "HS256",
            SECRET,
        )
    }

    #[test]
    fn valid_bearer_resolves() {
        let id = validate_bearer(&fresh(3600), SECRET, &allowlist()).unwrap();
        assert_eq!(id.email, "a@example.com"); // sub lowercased
    }

    #[test]
    fn rejects_bad_signature_and_alg() {
        assert!(validate_bearer(&fresh(3600), "wrong-key", &allowlist()).is_none());
        assert!(validate_bearer(
            &mint(
                "{\"sub\":\"a@example.com\",\"exp\":9999999999}",
                "none",
                SECRET
            ),
            SECRET,
            &allowlist()
        )
        .is_none());
        assert!(validate_bearer(
            &mint(
                "{\"sub\":\"a@example.com\",\"exp\":9999999999}",
                "RS256",
                SECRET
            ),
            SECRET,
            &allowlist()
        )
        .is_none());
    }

    #[test]
    fn rejects_expired_missing_exp_and_future_iat() {
        assert!(validate_bearer(&fresh(-1), SECRET, &allowlist()).is_none());
        assert!(validate_bearer(
            &mint("{\"sub\":\"a@example.com\",\"iat\":1}", "HS256", SECRET),
            SECRET,
            &allowlist()
        )
        .is_none());
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        assert!(validate_bearer(
            &mint(
                &format!(
                    "{{\"sub\":\"a@example.com\",\"iat\":{},\"exp\":{}}}",
                    now + 999,
                    now + 3600
                ),
                "HS256",
                SECRET
            ),
            SECRET,
            &allowlist()
        )
        .is_none());
    }

    #[test]
    fn allowlist_is_fail_closed() {
        let empty = UserDirectory::empty();
        assert!(validate_bearer(&fresh(3600), SECRET, &empty).is_none());
        // sub casing is normalized before the membership check.
        let list = members(&["b@example.com"]);
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        let t = mint(
            &format!("{{\"sub\":\"c@example.com\",\"exp\":{}}}", now + 60),
            "HS256",
            SECRET,
        );
        assert!(validate_bearer(&t, SECRET, &list).is_none());
    }

    #[test]
    fn hs384_and_hs512_verify() {
        for alg in ["HS384", "HS512"] {
            let t = mint(
                "{\"sub\":\"a@example.com\",\"exp\":9999999999}",
                alg,
                SECRET,
            );
            assert!(validate_bearer(&t, SECRET, &allowlist()).is_some(), "{alg}");
        }
    }

    // ── resolve(): session-cookie callers ────────────────────────────────

    /// Mint a cookie the way starlette does — delegates to the prod
    /// `sign_session` so tests exercise the same code path the OAuth
    /// callback mints with.
    fn sign_session(secret: &str, payload: &[u8], ts: u64) -> String {
        super::sign_session(&session_key(secret).unwrap(), payload, ts)
    }

    fn headers_with(cookie: Option<&str>, auth: Option<&str>) -> HeaderMap {
        let mut h = HeaderMap::new();
        if let Some(c) = cookie {
            h.insert(header::COOKIE, header::HeaderValue::from_str(c).unwrap());
        }
        if let Some(a) = auth {
            h.insert(
                header::AUTHORIZATION,
                header::HeaderValue::from_str(a).unwrap(),
            );
        }
        h
    }

    fn now_ts() -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs()
    }

    fn bearer_for(sub: &str, exp_delta: i64) -> String {
        mint(
            &format!(
                "{{\"sub\":\"{sub}\",\"exp\":{}}}",
                now_ts() as i64 + exp_delta
            ),
            "HS256",
            SECRET,
        )
    }

    const USER_JSON: &str =
        "{\"user\":{\"email\":\"A@Example.com\",\"name\":\"Alice\",\"picture\":\"p\"}}";

    #[test]
    fn session_cookie_identifies_caller() {
        let cookie = sign_session(SECRET, USER_JSON.as_bytes(), now_ts());
        let h = headers_with(Some(&format!("session={cookie}")), None);
        match resolve(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &GuestStore::new(),
        ) {
            Caller::User(u) => assert_eq!(u.email, "a@example.com"), // lowercased
            Caller::Delegate => panic!("valid session delegated"),
            Caller::Guest(_) => panic!("session resolved as guest"),
        }
    }

    /// starlette writes STANDARD b64 — a `>`/`?`/`~` in the payload puts
    /// `+`/`/` into the value part, which urlsafe decode would reject.
    #[test]
    fn standard_b64_payload_resolves() {
        let payload = b"{\"user\":{\"email\":\"a@example.com\",\"name\":\">>~\"}}";
        let cookie = sign_session(SECRET, payload, now_ts());
        assert!(cookie.split('.').next().unwrap().contains('+'));
        let h = headers_with(Some(&format!("session={cookie}")), None);
        match resolve(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &GuestStore::new(),
        ) {
            Caller::User(u) => assert_eq!(u.email, "a@example.com"),
            Caller::Delegate => panic!("standard-b64 session delegated"),
            Caller::Guest(_) => panic!("session resolved as guest"),
        }
    }

    #[test]
    fn session_wins_over_bearer() {
        // Bearer identifies a DIFFERENT allowlisted user — the cookie
        // still wins, matching user_from_connection's session-first order.
        let list = members(&["a@example.com", "b@example.com"]);
        let cookie = sign_session(SECRET, USER_JSON.as_bytes(), now_ts());
        let h = headers_with(
            Some(&format!("session={cookie}")),
            Some(&format!("Bearer {}", bearer_for("b@example.com", 3600))),
        );
        match resolve(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &list,
            &GuestStore::new(),
        ) {
            Caller::User(u) => assert_eq!(u.email, "a@example.com"),
            Caller::Delegate => panic!("valid session delegated"),
            Caller::Guest(_) => panic!("session resolved as guest"),
        }
    }

    /// starlette's cookie dict is last-wins across `;` pairs and across
    /// Cookie headers — first-wins would authenticate a value Python
    /// rejects.
    #[test]
    fn duplicate_session_last_wins() {
        let good = sign_session(SECRET, USER_JSON.as_bytes(), now_ts());
        let forged = sign_session("wrong-secret", USER_JSON.as_bytes(), now_ts());
        // Forged second: Python sees the forgery → session={} → no bearer
        // → Delegate.
        let h = headers_with(Some(&format!("session={good}; session={forged}")), None);
        assert!(matches!(
            resolve(
                &h,
                false,
                SECRET,
                session_key(SECRET).as_ref(),
                &allowlist(),
                &GuestStore::new()
            ),
            Caller::Delegate
        ));
        // Forged first, across separate Cookie headers: the valid one wins.
        let mut h = HeaderMap::new();
        h.append(
            header::COOKIE,
            header::HeaderValue::from_str(&format!("session={forged}")).unwrap(),
        );
        h.append(
            header::COOKIE,
            header::HeaderValue::from_str(&format!("session={good}")).unwrap(),
        );
        match resolve(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &GuestStore::new(),
        ) {
            Caller::User(u) => assert_eq!(u.email, "a@example.com"),
            Caller::Delegate => panic!("last valid session lost"),
            Caller::Guest(_) => panic!("session resolved as guest"),
        }
    }

    /// Signed but uninterpretable (`user` present, no usable email) —
    /// Python returns it as the caller; delegate instead of falling to a
    /// Bearer that may belong to someone else.
    #[test]
    fn signed_uninterpretable_user_delegates() {
        let list = members(&["a@example.com", "b@example.com"]);
        for payload in [
            &b"{\"user\":{\"email\":null}}"[..],
            b"{\"user\":\"not-an-object\"}",
        ] {
            let cookie = sign_session(SECRET, payload, now_ts());
            let h = headers_with(
                Some(&format!("session={cookie}")),
                Some(&format!("Bearer {}", bearer_for("b@example.com", 3600))),
            );
            assert!(
                matches!(
                    resolve(
                        &h,
                        false,
                        SECRET,
                        session_key(SECRET).as_ref(),
                        &list,
                        &GuestStore::new()
                    ),
                    Caller::Delegate
                ),
                "payload {payload:?} fell through to bearer"
            );
        }
    }

    /// Signed but the payload isn't JSON — starlette raises on load;
    /// delegate rather than authenticate the Bearer.
    #[test]
    fn signed_corrupt_session_delegates() {
        let cookie = sign_session(SECRET, b"not json at all", now_ts());
        let h = headers_with(
            Some(&format!("session={cookie}")),
            Some(&format!("Bearer {}", bearer_for("a@example.com", 3600))),
        );
        assert!(matches!(
            resolve(
                &h,
                false,
                SECRET,
                session_key(SECRET).as_ref(),
                &allowlist(),
                &GuestStore::new()
            ),
            Caller::Delegate
        ));
    }

    #[test]
    fn invalid_session_falls_through_to_bearer() {
        // Tampered signature → Python sees session={} → Bearer applies.
        // A different allowlisted Bearer email proves the Bearer path ran.
        let list = members(&["a@example.com", "b@example.com"]);
        let bearer = bearer_for("b@example.com", 3600);
        let cookie = sign_session("wrong-secret", USER_JSON.as_bytes(), now_ts());
        let h = headers_with(
            Some(&format!("session={cookie}")),
            Some(&format!("Bearer {bearer}")),
        );
        match resolve(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &list,
            &GuestStore::new(),
        ) {
            Caller::User(u) => assert_eq!(u.email, "b@example.com"),
            Caller::Delegate => panic!("bearer after bad session delegated"),
            Caller::Guest(_) => panic!("bearer resolved as guest"),
        }
    }

    /// #373: the session cookie gets the Bearer path's per-request
    /// membership re-check — a removed user yields no identity.
    #[test]
    fn disallowed_session_user_falls_to_bearer() {
        const REMOVED_JSON: &str =
            "{\"user\":{\"email\":\"b@example.com\",\"name\":\"Bob\",\"picture\":\"\"}}";
        let cookie = sign_session(SECRET, REMOVED_JSON.as_bytes(), now_ts());
        // No Bearer → the request is simply unauthenticated.
        let h = headers_with(Some(&format!("session={cookie}")), None);
        assert!(matches!(
            resolve(
                &h,
                false,
                SECRET,
                session_key(SECRET).as_ref(),
                &allowlist(),
                &GuestStore::new()
            ),
            Caller::Delegate
        ));
        // A valid Bearer still wins — the disallowed session yields no
        // identity, it does not veto the request.
        let h = headers_with(
            Some(&format!("session={cookie}")),
            Some(&format!("Bearer {}", bearer_for("a@example.com", 3600))),
        );
        match resolve(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &GuestStore::new(),
        ) {
            Caller::User(u) => assert_eq!(u.email, "a@example.com"),
            Caller::Delegate => panic!("bearer after disallowed session delegated"),
            Caller::Guest(_) => panic!("bearer resolved as guest"),
        }
    }

    /// #373: the same re-check on the reader-sync handshake path.
    #[test]
    fn disallowed_session_user_fails_ws_handshake() {
        const REMOVED_JSON: &str =
            "{\"user\":{\"email\":\"b@example.com\",\"name\":\"Bob\",\"picture\":\"\"}}";
        let cookie = sign_session(SECRET, REMOVED_JSON.as_bytes(), now_ts());
        let h = headers_with(Some(&format!("session={cookie}")), None);
        assert!(resolve_ws_user(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &GuestStore::new()
        )
        .is_none());
        // An allowlisted session still resolves.
        let good = sign_session(SECRET, USER_JSON.as_bytes(), now_ts());
        let h = headers_with(Some(&format!("session={good}")), None);
        assert!(resolve_ws_user(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &GuestStore::new()
        )
        .is_some());
    }

    /// `SESSION_MAX_AGE` mirrors the Python-era `SessionMiddleware(max_age=86400 * 7)`
    /// so cookies minted before the Rust cutover stay valid. Live sessions carry
    /// this value — lowering it revokes them early, raising it extends a contract
    /// already baked into signed cookies. The Python source this was pinned
    /// against was deleted in #473; the constant is now owned here.
    #[test]
    fn session_max_age_matches_deployed_contract() {
        assert_eq!(SESSION_MAX_AGE, 86400 * 7);
    }

    #[test]
    fn userless_or_expired_session_delegates() {
        // Signed but no `user` — a logged-out cookie.
        let cookie = sign_session(SECRET, b"{\"other\":1}", now_ts());
        let h = headers_with(Some(&format!("session={cookie}")), None);
        assert!(matches!(
            resolve(
                &h,
                false,
                SECRET,
                session_key(SECRET).as_ref(),
                &allowlist(),
                &GuestStore::new()
            ),
            Caller::Delegate
        ));
        // Signed but older than SESSION_MAX_AGE.
        let old = sign_session(SECRET, USER_JSON.as_bytes(), now_ts() - (86400 * 8) as u64);
        let h = headers_with(Some(&format!("session={old}")), None);
        assert!(matches!(
            resolve(
                &h,
                false,
                SECRET,
                session_key(SECRET).as_ref(),
                &allowlist(),
                &GuestStore::new()
            ),
            Caller::Delegate
        ));
    }

    #[test]
    fn resolve_test_mode_returns_mock() {
        let h = headers_with(None, None);
        match resolve(&h, true, "", None, &allowlist(), &GuestStore::new()) {
            Caller::User(u) => assert_eq!(u.email, TEST_USER_EMAIL),
            Caller::Delegate => panic!("test mode delegated"),
            Caller::Guest(_) => panic!("test mode resolved as guest"),
        }
    }

    #[test]
    fn resolve_guest_cookie_yields_caller_guest() {
        let store = GuestStore::new();
        let token = store
            .issue("a@example.com", "s1", std::time::Duration::from_secs(60))
            .unwrap();
        let h = headers_with(Some(&format!("bookq_guest={token}")), None);
        match resolve(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &store,
        ) {
            Caller::Guest(u) => assert_eq!(u.email, "a@example.com"),
            _ => panic!("expected Caller::Guest"),
        }
    }

    #[test]
    fn resolve_guest_cookie_from_non_member_owner_delegates() {
        // Owner removed via CLI → grant still in store but membership
        // gone → must NOT resolve (the grant itself stays dead anyway
        // once the WS tick runs revoke_owner).
        let store = GuestStore::new();
        let token = store
            .issue(
                "stranger@example.com",
                "s1",
                std::time::Duration::from_secs(60),
            )
            .unwrap();
        let h = headers_with(Some(&format!("bookq_guest={token}")), None);
        assert!(matches!(
            resolve(
                &h,
                false,
                SECRET,
                session_key(SECRET).as_ref(),
                &allowlist(),
                &store
            ),
            Caller::Delegate
        ));
    }

    #[test]
    fn resolve_guest_cookie_revoked_or_unknown_delegates() {
        let store = GuestStore::new();
        let token = store
            .issue("a@example.com", "s1", std::time::Duration::from_secs(60))
            .unwrap();
        store.revoke_token(&token);
        for t in [token, "bogus-token".to_string()] {
            let h = headers_with(Some(&format!("bookq_guest={t}")), None);
            assert!(matches!(
                resolve(
                    &h,
                    false,
                    SECRET,
                    session_key(SECRET).as_ref(),
                    &allowlist(),
                    &store
                ),
                Caller::Delegate
            ));
        }
    }

    #[test]
    fn resolve_ws_user_guest_fallback_names_guest() {
        let store = GuestStore::new();
        let token = store
            .issue("a@example.com", "s1", std::time::Duration::from_secs(60))
            .unwrap();
        let h = headers_with(Some(&format!("bookq_guest={token}")), None);
        let (u, is_guest) = resolve_ws_user(
            &h,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &store,
        )
        .unwrap();
        assert!(is_guest);
        assert_eq!(u["email"], "a@example.com");
        assert_eq!(u["name"], "ゲスト");
        // Non-member owner → no fallback identity.
        let store2 = GuestStore::new();
        let token2 = store2
            .issue(
                "stranger@example.com",
                "s1",
                std::time::Duration::from_secs(60),
            )
            .unwrap();
        let h2 = headers_with(Some(&format!("bookq_guest={token2}")), None);
        assert!(resolve_ws_user(
            &h2,
            false,
            SECRET,
            session_key(SECRET).as_ref(),
            &allowlist(),
            &store2,
        )
        .is_none());
    }
}

#[cfg(test)]
mod ws_tests {
    use super::*;

    // Golden itsdangerous.TimestampSigner vector — generated by
    // TimestampSigner("ci-not-a-secret") at ts=1700000000, verified by
    // unsign(max_age=604800) in a Python container.
    const COOKIE: &str = "eyJ1c2VyIjp7ImVtYWlsIjoiYUBleGFtcGxlLmNvbSIsIm5hbWUiOiJBbGljZSIsInBpY3R1cmUiOiJwIn0sImV4dHJhIjoxfQ.ZVPxAA.SMJzSX9igsW-JCDo_GlMdykBDtA";

    #[test]
    fn session_cookie_verifies() {
        let payload = unsign_session(
            &session_key("ci-not-a-secret").unwrap(),
            COOKIE,
            SESSION_MAX_AGE,
            1700001000,
        )
        .unwrap();
        let session: Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(session["user"]["email"], "a@example.com");
        assert_eq!(session["user"]["name"], "Alice");
    }

    #[test]
    fn session_cookie_rejects_tamper_wrong_key_and_expiry() {
        let key = session_key("ci-not-a-secret").unwrap();
        let wrong = session_key("wrong-secret").unwrap();
        assert!(unsign_session(&wrong, COOKIE, SESSION_MAX_AGE, 1700001000).is_none());
        let mut tampered = COOKIE.to_string();
        tampered.replace_range(tampered.len() - 1.., "B");
        assert!(unsign_session(&key, &tampered, SESSION_MAX_AGE, 1700001000).is_none());
        let mut tampered_mid = COOKIE.to_string();
        tampered_mid.replace_range(5..6, "x");
        assert!(unsign_session(&key, &tampered_mid, SESSION_MAX_AGE, 1700001000).is_none());
        // past max_age and future timestamps both fail (itsdangerous).
        assert!(
            unsign_session(&key, COOKIE, SESSION_MAX_AGE, 1700000000 + 86400 * 7 + 1).is_none()
        );
        assert!(unsign_session(&key, COOKIE, SESSION_MAX_AGE, 1699990000).is_none());
        // truncated / malformed structures never panic
        assert!(unsign_session(&key, "a.b", SESSION_MAX_AGE, 0).is_none());
        assert!(unsign_session(&key, "", SESSION_MAX_AGE, 0).is_none());
        assert!(unsign_session(&key, "x.y.z", SESSION_MAX_AGE, 0).is_none());
    }
}
