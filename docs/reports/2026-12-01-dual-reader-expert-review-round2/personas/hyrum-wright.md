## 1. Verdict: fix-first

The lifecycle/rotation core is substantially more careful than round 1, but the final design still violates the explicit member-member compatibility invariant inside unchanged wire `v:1`. It also leaks lifecycle-only frames into non-negotiating clients. These are migration-contract problems that should be fixed before calling Phase 2A compatible.

## 2. Findings

### 1. Unnegotiated redefinition of member-member QR/MATCH trust

- **Severity:** Critical
- **What breaks:** Two authenticated but different member accounts no longer get the existing member-member behavior. One-tap `MATCH` never pairs them: the second account is treated as no match and becomes another waiting leader. If they instead use QR/code, the follower is admitted but immutably downgraded to `guest`, losing member-drive `OPEN_WORK` and shared-browse drive even when both clients advertise `member-drive-v1`.
- **Why:** This is not gated on a new wire version or negotiated capability; it is a hard-coded subject boundary in v1. That directly conflicts with the target invariant “member-member QR/MATCH join は現行同等以上”. The protocol text documents the new boundary, but documenting a breaking observable change does not make it backward compatible.
- **Evidence:** At pinned ref `c323a293918825cf43f9347300a0e079c3922bd6`: `rust/viewer-rs/src/reader_sync/mod.rs:2555-2561` rejects every candidate whose `initiator_subject` differs; `mod.rs:2389-2393` assigns `TRUST_MEMBER` only when the join subject equals the initiator and `TRUST_GUEST` otherwise; `mod.rs:3531-3539` forbids guest `OPEN_WORK`; `mod.rs:2999-3012` forbids guest shared-browse open. The same boundary is frozen in `api/reader-sync-protocol.md:52-56` and `:165-170`.
- **What instead:** Preserve authenticated member accounts as `member` for QR/MATCH interoperability; reserve `guest` authority restrictions for bearer-authenticated guests, or introduce an explicit v2/migration mode if the security model truly requires the redefinition. At minimum the invariant and trust design must be reconciled rather than declaring both.
- **Confidence:** Confirmed.

### 2. Lifecycle-only MEMBER_EPOCH is broadcast to clients that never negotiated it

- **Severity:** High
- **What breaks:** Legacy/native members receive the new `MEMBER_EPOCH` frame on ordinary approval and every resume, even when neither they nor the leader is operating a lifecycle session. A stale client or third-party implementation whose inbound dispatcher/schema validator treats unknown frame types as fatal can break pairing outright; current first-party clients merely happen to ignore it.
- **Why:** `pair-lifecycle-v1` is described as an additive capability, but the server does not use the recipient’s advertisement before emitting the new frame type. For a lifecycle-incapable follower the frame is also useless: strict epochs intentionally prevent that follower from upgrading to WebRTC, so it never needs a relay token.
- **Evidence:** `send_member_epoch_to_member` has no capability check and `send_member_epoch_to_members` fans it out to every member (`rust/viewer-rs/src/reader_sync/mod.rs:1844-1863`). Approval calls it unconditionally (`mod.rs:2644-2645`), as does resume (`mod.rs:2858-2859`). The additive-capability claim is in `api/reader-sync-protocol.md:121-123`.
- **What instead:** Send `MEMBER_EPOCH` only to members that advertised `pair-lifecycle-v1`; rely on additive `STATE.memberEpoch` for others. Include strict-decoder mixed-version cells in the golden matrix.
- **Confidence:** Exposure confirmed; exact stale-client failure mode is a hypothesis because first-party dispatchers currently ignore unknown frames.

### 3. Rollback/forward-version error contract is not implemented as documented

