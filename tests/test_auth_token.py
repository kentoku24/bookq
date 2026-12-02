"""Native auth HTTP contract over live HTTP (viewer-rs, #503 rs-only).

Covers what the v1 token bootstrap exposes without seeding server-side
state: grant validation, unknown-code rejection, JSON error shape, the
no-store cache posture, and the native login parameter gate. One-time
code minting, PKCE math, rotation internals and the callback redirect
stay in the sibling py-only module (backed by the native unit tests on
the Rust side), which remains quarantined until it retires.
"""

import base64
import hashlib
import http.client
import json
import urllib.error
import urllib.parse
import urllib.request

import pytest

TOKEN_PATH = "/api/v1/auth/token"


def _s256(verifier):
    digest = hashlib.sha256(verifier.encode("ascii")).digest()
    return base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")


def _headers(resp):
    try:
        items = resp.headers.items()
    except AttributeError:
        items = resp.getheaders()
    return {k.lower(): v for k, v in items}


def _post(server, body):
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        server + TOKEN_PATH, data=data,
        headers={"Content-Type": "application/json"}, method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None), _headers(resp)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"null"), _headers(e)
        except Exception:
            return e.code, None, _headers(e)


def _post_raw(server, raw, content_type="application/json"):
    hdrs = {}
    if content_type is not None:
        hdrs["Content-Type"] = content_type
    req = urllib.request.Request(server + TOKEN_PATH, data=raw, headers=hdrs, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            payload = resp.read()
            try:
                body = json.loads(payload) if payload else None
            except Exception:
                body = None
            return resp.status, body, _headers(resp)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"null"), _headers(e)
        except Exception:
            return e.code, None, _headers(e)


def _get_nofollow(server, path, headers=None):
    parsed = urllib.parse.urlparse(server)
    conn = http.client.HTTPConnection(parsed.hostname, parsed.port, timeout=10)
    conn.request("GET", path, headers=headers or {})
    resp = conn.getresponse()
    body = resp.read()
    headers = {k.lower(): v for k, v in resp.getheaders()}
    status = resp.status
    conn.close()
    return status, headers, body


# ── token exchange validation ────────────────────────────────────────


def test_bad_grant_is_400(server):
    status, body, headers = _post(server, {"grant_type": "bogus"})
    assert status == 400
    assert "detail" in body
    assert "no-store" in headers.get("cache-control", "")


def test_missing_fields_are_400(server):
    cases = [
        {"grant_type": "authorization_code", "code": "x"},
        {"grant_type": "authorization_code", "code_verifier": "v" * 64},
        {"grant_type": "authorization_code"},
        {"grant_type": "refresh_token"},
        {"grant_type": "refresh_token", "refresh_token": ""},
    ]
    for body in cases:
        status, _, _ = _post(server, body)
        assert status == 400, body


def test_unknown_code_is_401(server):
    status, body, headers = _post(
        server,
        {"grant_type": "authorization_code", "code": "nope", "code_verifier": "v" * 64},
    )
    assert status == 401
    assert "detail" in body
    assert "no-store" in headers.get("cache-control", "")


def test_unknown_refresh_token_is_401(server):
    status, body, _ = _post(
        server, {"grant_type": "refresh_token", "refresh_token": "nope"}
    )
    assert status == 401
    assert "detail" in body


@pytest.mark.parametrize("body", [[1, 2], "x", 42, True, None])
def test_non_object_body_is_400(server, body):
    status, _, _ = _post(server, body)
    assert status == 400


def test_invalid_json_is_400(server):
    status, body, _ = _post_raw(server, b"{not json")
    assert status == 400
    assert "detail" in body


def test_pkce_challenge_shape(server):
    # the S256 helper the login gate expects: 64-char verifier digests
    # to a 43-char challenge (documents the contract the 400s below guard)
    assert len(_s256("v" * 64)) == 43
    status, _, _ = _post(
        server,
        {"grant_type": "authorization_code", "code": "nope", "code_verifier": "v" * 64},
    )
    assert status == 401


# ── native login parameter gate ──────────────────────────────────────


