# Bruce Schneier — adversarial design review, round 2

## 1. Verdict: fix-first

The session-core fences are substantially improved, but the deployed trust boundary still treats a guest QR bearer as owner-equivalent library access and relies on client-side concealment for hidden roots. The unauthenticated-pairing socket also lacks the browser-origin check that is the actual WebSocket CSRF boundary. Ship only after correcting those authorization boundaries; the remaining items are availability and detection weaknesses.

## 2. Findings

### Guest grant is broad, pre-approval, owner-equivalent library access
**Severity:** High

**What breaks:** Approval does not gate content access, and the leader cannot detect the most damaging use. Anyone holding a QR `guestToken` can redeem it and read the owner's library as the owner without ever sending `JOIN`, so no pending request, approval prompt, presence entry, or pair UI signal appears.

**Why:** `bookq_guest` resolves to `Caller::Guest(owner)` and `caller()` treats it like the owner for reads. The guard blocks non-GETs, `/admin`, `/api/v1/library/*`, and reading positions, but deliberately allows other GETs. Consequently `/api/v1/tree`, `/api/v1/images`, `/image/*`, `/thumb/*`, and `/view/*` are available for the live grant's duration. This is much broader than the pair session's operational need and makes the invitation a bearer library credential, not a pairing credential.

**Evidence:** pinned `rust/viewer-rs/src/auth.rs:239-244` resolves a valid guest grant as `Caller::Guest(owner)`; `rust/viewer-rs/src/main.rs:155-163` collapses `User` and `Guest` into the same caller identity. The guard's allowed safe-method rule is `main.rs:218-241`. `/api/v1/tree` only requires `caller()` (`main.rs:532-546`) and full-tree mode returns the cached tree without a visibility/pair scope (`rust/viewer-rs/src/folders.rs:701-773`); `/image/*` likewise only requires a positive caller (`main.rs:963-985`).

**What instead:** Make the grant a session-scoped capability, not owner identity. Before approval, permit only the redeem/join handshake. After approval, permit only the committed manifest's image references and the minimum browse API required for the shared episode, enforced server-side. Log/notify redemption and expose it in the pair UI. If whole-library shared browsing is intentional, explicitly accept that in the threat model and scope expiry/UX accordingly.

**Confidence:** Confirmed.

### Hidden-root non-publication is client-side theater for guests
**Severity:** High

**What breaks:** The stated invariant that hidden roots remain non-public to guests is not enforced. A guest can enumerate hidden root names and then fetch the tree/media directly; no show-all UI trigger is needed because the attacker can call the API.

**Why:** The server treats hidden roots as a presentation convenience, not an authorization boundary. Worse, the guest can read the visibility snapshot itself. Search/facets filter hidden roots, but the primary tree and image paths do not; client-side refusal is meaningless against a bearer holder who is already outside the browser UI.

**Evidence:** `GET /api/v1/folder-visibility` returns the global snapshot (`rust/viewer-rs/src/state.rs:926-935`), and the guest guard does not deny that GET (`rust/viewer-rs/src/main.rs:218-241`). `api_tree` only authenticates the caller (`main.rs:532-546`), while full-tree mode serializes `data.tree` without hidden-root filtering (`rust/viewer-rs/src/folders.rs:701-773`). `/image/*` has no hidden-root check (`main.rs:963-985`).

**What instead:** Either downgrade the invariant/documentation to “hidden is not privacy” or enforce it. For a guest, never return the hidden-root list, filter/404 hidden subtrees in tree/images/thumb/view/search, and reject manifest commits whose work root is covered by a hidden root when any effective-trust guest is present. Server-side enforcement must key off the caller/session capability, not the member's browser behavior.

**Confidence:** Confirmed.

### No Origin validation on `/ws/reader-sync`
**Severity:** High

**What breaks:** The pairing WebSocket is exposed to cross-site WebSocket hijacking. A malicious page that can make the browser attach the victim's cookies can open the socket as the victim, read every frame, create a pair session, and exfiltrate the ACK's code/guestToken—turning a zero-click visit into the broad library bearer described above.

**Why:** WebSockets have no CORS preflight protection; the `Origin` header is the server's browser trust-boundary signal. `reader_sync_ws` authenticates and upgrades without inspecting `Origin` or requiring a protocol nonce. `SameSite=Lax` reduces exposure in some current browsers, but it is a browser-dependent mitigation, not a server authorization invariant, and native/legacy/user-agent behavior is outside the server's control.

