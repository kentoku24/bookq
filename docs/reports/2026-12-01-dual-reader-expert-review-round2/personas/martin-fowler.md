# Martin Fowler — dual-reader Phase 2A design review, round 2

## 1. Verdict: fix-first

The implementation now has the right broad shape: one sequencer, explicit lifecycle objects, additive capabilities, and honest fail-closed rotation. It is not yet a convergent domain model: the old whole-session lifecycle still reaches through the new member lifecycle, and several security/causal concepts are fused or fossilized rather than named cleanly.

## 2. Findings

### Accidental follower expiry bypasses the member lifecycle
**Severity:** High  
**What breaks:** If an approved follower drops and does not resume within 300 seconds, the whole session ends. The Phase 2A reinvitation path works for deliberate LEAVE/KICK/REJECT, but not for the common accidental dropout it was meant to civilize; the leader loses committed context instead of receiving a replacement invitation.  
**Why:** A legacy role-insensitive whole-session cascade remains inside the new member-scoped lifecycle. Detach converts the follower to `offline`, but the ticker treats any offline member expiry as terminal.  
**Evidence:** `rust/viewer-rs/src/reader_sync/mod.rs:1422-1429` marks the member offline; `:4344-4349` ends the session when *any* member exceeds the window. `api/reader-sync-cases.json:7008-7042` codifies END/`resume_expired`, so this is now a designed behavior, not an implementation slip.  
**What instead:** Make expiry role-selective: lifecycle-capable follower expiry should run the same removal/rotation pipeline as KICK/LEAVE; end the session for leader expiry, legacy sessions, or rotation failure. Otherwise explicitly exclude dropout from the reinvite invariant.  
**Confidence:** confirmed.

### The data-channel relay is not fenced by control-plane liveness
**Severity:** High  
**What breaks:** A follower whose authenticated WebSocket is dead can still cause committed mutations through the old DataChannel. `OPEN_WORK` is the sharp case: it skips epoch/base/phase gates, so a post-downgrade relay can start a new load while the server represents the follower as offline, phase as paused, and plane as server-ws.  
**Why:** The leader client relays whitelisted DC frames regardless of the advertised plane; the server resolves `payload.origin` to stored role/trust but not to member liveness. `relayEpoch` rotates only on replacement, so downgrade/detach is not a causal fence.  
**Evidence:** `web/static/viewer/pairClient.js:2213-2228`; `rust/viewer-rs/src/reader_sync/mod.rs:1422-1436`, `:3458-3469`, `:3502-3509`, `:3531-3595`; paused derivation at `state.rs:108-115`.  
**What instead:** Choose the semantics explicitly. Fail closed by rejecting sequenced ops whose effective member is inactive and stopping leader relay when the peer/control plane is down, or specify a bounded in-flight drain and fence it with a transport generation.  
**Confidence:** confirmed reachability; severity partly hypothesis about the intended paused invariant.

### `guestToken` is both invitation secret and session credential
**Severity:** Medium  
**What breaks:** A `closed` invitation can still have a live grant. If a member joins by six-digit code, the unused QR bearer remains redeemable as owner-equivalent read-only library access for the session, even though the invitation wire model says closed means no live code/grant. For an actual guest admission the same bearer must remain live for RESUME, so the implementation cannot express the two different lifetimes.  
**Why:** Invitation, admission, and post-admission guest identity were compressed into one token. Approval flips state but neither consumes nor selectively revokes it; redeem/auth only ask whether the grant exists.  
**Evidence:** invariant at `api/reader-sync-protocol.md:125-129`; approval merely sets `closed` at `mod.rs:2633-2641`; grants are owner identity until session end (`guest.rs:1-4`, `:90-93`); redeem accepts any live grant (`main.rs:1299-1328`) and auth resolves it without checking invitation state (`auth.rs:177-181`).  
**What instead:** Split invitation bearer from admitted-member credential, or state the broad guest-access boundary plainly. At minimum revoke the unused grant when a member-credential join is approved.  
**Confidence:** confirmed behavior; the intended product boundary is hypothesis.

### Python type-coercion accidents are fossilized in the wire language
**Severity:** Medium  
**What breaks:** The schema says `TURN.delta` and `SET_OFFSET.offset` are integer enums, but the server accepts JSON booleans and integral floats. A boolean offset can pass request validation and fail later inside load resolution, turning a type error into an asynchronous load failure. Every future client/server must now understand accidents of the deleted Python implementation.  
**Why:** Porting preserved implementation coercion (`True == 1`, `1.0 == 1`) instead of using the migration boundary to define the domain language.  
**Evidence:** schema at `api/asyncapi.yaml:410` and `:430`; acceptance at `protocol.rs:236-245` and `:259-270`; explicit Python semantics at `state.rs:73-90`.  
**What instead:** Validate the schema’s integer types at the boundary, or document these as deprecated compatibility inputs with a concrete sunset and golden tests that mark them legacy rather than normative.  
**Confidence:** confirmed.

### MATCH’s structural race/limitation is still not honestly specified
**Severity:** Medium  
**What breaks:** Client implementers cannot tell whether same-account MATCH preempts a QR join, loses to it, or merely shares one first-come seat. The review target called for MATCH seat-preemption/waiting-QR constraints to be documented; the normative document still gives only the happy-path summary.  
**Why:** The implementation is strict first-come state: a matchable session must be origin `match`, open, one member, no pending, unexpired, inside the offer window, and have a live leader. QR/pending consumption changes that state outside the MATCH vocabulary.  
**Evidence:** summary only at `api/reader-sync-protocol.md:52-56`; implementation at `mod.rs:2484-2553` and `:2555-2568`.  
**What instead:** Document the exact race, lack of preemption, waiting-QR interaction, and retry/ambiguous-candidate expectations as an accepted limitation or redesign the seat model.  
**Confidence:** confirmed.

### `browseGeneration` has a hidden second meaning
**Severity:** Low  
**What breaks:** Follower removal increments `browseGeneration` even when browse was already closed and no manifest committed. That contradicts the specified meaning—true open/close transitions plus manifest commits—and makes clients reset mirror state for an unrelated membership boundary.  
**Why:** Member fencing was folded into browse causality even though `memberEpoch` already names that boundary.  
**Evidence:** specified transitions at `api/reader-sync-protocol.md:256-267`; unconditional removal increment at `mod.rs:2010-2014`.  
**What instead:** Either specify member removal as an explicit browse-generation boundary or use `memberEpoch`/relay fencing for it.  
**Confidence:** confirmed.

## 3. Cross-domain observations

The many epochs are mostly distinct causal boundaries, not needless duplication, but the model would benefit from one taxonomy: revision (state), workEpoch/manifestVersion (work), memberEpoch/relayEpoch (membership/transport), inviteEpoch/inviteVersion (secrets/distribution), browseGeneration (UI causality). Android’s autonomous four-second DC escalation (`PairStore.kt:1093-1106`) versus the web’s manual restart is another sign that transport recovery is not yet one ubiquitous language across clients.

## 4. What is right

`derive_phase` is a pure projection rather than a second truth. Rotation is atomic under the registry lock, fail-closed on entropy/mint failure, and approved-member removal bundles relay epoch, plane downgrade, READY cleanup, dedup destruction, and load cancellation in one causal step. RESUME credential binding, memberId-aware approval retry, complete reject snapshots, late-join manifest redistribution, and client `_resetPeerTransport` are substantial round-1 repairs.