def test_login_native_param_validation(server):
    status, _, _ = _get_nofollow(server, "/auth/login?client=native")
    assert status == 400
    status, _, _ = _get_nofollow(
        server,
        "/auth/login?client=native&code_challenge=" + "c" * 50
        + "&code_challenge_method=plain",
    )
    assert status == 400


def test_login_native_valid_redirect(server):
    challenge = _s256("verifier-" + "x" * 50)
    status, headers, _ = _get_nofollow(
        server,
        "/auth/login?client=native&code_challenge=" + challenge
        + "&code_challenge_method=S256&state=st9",
    )
    assert status in (302, 303, 307)
    assert "accounts.google.com" in headers.get("location", "")


def test_login_browser_redirect(server):
    status, headers, _ = _get_nofollow(server, "/auth/login")
    assert status in (302, 303, 307)
    assert "accounts.google.com" in headers.get("location", "")


# ── Android HTTPS App Links native login (#701) ─────────────────────


def _https_native_path(challenge=None):
    challenge = challenge or _s256("verifier-" + "x" * 50)
    return (
        "/auth/login?client=native&code_challenge=" + challenge
        + "&code_challenge_method=S256&state=st9&redirect_mode=https"
    )


def _navigation_headers(site="cross-site"):
    return {
        "Sec-Fetch-Site": site,
        "Sec-Fetch-Mode": "navigate",
        "Sec-Fetch-Dest": "document",
    }


def test_https_native_cross_site_top_level_navigation_allowed(server):
    status, headers, _ = _get_nofollow(
        server, _https_native_path(), headers=_navigation_headers()
    )
    assert status in (302, 303, 307)
    assert "accounts.google.com" in headers.get("location", "")
    assert headers.get("set-cookie", "").startswith("bookq_oauth=")


