1. Verdict: fix-first. The core serialization and credential fences are substantially improved, but the lifecycle state machine still has reachable terminal/downgrade cascades that contradict Phase 2A reinvitation and transport-fence convergence. None appears unshippable as a security catastrophe, but the first two should be corrected or explicitly re-specified before calling the design convergent.

2. Findings ordered by severity

### Follower resume expiry destroys the lifecycle session instead of entering reinvite
- Severity: High
- What breaks: If an approved follower drops and does not resume within 300s, an active lifecycle-capable leader loses the whole session. The replacement-invitation state is unreachable precisely for the common accidental-dropout case; only deliberate LEAVE/KICK/REJECT rotates an invitation.
- Why: Detach marks the approved member `offline` and removes readiness, but the ticker treats *any* offline member expiry as terminal. That is a legacy whole-session cascade embedded inside the new member-scoped lifecycle. A leader who remains online cannot keep the committed work and wait for a replacement, even though the design target says follower dropout leads to reinvitation. Manual KICK is only a workaround and requires the user to understand an implementation state (`offline` but still occupying the follower seat).
- Evidence: pinned `rust/viewer-rs/src/reader_sync/mod.rs:1422-1429` marks the follower offline; `:4344-4349` ends the session with `resume_expired` when *any* member exceeds the window. The golden case `api/reader-sync-cases.json:7008-7042` now codifies that whole-session END, so this is a design/specification error rather than a small implementation slip.
- What instead: Make expiry role-selective. In a lifecycle-capable session, follower expiry should run the same causal removal pipeline as KICK/LEAVE: remove member, increment `memberEpoch`, rotate relay epoch/code/TTL/grant, reset plane, cancel uncommitted loads, preserve committed manifest/leader READY, and INVITE the leader. End the session only for leader expiry, legacy sessions, or rotation failure. If whole-session expiry is intentionally retained, the protocol must state that accidental dropout is outside the reinvite invariant.
- Confidence: confirmed.

### WebRTC relay remains executable after the follower’s control-plane death/downgrade
- Severity: High
- What breaks: A follower whose authenticated WebSocket has died can continue to cause committed mutations through the old DataChannel while the server represents that follower as `offline`, phase as `paused`, and data plane as `server-ws`. In particular `OPEN_WORK` skips epoch/base/phase gates and can start a new committed load from an actor that cannot observe ACK/STATE convergence. The system cannot distinguish honestly in-flight frames from post-disconnect frames because neither `relayEpoch` nor `memberEpoch` changes on detach.
- Why: The leader client relays whitelisted DataChannel requests “independent of the currently advertised plane”; detach only marks the member offline and locally reports dc down. Server-side origin resolution checks stored role/trust, not origin-member liveness. Only TURN/GOTO invoke `gate_page_turn`; OPEN_WORK has no phase gate. Thus the transport downgrade is not a causal fence, and the authenticated control plane is not actually required for continued mutation.
- Evidence: `web/static/viewer/pairClient.js:2213-2228` relays DC frames regardless of plane. `rust/viewer-rs/src/reader_sync/mod.rs:1422-1436` marks the follower offline and recomputes the plane; `:3458-3469` resolves `origin` to member/trust with no active/link check; `:3502-3509` exempts OPEN_WORK from normal gates; `:3531-3595` accepts it; only TURN/GOTO are phase-gated at `:3597-3600`. `rust/viewer-rs/src/reader_sync/state.rs:108-115` derives paused for this state.
- What instead: Choose and document one semantics. Fail-closed option: leader stops relaying once the peer/control plane is down, and server rejects sequenced ops whose effective member is not active. If in-flight drain is intentional, bound it with a per-connection/transport generation or very small fence and apply the same phase authorization to every mutating op. Do not let an opaque relay epoch that only rotates on replacement imply disconnect safety.
- Confidence: confirmed reachability; severity assumes the intended paused invariant is quiescence of shared mutations, which the protocol strongly implies but does not state op-by-op.

### Manifest bulk queue can overtake causal control ordering
- Severity: Medium
- What breaks: The wire order guaranteed by the design — MANIFEST chunks for epoch N before the STATE committing epoch N, and no later manifest before that commit boundary — is not preserved. A later manifest block can be drained by an earlier bulk sentinel and leapfrog STATE/control frames that were enqueued before that later block existed.
- Why: `queue_bulk` appends every block to one shared `BulkQ`; if a sentinel is already pending it does not enqueue a per-block sentinel. When the first sentinel is processed, the drain pops the *entire current bulk queue*, including blocks appended after intervening control frames. This is a real multi-producer/consumer reorder point even though WebSocket itself is ordered.
- Evidence: `rust/viewer-rs/src/reader_sync/mod.rs:555-569` appends chunks and suppresses another marker when `bulk.pending`; `rust/viewer-rs/src/main.rs:1458-1466` expands one marker by draining all currently queued bulk frames. The commit path enqueues manifest before STATE (`mod.rs:3989-3994`), but that ordering only holds for the first block, not blocks appended while the marker is waiting.
- What instead: Make each bulk block an ordered queue item carrying its own chunk list/generation, or record a block boundary/length in the sentinel and drain exactly that block. Alternatively document independent manifest streams and prove all supported clients tolerate future manifests before older commit STATEs.
- Confidence: confirmed reorder; user-visible damage is hypothesis because current web/native clients use epoch/version checks.

### Offline rotation refreshes the MATCH anchor but not the code TTL anchor
- Severity: Low
- What breaks: When follower removal occurs while the leader is offline, the invitation expiry clock runs while nobody can display/use the replacement QR. Resume refreshes only the MATCH offer anchor; the code/grant may expire seconds later, so the session can die immediately after a successful leader resume.
- Why: Rotation sets `expires_at = removal_time + ttl` and suppresses `offer_started_at` for an offline leader. Resume later refreshes `offer_started_at` and `inviteVersion`, but not `expires_at` or grant timing.
- Evidence: rotation in `rust/viewer-rs/src/reader_sync/mod.rs:657-665`; resume anchor-only refresh at `:2818-2825`; expiry teardown at `:4340-4342`.
- What instead: Treat leader resume as the re-offer repair point for an offline rotation: rotate again or extend the invitation TTL atomically when the leader becomes able to distribute it. Keep the same causal version ordering and never extend an already externally distributed secret without rotating it.
- Confidence: confirmed edge reachability.

3. Cross-domain observation

The invitation bearer and post-admission guest access bearer are the same credential, and paired-session redeem is explicitly allowed (`tests/test_reader_guest.py:473-474`). Consequently a leaked QR token remains a read-only library bearer even after someone else consumes the follower seat. If that is truly the accepted product/model boundary, state it plainly; otherwise separate “join seat” from “guest access” credentials and rotate/revoke them independently.

4. What’s right

- One registry mutex serializes admission, lifecycle, sequencing, ticks, and resolver completion; validate-before-mutate is mostly disciplined.
- Invitation rotation uses fresh code/grant/match material, removes old code mappings, fails closed on mint failure, and guest grant replacement itself is atomic inside `GuestStore`.
- Approved-follower removal correctly bundles member epoch, relay epoch, plane downgrade, READY cleanup, dedup namespace destruction, and uncommitted-load invalidation.
- RESUME credential binding distinguishes member subject from guest bearer and rejects cross-class replay; capability downgrade atomically closes shared browse.
- Late join/redelivery, monotonic invitation versions, retained leader readiness across an inviting gap, and client teardown of the old RTCPeerConnection on member epoch are the right convergence shape.
