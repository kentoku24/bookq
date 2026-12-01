# t-wada Round-2 Design Review

**Verdict: no-go** — the hidden-root invariant is presently false by design, and dropout/reinvite semantics contradict the Phase 2A target. The core is unusually testable, but migration is not verified while the RESUME-grant oracle and mixed-version/epoch contracts disagree with the implementation.

## Findings

### 1. Hidden-root “non-disclosure” is not a testable invariant — it is already false
**Severity:** Critical  
**What breaks:** Any holder of a guest bearer can learn the exact hidden root names and read those tree/image resources; “hidden root 非公開” cannot be demonstrated even in principle.  
**Why:** The protocol declares hidden roots UI convenience, not access control, and says tree/image are unfiltered. Worse, the guest is intentionally allowed `GET /api/v1/folder-visibility`, whose response embeds `hiddenRoots`. A cooperative-browser test only tests the bundled UI, not disclosure to the actual guest threat.  
**Evidence:** pinned `api/reader-sync-protocol.md:115-117`; `rust/viewer-rs/src/state.rs:885-890,926-939`; `tests/test_reader_guest.py:237-240` explicitly expects guest HTTP 200.  
**What instead:** Either enforce server-side guest filtering/authorization and do not expose root names, or rewrite the invariant as “the stock guest UI hides roots” and remove the non-disclosure claim. Add negative API tests for whichever contract is chosen.  
**Confidence:** confirmed

### 2. Network dropout is terminal, so “dropout then re-invite” is not specified or implemented
**Severity:** High  
**What breaks:** If the follower’s socket drops, the pair remains paused for the resume window and then the whole session ends; the leader never receives a rotated invitation for a replacement. Thus the lifecycle migration does not independently deliver the target’s follower-dropout reinvite behavior.  
**Why:** Detach preserves approved membership as offline; tick unconditionally calls session-scoped `end_session(..., resume_expired)`. The canonical golden test pins that terminal outcome rather than a member-scoped removal/rotation. If terminal behavior is intentional, the target word “脱落” is ambiguous and cannot produce a failing-test-first oracle.  
**Evidence:** pinned `rust/viewer-rs/src/reader_sync/mod.rs:1383-1429,4343-4349`; `api/reader-sync-cases.json:7008-7041`.  
**What instead:** Define offline-expiry as either (a) follower member removal with invitation/member/relay rotation, or (b) deliberate session termination. Encode the chosen distinction between LEAVE/KICK/network-dropout in golden cases and client-visible UX requirements.  
**Confidence:** hypothesis (behavior confirmed; scope interpretation depends on “脱落”)

### 3. RESUME’s live grant destroys the foreign-tab bearer boundary, while the unit test uses a stale server shape
**Severity:** High  
**What breaks:** The invariant that a foreign tab adopting persisted leader credentials receives only a code-only QR is false. A conforming RESUME ACK carries the open invitation, and `_bindFromAck` unconditionally adopts its live `guestToken`.  
**Why:** The unit test still simulates a RESUME ACK with neither `code` nor `guestToken` and comments that this is “server reality”; the canonical golden RESUME now includes `invite.code` and `invite.guestToken`. Therefore the migration test cannot fail even though the implementation contradicts the stored-bearer design comment.  
**Evidence:** pinned `api/reader-sync-cases.json:6292-6330`; `web/static/viewer/pairClient.js:631-635,1726-1734,1784-1788`; `web/tests/unit/pairClientGuest.test.js:345-356,358-387`.  
**What instead:** Pick one trust model. If resume possession authorizes grant reissue, update the threat model and assert foreign-tab token recovery using the canonical ACK. If not, do not expose the live grant on RESUME, or bind reissue to a proof stronger than the portable resume token.  
**Confidence:** confirmed

### 4. Epoch semantics drift from the frozen contract and couple independent phases
**Severity:** Medium  
**What breaks:** Member removal increments `browseGeneration` even when no browse open/close or manifest commit occurred. This silently changes which UI_SYNC frames are dropped and makes lifecycle cleanup affect member-drive mirror causality. Separately, the prose says expiry advances invitation generation, while the golden contract ends the waiting session.  
**Why:** AsyncAPI/protocol limit generation increments to true browse transitions plus manifest commits; `clean_follower_removal_state` increments even in the closed/no-commit branch. Golden KICK/LEAVE frames then bake in `browseGeneration:1`, enshrining undocumented coupling rather than testing an explicit requirement.  
**Evidence:** pinned `rust/viewer-rs/src/reader_sync/mod.rs:2003-2014`; `api/reader-sync-cases.json:5599,5699`; `api/asyncapi.yaml:556-558,607`; expiry contrast at `api/reader-sync-cases.json:7008-7041`.  
**What instead:** Use a separate removal/mirror fence if member removal needs one, or amend the normative generation definition and add focused tests showing why the coupling is required. Define expiry as terminal or rotating, not both.  
**Confidence:** confirmed

### 5. Mixed-version transport migration is implemented but absent from the portable contract
**Severity:** Medium  
**What breaks:** A lifecycle-incapable replacement follower is silently confined to server-ws: its `TRANSPORT_STATE{up}` is rejected `unsupported`. Native clients cannot derive this migration rule from the protocol, and Android’s contract test merely exempts lifecycle frame names instead of specifying behavior.  
**Why:** This is a compatibility-essential behavioral branch. It exists only as an implementation-local Rust test, not in AsyncAPI/protocol/golden cases or native contract tests, so a cross-platform implementation cannot be grown failing-test-first.  
**Evidence:** pinned `rust/viewer-rs/src/reader_sync/mod.rs:3257-3270,7060-7064`; `android/core/src/test/kotlin/dev/bookq/core/sync/PairSpecTest.kt:83-86`; contrast `api/reader-sync-protocol.md:456` and `api/asyncapi.yaml:323-365`.  
**What instead:** Document the degradation as accepted mixed-version semantics (or negotiate lifecycle capability before approval), then add mixed-feature golden cases and native contract assertions.  
**Confidence:** confirmed

## What is right

The deterministic golden harness (manual clock, selective entropy failure, exact frame ordering) is a strong TDD substrate. validate-before-mutate, dedup tombstones, credential-bound RESUME, manifest-before-state for late join, and rotation failure injection all have meaningful executable coverage. The main defect is not lack of tests; it is that several oracles encode behavior different from the supposedly frozen design.