**Evidence:** `rust/viewer-rs/src/main.rs:1347-1374` resolves the user and performs `WebSocketUpgrade` with no Origin/Host validation. The same-site initiation gate exists for HTTP OAuth/redeem paths (`rust/viewer-rs/src/oauth.rs:660-681`; use at `main.rs:1254-1258`) but is not applied to the WS handshake.

**What instead:** For browser handshakes, require a present `Origin` whose scheme/host/port exactly matches an allowlist derived from the deployment origin (or Host plus explicit public-origin configuration), and reject all other present browser origins. Native clients can use Bearer plus no Origin. Do not rely on SameSite as the primary boundary.

**Confidence:** Missing control confirmed; cross-browser exploit reachability is a hypothesis because SameSite behavior varies.

### Auto-approval makes REJECT a remediation tool, not an admission boundary
**Severity:** Medium

**What breaks:** The human leader does not get a real admission decision. Every join request that reaches a web leader is approved immediately, including guest/foreign trust, so a QR/code holder is admitted before the owner can assess identity. REJECT/KICK can only remove the follower after they have already joined and potentially received manifest/state.

**Why:** This is security theater around the protocol's pending→APPROVE model. The implementation deliberately optimizes convenience, but the design documents and lifecycle work still present approval/exclusion as a control. A control that fires after access is not an admission control.

**Evidence:** `web/static/viewer/pairController.js:640-648` says there is no manual approve step and immediately calls `_client.approve()` for a leader join request.

**What instead:** Auto-approve only immutable `member` trust (same-account devices). Require an explicit leader gesture for `guest` trust, or at least display trust/name and hold the pending seat without manifest redistribution until approval. If frictionless guest access is intentional, remove the security claim and treat the QR bearer itself as the sole admission capability.

**Confidence:** Confirmed behavior; severity depends on the intended product trust model.

### Global grant ceiling is a one-member pairing denial-of-service
**Severity:** Medium

**What breaks:** One authenticated member can monopolize the process-wide grant budget and make every subsequent CREATE/MATCH invitation fail with `internal_error`, continuously denying pairing for all users.

**Why:** The cap is global rather than per-owner/per-IP/per-session, and CREATE has no rate limit or per-member concurrency limit. Unpaired invitations expire, but an attacker can script replacements indefinitely. Fail-closed at the cap protects correctness for existing sessions, yet converts a trivial insider action into a global availability failure.

**Evidence:** `rust/viewer-rs/src/guest.rs:24-27` sets global `MAX_GRANTS` to 256; minting returns `None` at the cap (`guest.rs:106-116`). Every CREATE mints one grant (`rust/viewer-rs/src/reader_sync/mod.rs:2159-2164`) and inserts the session (`mod.rs:2200-2202`) with no per-subject budget.

**What instead:** Add per-owner concurrent session/grant limits and CREATE rate limits, keep a reserved margin for unrelated owners, and alert on cap pressure. Consider shorter grant lifetimes for unpaired invitations.

**Confidence:** Confirmed.

## 3. Cross-domain observations

The most important chain is architectural: missing WS origin validation can mint the same over-broad bearer that the guest model fails to scope. Fixing only one side leaves either a hijacking vector or a high-value bearer. Detection is currently oriented toward pair membership, not credential use; redemption and reads need security-relevant telemetry if QR access is meant to be accountable.

## 4. What's right

- Invitation rotation is fail-closed on mint failure, revokes session grants through the teardown funnel, and distributes open invitation secrets only to the leader (`reader_sync/mod.rs:1819-1827`, `1881-1940`, `4179-4189`).
- RESUME now binds to admission credential class/identity; stale or foreign guest grants cannot resurrect a member (`mod.rs:2660-2734`).
- Effective authorization uses the origin member's stored trust, so a member leader cannot launder a guest follower's `OPEN_WORK` through relay (`mod.rs:3413-3471`, `3531-3548`).
- WebRTC data-channel input is not treated as server truth: followers drop inbound DC frames and leaders relay only the sequenced-op whitelist (`web/static/viewer/pairClient.js:2206-2230`); member replacement tears down the old peer/channel (`pairClient.js:2111-2128`).
- Bearer material uses operating-system entropy or fails closed rather than falling back to weak randomness (`reader_sync/mod.rs:153-162`, `202-213`).
