//! Android Digital Asset Links for the HTTPS native OAuth callback (#701).
//!
//! `/.well-known/assetlinks.json` is public by design: Android domain
//! verification and Chrome Auth Tab fetch it to prove that the callback
//! host and the calling application belong to the same owner. The signing
//! fingerprints are operator config, not source constants — release and
//! debug packages are independent statements so a dev build never needs to
//! be authorized just because production is.

use axum::{
    body::Body,
    http::{header, StatusCode},
    response::Response,
};
use serde_json::{json, Value};

use crate::state;

pub(crate) const RELEASE_PACKAGE: &str = "dev.bookq.reader";
pub(crate) const DEBUG_PACKAGE: &str = "dev.bookq.reader.debug";
pub(crate) const RELEASE_CERTS_ENV: &str = "ANDROID_APP_LINKS_SHA256_CERTS";
pub(crate) const DEBUG_CERTS_ENV: &str = "ANDROID_APP_LINKS_DEBUG_SHA256_CERTS";

#[derive(Clone, Debug, Default)]
pub(crate) struct Config {
    release_certs: Vec<String>,
    debug_certs: Vec<String>,
}

impl Config {
    pub(crate) fn from_env() -> Self {
        Self {
            release_certs: normalize_fingerprints(
                &std::env::var(RELEASE_CERTS_ENV).unwrap_or_default(),
                RELEASE_CERTS_ENV,
            ),
            debug_certs: normalize_fingerprints(
                &std::env::var(DEBUG_CERTS_ENV).unwrap_or_default(),
                DEBUG_CERTS_ENV,
            ),
        }
    }

    fn statements(&self) -> Vec<Value> {
        let mut out = Vec::new();
        if !self.release_certs.is_empty() {
            out.push(statement(RELEASE_PACKAGE, &self.release_certs));
        }
        if !self.debug_certs.is_empty() {
            out.push(statement(DEBUG_PACKAGE, &self.debug_certs));
        }
        out
    }

    pub(crate) fn has_statements(&self) -> bool {
        !self.release_certs.is_empty() || !self.debug_certs.is_empty()
    }

    /// Packages for which this server publishes a valid signing statement.
    /// The capability endpoint exports them because a debug-only deployment
    /// must not tell a release client that its own App Link can complete.
    pub(crate) fn authorized_packages(&self) -> Vec<&'static str> {
        let mut out = Vec::new();
        if !self.release_certs.is_empty() {
            out.push(RELEASE_PACKAGE);
        }
        if !self.debug_certs.is_empty() {
            out.push(DEBUG_PACKAGE);
        }
        out
    }
}

fn statement(package: &str, fingerprints: &[String]) -> Value {
    json!({
        "relation": ["delegate_permission/common.handle_all_urls"],
        "target": {
            "namespace": "android_app",
            "package_name": package,
            "sha256_cert_fingerprints": fingerprints,
        },
    })
}

/// Accept the colon-separated uppercase form Android documents as well as
/// compact/lowercase operator input; emit exactly one canonical shape.
fn normalize_fingerprints(raw: &str, env_name: &str) -> Vec<String> {
    raw.split(',')
        .filter_map(|entry| {
            let entry = entry.trim();
            if entry.is_empty() {
                return None;
            }
            let compact: String = entry.chars().filter(|c| *c != ':').collect();
            if compact.len() == 64 && compact.chars().all(|c| c.is_ascii_hexdigit()) {
                let upper = compact.to_ascii_uppercase();
                Some(
                    upper
                        .as_bytes()
                        .chunks(2)
                        .map(|b| std::str::from_utf8(b).unwrap())
                        .collect::<Vec<_>>()
                        .join(":"),
                )
            } else {
                tracing::warn!(
                    env = env_name,
                    "ignoring malformed Android App Links certificate fingerprint"
                );
                None
            }
        })
        .collect()
}

pub(crate) fn response(config: &Config) -> Response {
    let statements = config.statements();
    if statements.is_empty() {
        // No statements means verification must fail. A local 404 makes the
        // operator-visible misconfiguration distinct from a valid empty file.
        return state::detail(StatusCode::NOT_FOUND, "assetlinks not configured");
    }
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "application/json")
        // Short-lived revalidation keeps fingerprint rotation operationally
        // possible while still letting Android/edge caches coalesce probes.
        .header(
            header::CACHE_CONTROL,
            "public, max-age=300, must-revalidate",
        )
        .body(Body::from(serde_json::to_string(&statements).unwrap()))
        .unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(release: &[&str], debug: &[&str]) -> Config {
        Config {
            release_certs: release.iter().map(|s| s.to_string()).collect(),
            debug_certs: debug.iter().map(|s| s.to_string()).collect(),
        }
    }

    #[test]
    fn fingerprint_normalization_accepts_compact_lowercase() {
        let compact = "51445732c0c8f7d41b290964cd11dae87c455aaa284fece2a64b0ccff0f466ad";
        assert_eq!(
            normalize_fingerprints(compact, "TEST"),
            vec!["51:44:57:32:C0:C8:F7:D4:1B:29:09:64:CD:11:DA:E8:7C:45:5A:AA:28:4F:EC:E2:A6:4B:0C:CF:F0:F4:66:AD"]
        );
    }

    #[test]
    fn fingerprint_normalization_drops_malformed_entries() {
        assert!(normalize_fingerprints("abc,not-hex", "TEST").is_empty());
    }

    #[test]
    fn empty_config_is_404_fail_closed() {
        assert_eq!(response(&Config::default()).status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn response_is_assetlinks_statement_list() {
        let fp = "51:44:57:32:C0:C8:F7:D4:1B:29:09:64:CD:11:DA:E8:7C:45:5A:AA:28:4F:EC:E2:A6:4B:0C:CF:F0:F4:66:AD";
        let res = response(&config(&[fp], &[fp]));
        assert_eq!(res.status(), StatusCode::OK);
        assert_eq!(
            res.headers().get(header::CONTENT_TYPE).unwrap(),
            "application/json"
        );
        let bytes = http_body_util::BodyExt::collect(res.into_body())
            .await
            .unwrap()
            .to_bytes();
        let body: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(body.as_array().unwrap().len(), 2);
        assert_eq!(
            body[0]["relation"],
            json!(["delegate_permission/common.handle_all_urls"])
        );
        assert_eq!(body[0]["target"]["package_name"], json!(RELEASE_PACKAGE));
        assert_eq!(body[1]["target"]["package_name"], json!(DEBUG_PACKAGE));
        assert_eq!(body[0]["target"]["sha256_cert_fingerprints"], json!([fp]));
    }
}