- **Severity:** Medium
- **What breaks:** A new client sending a future lifecycle op such as `KICK` to an older/non-supporting cell cannot receive the documented `reason:"type"`; it receives `reason:"malformed"`. Clients therefore cannot reliably distinguish “this cell does not know that type” from a genuinely malformed request during rollback or staged rollout.
- **Why:** `parse_request` correctly produces `ERR_TYPE` for an unknown request type, but `handle_raw` discards the typed error and maps every parse failure to `REASON_MALFORMED`.
- **Evidence:** `rust/viewer-rs/src/reader_sync/protocol.rs:172-173` returns `ERR_TYPE`; `rust/viewer-rs/src/reader_sync/mod.rs:1552-1564` always sends `REASON_MALFORMED`. The frozen reason table defines `type` as “未知の request type” at `api/reader-sync-protocol.md:440`.
- **What instead:** Preserve the typed parse error through dispatch and emit `reason:"type"` for unknown request types (or amend the contract and forbid type-based detection, using only capability advertisement). Add a rollback golden case.
- **Confidence:** Confirmed.

### 4. Wire encoding has two competing truths

- **Severity:** Medium
- **What breaks:** A client generated strictly from AsyncAPI and the Rust server accept different v1 dialects. Rust accepts `v:true`, boolean/float equality for epoch/revision gates, and Unicode “numeric” joining digits, while the schema declares integer fields and a six-digit regex. Conversely, the schema underspecifies real required payloads: `TRANSPORT_STATE` is just a generic object although the server requires `payload.state:"up"|"down"`, and `SIGNAL.payload.data` is not specified. Independent implementations will diverge precisely in mixed-version/interop cases.
- **Why:** Python-compatible coercion comments are not part of the normative wire contract, while actual required control-plane fields are absent from it. Hyrum’s Law applies to both accepted supersets and undocumented requirements.
- **Evidence:** `protocol.rs:104-109` accepts boolean version truth; `state.rs:73-89` implements Python bool/float numeric equality; `protocol.rs:294-313` uses Unicode-aware `is_numeric`; compare `api/asyncapi.yaml:330-333` and `:389`. The generic fallback covers `TRANSPORT_STATE` at `api/asyncapi.yaml:511-531`, while the server requires `state` at `rust/viewer-rs/src/reader_sync/mod.rs:3242-3255`.
- **What instead:** Either freeze the legacy coercions explicitly in AsyncAPI/golden vectors or tighten the server before dependencies form. Specify `TRANSPORT_STATE.state` and `SIGNAL.data` shapes.
- **Confidence:** Confirmed.

### 5. MATCH picker/seat migration failure is still undefined

- **Severity:** Medium
- **What breaks:** An ambiguous MATCH picker can hold a candidate token that becomes permanently invalid when any pending candidate detaches and rotation replaces `match_token`, even though the same waiting leader is again available; the user gets `bad_code` rather than a refreshable outcome. The same single pending seat also creates undocumented QR-versus-MATCH preemption: whichever path binds pending first makes the other path ineligible.
- **Why:** Rotation is intentionally atomic, but the client-visible migration/compatibility story for outstanding picker results was not designed or documented, despite the target requiring MATCH seat-preemption/waiting-QR limitations to be explicit.
- **Evidence:** Rotation mints/replaces `match_token` (`rust/viewer-rs/src/reader_sync/mod.rs:1899-1901`, `:1926-1935`); pick lookup accepts only the current exact token (`mod.rs:2496-2507`). One pending slot is assigned at `mod.rs:2427-2429`, and `matchable` excludes any pending session at `mod.rs:2555-2557`. `api/reader-sync-protocol.md:52-56` describes MATCH but not these limitations.
- **What instead:** Return a distinct retryable/refresh outcome or refreshed candidate list for a rotated pick, and document the single-pending-seat preemption matrix for QR, guestToken, and MATCH.
- **Confidence:** Behavior confirmed; user impact frequency is a hypothesis.

## 3. Cross-domain observations

- The fail-closed rule for lifecycle-dependent leader resume is harsh but justified: a stale leader cannot honor rotated invitations or relayEpoch, so silent downgrade would be worse.
- The atomicity design is mostly sound because rotation, member removal, epoch fencing, and transport reset occur under one synchronous registry critical section.

## 4. What's right

- Invitation rotation revokes/re-mints grant material atomically and fails closed on entropy/mint failure.
- Approved-follower removal advances member/relay epochs, tears down the old data plane, invalidates uncommitted loads, and re-keys dedup state.
- Replacement followers receive the committed manifest before the paired STATE boundary, while leader READY state survives the inviting gap.
- Member-drive mixed pairs deliberately fall back to legacy leader-only semantics instead of partially upgrading.