def test_https_native_requires_navigation_metadata(server):
    # The new protocol deliberately does not inherit the legacy
    # metadataless escape hatch, and background/no-cors requests must not
    # consume the victim's login-initiation budget.
    for headers in (
        {},
        {"Sec-Fetch-Site": "cross-site"},
        {"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "navigate"},
        {
            "Sec-Fetch-Site": "cross-site",
            "Sec-Fetch-Mode": "navigate",
            "Sec-Fetch-Dest": "image",
        },
    ):
        status, headers_out, _ = _get_nofollow(
            server, _https_native_path(), headers=headers
        )
        assert status == 403, headers
        assert "bookq_oauth" not in headers_out.get("set-cookie", "")


def test_legacy_native_cross_site_stays_rejected(server):
    challenge = _s256("verifier-" + "x" * 50)
    path = (
        "/auth/login?client=native&code_challenge=" + challenge
        + "&code_challenge_method=S256&state=st9"
    )
    status, headers, _ = _get_nofollow(
        server, path, headers=_navigation_headers()
    )
    assert status == 403
    assert "bookq_oauth" not in headers.get("set-cookie", "")


def test_duplicate_or_unknown_redirect_mode_is_400(server):
    base = _https_native_path()
    status, _, _ = _get_nofollow(
        server, base + "&redirect_mode=https", headers=_navigation_headers()
    )
    assert status == 400
    bad = base.replace("redirect_mode=https", "redirect_mode=custom")
    status, _, _ = _get_nofollow(server, bad, headers=_navigation_headers())
    assert status == 400


def test_native_config_exports_canonical_callback(server):
    status, headers, raw = _get_nofollow(server, "/auth/native-config")
    assert status == 200
    assert "no-store" in headers.get("cache-control", "")
    body = json.loads(raw)
    assert body["https_redirect"] is True
    assert body["callback_url"].endswith("/auth/native-callback")
    assert body["callback_url"].startswith(server)
    assert body["authorized_packages"] == ["dev.bookq.reader"]


def test_assetlinks_endpoint_is_public_json(server):
    status, headers, raw = _get_nofollow(server, "/.well-known/assetlinks.json")
    assert status == 200
    assert headers.get("content-type") == "application/json"
    body = json.loads(raw)
    assert body[0]["relation"] == ["delegate_permission/common.handle_all_urls"]
    assert body[0]["target"]["namespace"] == "android_app"
    assert body[0]["target"]["package_name"] == "dev.bookq.reader"


def test_native_callback_landing_is_inert(server):
    status, headers, raw = _get_nofollow(server, "/auth/native-callback")
    assert status == 200
    assert "no-store" in headers.get("cache-control", "")
    csp = headers.get("content-security-policy", "")
    assert "default-src 'none'" in csp
    assert "script-src 'none'" in csp
    assert b"<script" not in raw.lower()


def test_https_native_fails_closed_without_assetlinks(server, library_tree, tmp_path):
    from rs_spawn import spawn_backend

    proc, bare = spawn_backend(
        library_dir=library_tree,
        state_dir=tmp_path / "state",
        env_extra={"ANDROID_APP_LINKS_SHA256_CERTS": ""},
    )
    try:
        status, _, raw = _get_nofollow(bare, "/auth/native-config")
        assert status == 200
        assert json.loads(raw)["https_redirect"] is False
        status, headers, _ = _get_nofollow(
            bare, _https_native_path(), headers=_navigation_headers()
        )
        assert status == 503
        assert "bookq_oauth" not in headers.get("set-cookie", "")
        status, _, _ = _get_nofollow(bare, "/.well-known/assetlinks.json")
        assert status == 404
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def test_legacy_native_can_be_operator_disabled(server, library_tree, tmp_path):
    from rs_spawn import spawn_backend

    proc, bare = spawn_backend(
        library_dir=library_tree,
        state_dir=tmp_path / "state",
        env_extra={"BOOKQ_LEGACY_NATIVE_AUTH": "off"},
    )
    try:
        challenge = _s256("verifier-" + "x" * 50)
        path = (
            "/auth/login?client=native&code_challenge=" + challenge
            + "&code_challenge_method=S256&state=st9"
        )
        status, headers, _ = _get_nofollow(bare, path)
        assert status == 403
        assert "bookq_oauth" not in headers.get("set-cookie", "")
    finally:
        proc.terminate()
        proc.wait(timeout=5)


# ── state-changing GET CSRF guard (#373) ────────────────────────────


def test_login_rejects_cross_site_initiation(server):
    # A cross-site navigation must not write the bookq_oauth tx cookie —
    # that is the login-CSRF channel that plants an attacker PKCE
    # challenge in the victim's browser.
    for site in ("cross-site", "same-site"):
        status, headers, _ = _get_nofollow(
            server, "/auth/login", headers={"Sec-Fetch-Site": site}
        )
        assert status == 403, site
        assert "bookq_oauth" not in headers.get("set-cookie", "")


def test_logout_rejects_cross_site_initiation(server):
    # Forced-logout CSRF: the state-changing GET must not clear session
    # for a cross-site initiator.
    status, headers, _ = _get_nofollow(
        server, "/auth/logout", headers={"Sec-Fetch-Site": "cross-site"}
    )
    assert status == 403
    assert "set-cookie" not in headers


def test_login_logout_allow_same_origin_and_no_metadata(server):
    # The browser's own navigations keep working: same-origin/none
    # fetch metadata and no metadata at all (older WebKit) all pass.
    for site in ("same-origin", "none"):
        status, headers, _ = _get_nofollow(
            server, "/auth/login", headers={"Sec-Fetch-Site": site}
        )
        assert status in (302, 303, 307), site
        assert "accounts.google.com" in headers.get("location", "")
    status, headers, _ = _get_nofollow(server, "/auth/logout")
    assert status in (302, 303, 307)


def test_login_origin_must_name_this_host(server):
    status, _, _ = _get_nofollow(
        server,
        "/auth/login",
        headers={
            "Origin": "https://evil.example",
            "Host": "127.0.0.1",
        },
    )
    assert status == 403
    # An Origin naming this host passes the gate.
    status, headers, _ = _get_nofollow(
        server,
        "/auth/login",
        headers={
            "Origin": "http://127.0.0.1",
            "Host": "127.0.0.1",
        },
    )
    assert status in (302, 303, 307)
    assert "accounts.google.com" in headers.get("location", "")
