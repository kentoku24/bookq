# dual-reader Phase 2A expert review round 2 synthesis

- Reviewed implementation: `origin/main` = `c323a293918825cf43f9347300a0e079c3922bd6` (post #679/#698/#699/#700)
- Frozen target SHA256: `8843ecbfb7321584f4bf0d269a62e503751b06ecb4cc878479c34ebb3aa46d5f`
- Personas: Leslie Lamport, Bruce Schneier, Hyrum Wright, Martin Fowler, t-wada, Linus Torvalds, Rich Hickey
- Raw persona artifacts: `personas/*.md`; round-1 raw review input: `round1-devin-review-comments.jsonl`

## Verdict

**fix-first** — no confirmed critical defect requires discarding the lifecycle design, but several confirmed high-order lifecycle/compatibility edges remain. They are concrete and bounded enough for remediation in the already-planned follow-up issue #697 rather than redesigning Phase 2A.

## Round-1 disposition

Round-1 findings are tracked individually below. `fixed` means the final pinned implementation contains the correction; `obsolete` means the final design removed the branch/assumption rather than merely leaving it unfixed.

| Round-1 finding | Status | Basis |
|---|---|---|
| invitation AsyncAPI/codegen missing | fixed | `api/asyncapi.yaml` invitation/MEMBER_EPOCH schemas and generated `api/dist/asyncapi.json` exist at the pinned ref |
| WebRTC re-establishment after member replacement | fixed | web `_onMemberEpoch`/STATE epoch adoption calls `_resetPeerTransport`; remaining lifecycle-incapable degradation is a round-2 medium finding |
| JOIN_REQUEST/JOIN_CANCEL schema compatibility | fixed | legacy `link` remains optional and new `sessionId`/`memberId` are optional in the pinned schema |
| Android unknown lifecycle frame contract failure | fixed | lifecycle frame names are explicitly spec-only in `android/core/src/test/kotlin/dev/bookq/core/sync/PairSpecTest.kt` |
| load_cancelled schema mismatch | fixed | AsyncAPI models `load_cancelled` without treating it as a normal mandatory-code error; protocol documents initiator-only delivery |
| foreign-account RESUME trust semantics undocumented | fixed | protocol credential-binding section distinguishes admission credential identity from effective trust |
| direct WS relayEpoch exception undocumented | obsolete/fixed | final relayEpoch fencing and golden matrix define direct/relayed behavior; no unresolved round-2 action |
| invite stateVersion semantics unclear | fixed | protocol/schema describe monotonic invitation versions across generations |
| invitation `paired` vs `closed` mismatch | fixed | implementation/docs use `closed`; `none` is reserved failure vocabulary |
| load_cancelled recipient semantics undocumented | fixed | protocol states only the still-connected load initiator receives optional requestId |
| invite mint/rotation failure notifications unclear | fixed | CREATE rejects mint failure; established sessions fail closed |
| MATCH invite usability untested | fixed | guest redeem/code form/cookie behavior has regression coverage |
| reinvite tests missing invite data/generation assertions | fixed | reinvite waits assert invite data and epoch/generation progression |
| LEAVE test failed to prove solo rollback to distinct shared page | fixed | regression changes shared page before LEAVE and proves solo snapshot differs |
| stale mixed-shell auto-approval deadlock | fixed/obsolete | memberId-aware retry path plus boolean-only legacy fallback coverage |
| reconnect with same pending JOIN_REQUEST suppresses APPROVE | fixed | memberId-aware edge logic retries approve; regression coverage exists |
| STATE.features semantics mismatch | fixed | docs define server feature set and client-side intersection |

WebRTC peer replacement is materially fixed for lifecycle-capable web clients (`MEMBER_EPOCH`/`STATE` adoption tears down the old peer and starts a fresh one), subject to the remaining mixed-version degradation noted below.

## Confirmed findings

| Severity | Finding | Personas | Orchestrator status | Required action |
|---|---|---|---|---|
| High | Accidental follower dropout expiry ends the whole session instead of entering member-scoped removal/reinvite | Lamport, Fowler, t-wada, Hickey | confirmed: detach marks offline; ticker ends session on any expired offline member | Remediate in #697: role-selective follower expiry should use the same removal/rotation pipeline; leader expiry/legacy sessions may remain terminal |
| High | Relayed data-plane ops are not fenced by follower control-plane liveness; `OPEN_WORK` can mutate while follower is offline/paused | Lamport, Fowler | confirmed reachability: DC relay is plane-independent; origin resolution does not check active; `OPEN_WORK` skips normal gates | Remediate in #697: define bounded drain vs fail-closed semantics, then implement/test it |
| High | Manifest bulk coalescing can overtake causal control ordering | Lamport, Linus | confirmed reorder mechanism; user-visible damage depends on client epoch handling | Remediate in #697: preserve per-block ordering or explicitly specify/prove independent streams |
| High | `MEMBER_EPOCH` is sent to members that did not advertise `pair-lifecycle-v1` | Hyrum | confirmed exposure; fatal-client impact is hypothesis | Remediate in #697: recipient-capability gate and mixed-version golden coverage |
| High | `/ws/reader-sync` lacks server-side browser Origin validation | Schneier | confirmed missing control; exploitability depends on cookie/browser deployment context | Remediate in #697 or a linked security follow-up with explicit native/no-Origin allowance |
| Medium | Unknown request type is documented as `reason:type` but dispatched as `malformed` | Hyrum | confirmed | Remediate in #697 with rollback golden case |
| Medium | `browseGeneration` is also mutated as a membership fence | Fowler, t-wada, Hickey | confirmed | Remediate in #697: either specify the coupling or use member/relay epoch instead |
| Medium | MATCH picker/seat rotation and QR-vs-MATCH preemption remain under-specified | Hyrum, Fowler | confirmed documentation gap | Remediate in #697 docs plus targeted tests where behavior is intentional |
| Medium | Mixed-version lifecycle-incapable replacement degrades to server-ws but is absent from portable contract/tests | t-wada, Hickey observation | confirmed | Remediate in #697 docs/golden/native contract coverage |
| Medium | Wire dialect mismatch: Unicode numeric JOIN codes and Python bool/float coercions differ from schema; `TRANSPORT_STATE`/`SIGNAL` payload shapes are underspecified | Hyrum, Fowler, Linus | confirmed mismatch | Product-owner decision: tighten server (wire behavior change) or explicitly document legacy compatibility inputs; do not silently change in a behavior-neutral cleanup |
| Medium | Global guest grant cap can be monopolized into pairing denial of service | Schneier | confirmed availability shape | Future hardening/rate-limit issue; not a Phase-2A lifecycle invariant blocker |
| Medium | Dedup hard cap converts follower flood into whole-session death | Linus | confirmed behavior | Future hardening decision; document or redesign member-scoped quarantine |
| Low | Offline rotation refreshes MATCH offer anchor on leader resume but not invitation `expires_at` | Lamport | confirmed edge | Include in #697 lifecycle expiry semantics |
| Low | RESUME unit-test oracle predates canonical live-grant ACK shape | t-wada | confirmed test/documentation inconsistency | Update test/commentary in #697; live grant in RESUME ACK is an explicit #675 requirement, not a defect |

## Verification references for confirmed findings

- Follower dropout cascade: `rust/viewer-rs/src/reader_sync/mod.rs:1422-1429` marks offline; `:4344-4349` ends the session on any expired offline member; golden terminal case `api/reader-sync-cases.json:7008-7042`.
- DC relay liveness: `web/static/viewer/pairClient.js:2213-2228` relays whitelisted DC frames independent of plane; server origin resolution/gates are `rust/viewer-rs/src/reader_sync/mod.rs:3458-3512`; OPEN_WORK handling `:3531-3595`.
- Bulk ordering: `rust/viewer-rs/src/reader_sync/mod.rs:555-569` suppresses later markers; `rust/viewer-rs/src/main.rs:1458-1466` drains the whole current bulk queue for one marker.
- MEMBER_EPOCH distribution: `rust/viewer-rs/src/reader_sync/mod.rs:1844-1863`, approval `:2644-2645`, resume `:2858-2859` lack recipient capability checks.
- WS Origin validation: `rust/viewer-rs/src/main.rs:1347-1374` upgrades without checking Origin; compare HTTP same-site gate `rust/viewer-rs/src/oauth.rs:660-681`.
- Unknown request type: `rust/viewer-rs/src/reader_sync/protocol.rs:172-173` has `ERR_TYPE`; dispatch maps parse failure to malformed at `rust/viewer-rs/src/reader_sync/mod.rs:1552-1564`; contract vocabulary `api/reader-sync-protocol.md:440`.
- browseGeneration coupling: removal increment `rust/viewer-rs/src/reader_sync/mod.rs:2010-2014`; documented generation meaning `api/reader-sync-protocol.md` browseGeneration rules.
- Offline rotation expiry: rotation expiry `rust/viewer-rs/src/reader_sync/mod.rs:657-665` / `:1930-1932`; resume anchor refresh `:2818-2825`; expiry reaper `:4340-4342`.

## Product-owner decision points / accepted boundaries

These are real security or compatibility tradeoffs, but they are already explicit in ADR 0004 or the approved Phase-2A target. They are **not counted as new confirmed implementation defects** in this review:

1. **Guest bearer can read the whole library read-only.** ADR 0004 explicitly accepts this product boundary. Hidden roots are convenience/UI filtering, not access control; the correct wording is “hidden roots do not appear in the stock guest UI,” not server-enforced privacy.
2. **A QR bearer remains redeemable independent of seat consumption.** ADR 0004 intentionally defines single-use at seat bind, not redeem, because the normal flow redeems twice. Whether this broad bearer should survive after the seat is consumed is a product security decision, not an accidental implementation mismatch.
3. **Guest join auto-approval.** Explicitly accepted for UX, with trust badge + KICK + social detection as compensating controls.
4. **Same-account-only `member` trust / foreign authenticated QR participants as `guest`.** Hyrum correctly notes that this narrows the older member-member interoperability reading of the #675 invariant. The final protocol intentionally defines trust this way, but ADR 0004 does not make the product tradeoff explicit. This remains the central product-owner decision: either accept same-account member-drive as the intended trust boundary and amend the invariant wording, or restore foreign authenticated members as `member` with another confused-deputy mitigation.
5. **Python-era bool/float/Unicode input coercion.** Preserving it avoids wire tightening; documenting it as legacy is honest. Tightening is a separate compatibility decision.
6. **RESUME ACK carries live grant material.** Explicitly required by #675 so a resumed leader can redraw composite QR. Any objection is a threat-model decision, not an implementation bug.

## Convergence table

| Defect | Independent personas | Interpretation | Status |
|---|---|---|---|
| Follower dropout bypasses member-scoped lifecycle | Lamport, Fowler, t-wada, Hickey | independent convergence on same state-machine cascade | confirmed-priority |
| Offline/dead control plane can still mutate through DC relay | Lamport, Fowler | independent convergence; severity depends on paused-semantics interpretation | confirmed-priority |
| Bulk queue breaks causal ordering | Lamport, Linus | independent convergence on same queue mechanism | confirmed-priority |
| browseGeneration conflates browse and membership causality | Fowler, t-wada, Hickey | independent convergence | confirmed-priority |
| Guest bearer breadth/hidden-root privacy | Schneier, Linus, Hickey, t-wada | technically confirmed but already product-accepted in ADR; decision point, not new defect | product-owner decision |

## Discarded or uncertain claims

- “Hidden roots are server-private” is rejected as a design premise: ADR explicitly rejects server-side enforcement and treats them as convenience. API exposure is nevertheless a product decision worth revisiting.
- “Auto-approval is a defect” is rejected as a new defect: it is an explicit UX/product decision.
- “RESUME live grant is an implementation bug” is rejected: #675 explicitly required it. The stale unit oracle is a test maintenance issue.
- Exact fatal impact of unsolicited `MEMBER_EPOCH` on legacy clients is uncertain because first-party clients ignore unknown frames; exposure itself is confirmed.

## What's right

- Rotation, member removal, relay/member epoch fencing, plane downgrade, dedup namespace destruction, and uncommitted-load invalidation are serialized coherently.
- RESUME credential binding, entropy failure handling, grant revocation on rotation/session teardown, and late-join manifest redistribution are substantial round-1 improvements.
- The deterministic golden harness now provides a strong executable substrate for lifecycle/mixed-version matrices.
