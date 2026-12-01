# Linus Torvalds — Round 2 design review

**Verdict: fix-first.** The member-lifecycle state machine is much less bad than the Round-1 description, but the merged design still lies about its security boundary and its wire ordering. Those are not documentation problems; they are the design.

## Findings

### 1. A “closed” invitation is still a live owner-library credential
**Severity:** critical  
**What breaks:** The pair admission boundary and revocation model. Anybody who copied the QR token can keep browsing as the owner even after the sole follower seat is consumed and the UI hides the invite. They need never join the pair at all.  
**Why:** CREATE/MATCH mints an eight-hour owner-scoped bearer before anyone is admitted (`rust/viewer-rs/src/reader_sync/mod.rs:2159-2178`). APPROVE merely sets `invitation.state = "closed"` and bumps a version (`mod.rs:2633-2638`); it does not revoke the grant. Redeem checks only grant validity and owner membership, not invitation state or prior admission (`rust/viewer-rs/src/main.rs:1299-1328`). This is not hypothetical: the regression test explicitly expects a second device with the same token to read `/api/v1/tree` while its JOIN is rejected as `code_consumed` (`tests/test_reader_guest.py:535-552`).  
**What instead:** Do not mint a library bearer by default. If guest access is really wanted, make redemption require an open invitation or an already admitted member, bind it to the admitted member/seat, and revoke/rotate it when the invitation closes or the member is replaced. If the product requirement is “QR means read my whole library,” say that and stop calling it pair admission.  
**Confidence:** confirmed

### 2. Hidden-root “privacy” is client-side security theater
**Severity:** high  
**What breaks:** The stated invariant that hidden roots remain non-public, especially once a guest bearer exists.  
**Why:** The protocol document admits the server does not filter tree/image by hidden roots and relies on not binding a show-all trigger in the guest client (`api/reader-sync-protocol.md:115-117`). That is meaningless against the actual bearer holder: guest auth resolves to the owner identity (`rust/viewer-rs/src/auth.rs:522-530`) and the guard deliberately permits owner GET surfaces. A guest can bypass the shipped UI and directly request hidden tree entries/images. Client-side filtering is presentation, not authorization.  
**What instead:** Either enforce hidden-root filtering server-side for guest/owner-derived identities, or remove the false privacy invariant and treat hidden roots as cosmetics everywhere. Do not mix the two stories.  
**Confidence:** confirmed

### 3. MANIFEST bulk coalescing destroys causal frame ordering
**Severity:** high  
**What breaks:** The protocol’s “manifest chunks precede their commit STATE” ordering, and therefore deterministic READY/deferred-state behavior under back-to-back commits or redistribution.  
**Why:** `queue_bulk` appends all chunk bytes to one side queue and uses a single boolean `pending`; if a Bulk marker is already queued, a later manifest adds no marker (`rust/viewer-rs/src/reader_sync/mod.rs:536-568`). The drain task treats one marker as license to pop until the side queue is empty (`rust/viewer-rs/src/main.rs:1458-1466`). Consequently chunks belonging to a later manifest can be emitted at the first marker, before the earlier commit STATE and before control frames that were ordered ahead of that later manifest. Epoch tags let clients paper over some cases; they do not make the wire order correct.  
**What instead:** Put chunk frames or explicit block descriptors in one ordered outbound queue. Never coalesce across manifest boundaries; drain exactly one tagged block per marker.  
**Confidence:** confirmed

### 4. The dedup hard cap turns a follower flood into guaranteed session death
**Severity:** medium  
**What breaks:** The lifecycle promise that follower misbehavior or replacement does not kill the leader’s session.  
**Why:** Load-trigger tombstones have a hard budget. Once `dedup_load_seen` exceeds 1024 the session is condemned (`rust/viewer-rs/src/reader_sync/mod.rs:4401-4413`), and the next dispatch unwind ends the entire session as `dedup_exhausted` (`mod.rs:1693-1699`). A malicious or broken member follower can mint unique OPEN_WORK request ids until the cap is hit. The design chooses certain loss of service to avoid bounded ambiguity and calls that fail-closed; it is still a remotely triggerable failure amplifier.  
**What instead:** Rate-limit and account load triggers per member, quarantine/remove the offending member, or make the session enter a deterministic degraded state. Killing both sides is not a security boundary.  
**Confidence:** confirmed

### 5. JOIN accepts non-ASCII “digits” contrary to the wire contract
**Severity:** medium  
**What breaks:** Cross-client/schema conformance for the six-digit code.  
**Why:** Rust accepts any six Unicode numeric characters (`char.is_numeric`) (`rust/viewer-rs/src/reader_sync/protocol.rs:307-315`). The published schema says `^\d{6}$` (`api/asyncapi.yaml:389`), and Android independently uses the same digit-class model (`android/core/src/main/kotlin/dev/bookq/core/sync/PairModels.kt:49`). Unicode numeric codepoints accepted by the server are not the contract clients implement.  
**What instead:** Validate ASCII `[0-9]` exactly at the server boundary.  
**Confidence:** confirmed

## What is right

The final shape does make rotation precede membership mutation, preserves membership on rotation failure so teardown is coherent, ties strict relay epochs to lifecycle resume capability, and the web client now resets the peer transport before adopting a fresh relay epoch. Those Round-1 fixes look real rather than cosmetic.
