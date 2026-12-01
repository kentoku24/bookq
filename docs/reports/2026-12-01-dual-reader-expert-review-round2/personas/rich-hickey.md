# Rich Hickey — adversarial design review, round 2

## Verdict: no-go

The implementation still braids invitation, identity, transport lifetime, and session lifetime into one mutable knot. The guest bearer design is not an invitation mechanism at all; it is temporary impersonation of the leader. Shipping this wire shape cements the wrong concepts.

## Findings

### 1. The guest token is simultaneously invite, identity, session credential, and library capability
**Severity:** Critical

**What breaks:** A QR bearer remains redeemable after the single pairing seat is consumed or the invitation becomes `closed`. Any holder can exchange it for `bookq_guest` and receive the leader's read identity over the library, not merely admission to one session/work. This also defeats the claimed hidden-root non-disclosure invariant for a minimally curious bearer holder: tree and image reads are authorized as the leader, while hidden roots are explicitly not server filtered.

**Why:** Four independent concepts were complected: proof of invitation, HTTP authentication, WS admission, and resume identity. Consumption of the invitation does not consume the bearer because the bearer is still needed as an ambient identity. Nor is it scoped to the session's manifest; it is scoped only loosely to a session id in a store while authorization uses `owner_email`.

**Evidence:** `guest.rs:90-93` defines one token as bearer cookie and `JOIN{guestToken}` payload; `main.rs:155-157` and `main.rs:203-206` resolve it to the leader so “every read works”; approval only marks the invitation closed (`mod.rs:2633-2641`) and does not revoke that grant; revocation happens at session teardown (`mod.rs:4183-4185`) or rotation (`mod.rs:1910-1921`). `/api/v1/tree` and `/image/*` require only a positively identified caller (`main.rs:532-545`, `main.rs:963-970`). The protocol itself admits hidden roots are not server filtered (`api/reader-sync-protocol.md:115-118`).

**What instead:** Issue a one-time invitation ticket whose only meaning is admission. At approval, exchange it for a per-member, session-scoped credential; revoke unspent invitation material immediately. Do not impersonate the leader: authorize media by session/work/object capability, with hidden-root policy enforced server-side if non-disclosure is an invariant.

**Confidence:** confirmed

### 2. Session lifecycle is still hostage to transport loss and invitation TTL
**Severity:** High

**What breaks:** A lifecycle-capable pair does not actually gain a replacement-oriented lifecycle for the common dropout path. If a follower disappears and the resume window elapses, the whole session dies. Likewise, after LEAVE/KICK rotation, the reissued invitation inherits the short code TTL; if no replacement completes before expiry, the entire session—including committed work state—is destroyed.

**Why:** Transport lifetime, member lifetime, invitation lifetime, and session lifetime are different facts. Here they share one casualty cascade. The new member-scoped machinery is bypassed precisely when the transport rather than the user causes the follower to disappear, and the invitation clock is allowed to kill an already valuable session.

**Evidence:** detach only marks the approved member `offline` and removes READY/DC state (`mod.rs:1417-1429`). `tick` ends the whole session when *any* member remains offline past `resume_window` (`mod.rs:4344-4350`), with no lifecycle/follower branch. Rotation sets `expires_at: now + ttl` (`mod.rs:1930-1932`), and `tick` ends every unpaired session at invitation expiry (`mod.rs:4340-4342`).

**What instead:** Model four independent transitions: link dead → member unreachable; member dead/expired → member removal or suspended seat; invitation expired → close/rotate invitation; session end → explicit terminal fact. For an established pair, follower expiry should enter the same member-scoped replacement path (or the session should remain paused/waiting), while initial never-paired waiting sessions may retain a separate reaper.

**Confidence:** confirmed behavior; High because it contradicts the round target’s follower-replacement lifecycle

### 3. `browseGeneration` secretly becomes a membership epoch
**Severity:** Medium

**What breaks:** The generation no longer means what the protocol says it means. A member removal increments it even when browse was never open and no close transition occurred. That creates a positive generation with no browse episode, so member-drive untagged casual-picking mirror frames become droppable as “stragglers,” and clients reseed/reset mirror state for a boundary that is not a browse boundary.

**Why:** This is epoch multiplication inside one name. Membership fencing already has `memberEpoch`/`relayEpoch`; browse mirroring has a different causal domain. Braiding them makes both harder to reason about and makes the wire vocabulary dishonest.

**Evidence:** follower removal calls `close_browse_epoch` when open but otherwise still increments `browse_generation` (`mod.rs:2010-2014`). The documented meaning is true open/close transitions plus manifest commit, with no increment for idempotent close (`api/reader-sync-protocol.md` browseGeneration rules; target lines 311-321). Server and client drop untagged traffic once a positive generation exists under member-drive (`mod.rs:3190-3200`, `web/static/browse/pairSync.js:367-378`).

**What instead:** Do not mutate `browseGeneration` on member removal. If replacement must invalidate mirror traffic, use the existing member/relay epoch or introduce an explicitly named mirror epoch with its own invariant.

**Confidence:** confirmed

## Cross-domain observations

The round-1 WebRTC repair is mostly real for lifecycle-capable web clients: `_onMemberEpoch` resets the peer transport (`pairClient.js:1747-1752`) and `_resetPeerTransport` closes the old peer/DC (`pairClient.js:2116-2128`). However, after `memberEpoch>0`, a replacement follower that does not advertise lifecycle is rejected when reporting DC up (`mod.rs:3257-3268`), so current native runtimes degrade to server-ws. That may be deliberate fail-closed design, but it is a compatibility cost, not transparent re-establishment.

## What is right

The DC/server trust split is directionally correct: DC input is peer input, control frames are not relayed, and authorization uses the effective origin member rather than the relaying transport. Bearer minting generally fails closed on entropy failure, and rotation is serialized under the registry mutex rather than optimistically layered as a client-side convention.
