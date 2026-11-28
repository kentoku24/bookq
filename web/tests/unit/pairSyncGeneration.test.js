import { describe, it, expect, beforeAll, beforeEach, vi } from 'vitest';

// pairSync.js is a plain IIFE with a test-only seam. It is not part of the
// shared setup because its singleton subscriptions depend on a PairController
// composition; install the minimal DOM/controller shell before importing it.
describe('pairSync browse generations', () => {
  let hook;
  let sendUiSync;

  function state(over) {
    return Object.assign({
      sessionId: 's1', status: 'connected', phase: 'selecting',
      // These scenarios are post-commit re-picking flows: a committed work
      // exists, so spreadId is set. (Pre-first-commit picking — selecting
      // without spreadId — is the casual picking mirror instead.)
      spreadId: 'c0:s0',
      role: 'follower', memberId: 'm-follower',
      memberDrive: true, browse: true, browseGeneration: 2,
      browseOpener: 'm-follower', browseOpenerRole: 'follower',
      presence: {
        'm-leader': {role: 'leader', status: 'active'},
        'm-follower': {role: 'follower', status: 'active'},
      },
    }, over || {});
  }

  function drive(st) {
    window.PairController.state = st;
    hook.onState(st);
  }

  function scroller() {
    return document.getElementById('sidebar-scroll');
  }

  function localScroll(top) {
    const sc = scroller();
    sc.scrollTop = top;
    sc.dispatchEvent(new Event('scroll'));
  }

  function sentPayloads() {
    return sendUiSync.mock.calls.map((c) => c[0]);
  }

  beforeAll(async () => {
    document.body.innerHTML =
      '<div id="sidebar" class="open">' +
      '  <div id="sidebar-scroll"><div id="tile-grid"></div></div>' +
      '</div>';
    window.__BOOKQ_TEST_MODE__ = 'true';
    window.BOOKQ_SIDEBAR_TRANSITION_API = 1;
    sendUiSync = vi.fn(() => true);
    window.PairController = {
      state: null,
      subscribe() { return function () {}; },
      onEvent() { return function () {}; },
      sendUiSync,
    };
    await import('../../static/browse/pairSync.js');
    hook = window.__pairBrowseSync;
    expect(hook).toBeTruthy();
  });

  beforeEach(() => {
    hook.reset();
    sendUiSync.mockClear();
    window.PairController.state = null;
    window.currentBrowsePath = null;
    window.viewMode = 'tile';
    document.getElementById('sidebar').classList.add('open');
    scroller().scrollTop = 0;
  });

  it('withholds sends after a generation boundary until the opener frame arrives', () => {
    drive(state());
    expect(sendUiSync).toHaveBeenCalledTimes(1);   // gen-2 opener seed

    // The close→reopen happened while this client was offline, so both the
    // old and new observable states are open. The follower is not the gen-2
    // opener: even a real local scroll must not emit its stale seed.
    sendUiSync.mockClear();
    // close consumes generation 3; the reopen is generation 4.
    drive(state({
      browseGeneration: 4,
      browseOpener: 'm-leader', browseOpenerRole: 'leader',
    }));
    localScroll(30);
    hook.flush();   // bypass the send throttle; only the unlock gate may stop it
    expect(sendUiSync).not.toHaveBeenCalled();

    // The opener's first frame unlocks this follower. Member-drive opener
    // frames are always generation-tagged. A subsequent local scroll is the
    // behavior that proves sending resumed.
    hook.applyRemote({view: 'browse', path: null, top: 0, viewH: 100, mode: 'tile',
                      browseGeneration: 4});
    localScroll(42);
    hook.flush();   // deterministic edge of the normal send throttle
    expect(sendUiSync).toHaveBeenCalledTimes(1);
    expect(sentPayloads()[0]).toMatchObject({
      view: 'browse', path: null, top: 42, mode: 'tile',
    });
  });

  it('treats member-drive metadata loss on an open state as a generation boundary', () => {
    drive(state());
    expect(sendUiSync).toHaveBeenCalledTimes(1);   // gen-2 opener seed
    sendUiSync.mockClear();

    // Offline close→legacy reopen: a legacy open STATE carries no browse or
    // generation metadata at all. In mixed semantics this follower is not an
    // opener, so the old gen-1 seed must not survive the fallback.
    drive(state({
      memberDrive: false,
      browse: false,
      browseGeneration: 0,
      browseOpener: null,
      browseOpenerRole: null,
    }));
    localScroll(35);
    hook.flush();
    expect(sendUiSync).not.toHaveBeenCalled();
    // A1 regression invariant: the legacy fallback starts locked until an
    // opener frame arrives. The send assertions above are the observable
    // consequence; this direct check pins the boundary reset itself.
    expect(hook.unlocked).toBe(false);
  });

  it('tags outgoing mirror traffic with the observed generation', () => {
    drive(state());
    expect(sendUiSync).toHaveBeenCalledTimes(1);
    // The opener seed is causally bound to generation 2 — the tag is what
    // lets the server and the receiver drop it if a close→reopen boundary
    // lands while the frame is in flight.
    expect(sentPayloads()[0].browseGeneration).toBe(2);

    sendUiSync.mockClear();
    // close consumes generation 3; the reopen is generation 4.
    drive(state({
      browseGeneration: 4,
      browseOpener: 'm-leader', browseOpenerRole: 'leader',
    }));
    hook.applyRemote({view: 'browse', path: null, top: 0, viewH: 100, mode: 'tile',
                      browseGeneration: 4});
    localScroll(42);
    hook.flush();
    expect(sendUiSync).toHaveBeenCalledTimes(1);
    expect(sentPayloads()[0].browseGeneration).toBe(4);
  });

  it('drops inbound frames tagged with a foreign generation before they apply or unlock', () => {
    // Follower, gen-2, not the opener — locked until the opener's first seed.
    drive(state({
      browseGeneration: 2,
      browseOpener: 'm-leader', browseOpenerRole: 'leader',
    }));
    expect(hook.unlocked).toBe(false);

    // A stale gen-1 echo crossing the boundary must neither unlock nor
    // apply — it is never the new opener's first seed. ctlEvent is the real
    // entry point (the controller event bus), not the applyRemote seam.
    // The observable consequence of staying locked: even a real local
    // scroll emits nothing.
    hook.ctlEvent({type: 'ui-sync', payload: {
      view: 'browse', path: null, top: 55, viewH: 100, mode: 'tile',
      browseGeneration: 1,
    }});
    expect(hook.unlocked).toBe(false);
    localScroll(30);
    hook.flush();
    expect(sendUiSync).not.toHaveBeenCalled();

    // The genuine gen-2 opener frame unlocks and applies — proof is that a
    // subsequent local scroll resumes sending.
    hook.ctlEvent({type: 'ui-sync', payload: {
      view: 'browse', path: null, top: 55, viewH: 100, mode: 'tile',
      browseGeneration: 2,
    }});
    expect(hook.unlocked).toBe(true);
    localScroll(42);
    hook.flush();
    expect(sendUiSync).toHaveBeenCalledTimes(1);

    // Untagged frames in a fully-capable pair with a live generation are
    // pre-upgrade stragglers, not legitimate traffic — they are dropped
    // fail-closed and must not unlock either.
    hook.reset();
    sendUiSync.mockClear();
    drive(state({
      browseGeneration: 2,
      browseOpener: 'm-leader', browseOpenerRole: 'leader',
    }));
    expect(hook.unlocked).toBe(false);
    hook.ctlEvent({type: 'ui-sync', payload: {
      view: 'browse', path: null, top: 20, viewH: 100, mode: 'tile',
    }});
    expect(hook.unlocked).toBe(false);
    localScroll(30);
    hook.flush();
    expect(sendUiSync).not.toHaveBeenCalled();

    // In a genuinely mixed/legacy pair (no member-drive intersection) the
    // same untagged frame is unverifiable legacy traffic and passes.
    hook.reset();
    sendUiSync.mockClear();
    drive(state({
      memberDrive: false, browse: false, browseGeneration: 0,
      browseOpener: undefined, browseOpenerRole: undefined,
      role: 'follower', spreadId: 'c0:s0',
    }));
    drive(state({
      memberDrive: false, browse: false, browseGeneration: 0,
      browseOpener: undefined, browseOpenerRole: undefined,
      role: 'follower', spreadId: 'c0:s0',
    }));
    hook.ctlEvent({type: 'ui-sync', payload: {
      view: 'browse', path: null, top: 20, viewH: 100, mode: 'tile',
    }});
    expect(hook.unlocked).toBe(true);
  });

  it('casual member-drive follower: unlocked but does not auto-seed', () => {
    // Devin Review: members can join a pair while viewing different
    // folders. If both ends auto-seed at the arm edge, each applies the
    // other's folder before its own seed arrives and the lists never
    // converge. Initiation stays symmetric (either member's own browsing
    // shares) but the arm-edge seed is the deterministic leader tie-break.
    // genuinely pre-commit: no committed work, generation 0, selecting.
    drive(state({
      role: 'follower', memberId: 'm-follower', phase: 'selecting',
      spreadId: null,
      browse: false, browseGeneration: 0,
      browseOpener: null, browseOpenerRole: null,
    }));
    expect(hook.armed).toBe(true);
    expect(hook.unlocked).toBe(true);            // shares when IT browses
    expect(sendUiSync).not.toHaveBeenCalled();   // but never auto-seeds
    // initiation really is symmetric: the follower's own scroll emits.
    localScroll(30);
    expect(sendUiSync).toHaveBeenCalledTimes(1);
    hook.flush();
    expect(sendUiSync).toHaveBeenCalledTimes(1);
  });

  it('casual member-drive leader: unlocked and auto-seeds the tie-break', () => {
    drive(state({
      role: 'leader', memberId: 'm-leader', phase: 'selecting',
      spreadId: null,
      browse: false, browseGeneration: 0,
      browseOpener: null, browseOpenerRole: null,
    }));
    expect(hook.armed).toBe(true);
    expect(hook.unlocked).toBe(true);
    expect(sendUiSync).toHaveBeenCalled();       // deterministic auto-seed
  });

  it('suppresses all sends while boot viewer restoration is pending', () => {
    // Linus round-8/9 HIGH: the sidebar starts open in the HTML, and a
    // RESUME STATE can arm before reader restoration runs — sending from
    // that unrestored DOM yanks the peer out of reading. The pending-
    // restoration flag is the send-path invariant: not only the arm-edge
    // seed but scroll- and mutation-driven sends must wait for the
    // terminal restoration classification.
    window.SidebarUI.beginViewerRestore();
    try {
      drive(state({
        role: 'leader', memberId: 'm-leader', phase: 'reading',
        browse: false, browseGeneration: 1,
        browseOpener: null, browseOpenerRole: null,
      }));
      expect(hook.armed).toBe(true);
      expect(hook.unlocked).toBe(true);
      expect(sendUiSync).not.toHaveBeenCalled();
      // Incidental local input during the boot window must not emit either.
      localScroll(30);
      expect(sendUiSync).not.toHaveBeenCalled();
      // The settle event flushes the position so convergence does not wait
      // for the next user input.
      window.SidebarUI.settleViewerRestore();
      expect(sendUiSync).toHaveBeenCalled();
    } finally {
      window.SidebarUI.settleViewerRestore();
    }
  });

  it('user-close suppression survives commit-only boundaries and lifts on browse:true', async () => {
    // t-wada round-9 (c): _userClosed must persist across close/commit-only
    // generation boundaries (otherwise casual mirror traffic reopens the
    // sidebar the user just closed) and lift only when a new explicit
    // shared-browse episode begins.
    drive(state({
      role: 'follower', memberId: 'm-follower', phase: 'reading',
      browse: false, browseGeneration: 1,
      browseOpener: null, browseOpenerRole: null,
    }));
    expect(hook.armed).toBe(true);
    // Explicit user close: transition provenance is what distinguishes it from
    // programmatic closes (work pick, wire close, reader restore).
    window.SidebarUI.close({explicit: true, source: 'user'});
    expect(hook.userClosed).toBe(true);
    // Commit-only boundary: generation advances, browse stays false.
    drive(state({
      role: 'follower', memberId: 'm-follower', phase: 'reading',
      browse: false, browseGeneration: 2,
      browseOpener: null, browseOpenerRole: null,
    }));
    expect(hook.userClosed).toBe(true);
    // A correctly tagged casual frame must not reopen the sidebar.
    hook.applyRemote({view: 'browse', path: null, top: 0, mode: 'tile', browseGeneration: 2});
    expect(document.getElementById('sidebar').classList.contains('open')).toBe(false);
    // Positive control: a browse:true boundary is a new deliberate episode.
    drive(state({
      role: 'follower', memberId: 'm-follower', phase: 'selecting',
      browse: true, browseGeneration: 3,
      browseOpener: 'm-leader', browseOpenerRole: 'leader',
    }));
    expect(hook.userClosed).toBe(false);
    hook.applyRemote({view: 'browse', path: null, top: 0, mode: 'tile', browseGeneration: 3});
    expect(document.getElementById('sidebar').classList.contains('open')).toBe(true);
  });

  it('reset clears user-close suppression so test seams are order-independent', () => {
    drive(state({
      role: 'follower', memberId: 'm-follower', phase: 'reading',
      browse: false, browseGeneration: 1,
      browseOpener: null, browseOpenerRole: null,
    }));
    window.SidebarUI.close({explicit: true, source: 'user'});
    expect(hook.userClosed).toBe(true);
    hook.reset();
    expect(hook.userClosed).toBe(false);
  });

  it('point-of-effect: applyRemote itself refuses foreign-tagged frames', () => {
    // Mutation-killing coverage for the guard at the top of _applyRemote:
    // bypass the receipt-time check entirely by driving the apply seam
    // directly — without the point-of-effect revalidation this would apply
    // and unlock.
    drive(state({
      browseGeneration: 2,
      browseOpener: 'm-leader', browseOpenerRole: 'leader',
    }));
    expect(hook.unlocked).toBe(false);
    hook.applyRemote({view: 'browse', path: null, top: 40, viewH: 100, mode: 'tile',
                      browseGeneration: 1});
    expect(hook.unlocked).toBe(false);
    localScroll(30);
    hook.flush();
    expect(sendUiSync).not.toHaveBeenCalled();
    // The correctly-tagged frame through the same seam does unlock.
    hook.applyRemote({view: 'browse', path: null, top: 40, viewH: 100, mode: 'tile',
                      browseGeneration: 2});
    expect(hook.unlocked).toBe(true);
  });

  it('arms the casual picking mirror pre-commit even in member-drive pairs', () => {
    // Pre-first-commit: selecting without spreadId. The picking process
    // itself is shared — the leader mirrors immediately by the legacy role
    // rule even though member-drive would otherwise require browse===true.
    drive(state({
      role: 'leader', memberId: 'm-leader',
      spreadId: null,
      browse: false, browseGeneration: 0,
      browseOpener: null, browseOpenerRole: null,
    }));
    // Arming seeds immediately — the leader is the initiator by role.
    expect(sendUiSync).toHaveBeenCalledTimes(1);
    // No generation exists pre-commit, so the frame is untagged.
    expect(sentPayloads()[0].browseGeneration).toBeUndefined();
    localScroll(30);
    hook.flush();
    expect(sendUiSync).toHaveBeenCalledTimes(2);
  });

  it('pre-commit explicit open elects the server-serialized opener, not the role', () => {
    // Initial shared work selection: no commit yet (spreadId null) but a
    // member explicitly opened shared browse — the server serializes an
    // opener and a generation exactly as it does post-commit. The opener
    // (here the follower) must seed even though the casual pre-commit
    // mirror would otherwise elect the leader by role; keying the election
    // on _preCommit deadlocked the pair (opener locked, role-initiator's
    // sidebar possibly closed — no frame ever left either side).
    drive(state({
      role: 'follower', memberId: 'm-follower',
      spreadId: null,
      browse: true, browseGeneration: 1,
      browseOpener: 'm-follower', browseOpenerRole: 'follower',
    }));
    expect(sendUiSync).toHaveBeenCalledTimes(1);   // opener seed
    expect(sentPayloads()[0].browseGeneration).toBe(1);

    // The non-opener side of the same open must NOT seed by role — the
    // leader stays locked until the opener's first frame arrives.
    hook.reset();
    sendUiSync.mockClear();
    drive(state({
      role: 'leader', memberId: 'm-leader',
      spreadId: null,
      browse: true, browseGeneration: 1,
      browseOpener: 'm-follower', browseOpenerRole: 'follower',
    }));
    localScroll(30);
    hook.flush();
    expect(sendUiSync).not.toHaveBeenCalled();
    hook.ctlEvent({type: 'ui-sync', payload: {
      view: 'browse', path: null, top: 5, viewH: 100, mode: 'tile',
      browseGeneration: 1,
    }});
    expect(hook.unlocked).toBe(true);
  });

  it('post-commit tile browsing shares casually without an explicit open', () => {
    // Product decision: tile browsing is always shared. A committed work
    // (spreadId set) with no open browse is the same human activity as the
    // initial picking — the casual mirror arms and the leader seeds by role.
    drive(state({
      role: 'leader', memberId: 'm-leader', phase: 'reading',
      browse: false, browseGeneration: 1,
      browseOpener: null, browseOpenerRole: null,
    }));
    expect(sendUiSync).toHaveBeenCalled();   // casual seed on arm
    // post-commit casual traffic is generation-tagged — untagged frames
    // drop server-side once a generation exists
    expect(sentPayloads()[0].browseGeneration).toBe(1);
    sendUiSync.mockClear();
    localScroll(30);
    hook.flush();
    expect(sendUiSync).toHaveBeenCalled();
    expect(sentPayloads()[0].browseGeneration).toBe(1);
  });

  it('arms for the whole paired lifetime — reading phase, browse closed', () => {
    // Mutation killer: reverting the arm to phase-gating must fail here,
    // because no other test drives a non-selecting phase.
    drive(state({
      role: 'leader', memberId: 'm-leader', phase: 'reading',
      browse: false, browseGeneration: 1,
      browseOpener: null, browseOpenerRole: null,
    }));
    expect(hook.armed).toBe(true);
  });

  it('treats generation emergence while continuously armed as a boundary', () => {
    // Legacy/mixed open: no generation metadata anywhere. The legacy leader
    // unlocks by role and seeds freely.
    drive(state({
      role: 'leader', memberId: 'm-leader',
      memberDrive: false,
      // PairController consumes the client's normalized state shape: absent
      // legacy browse metadata is false/0 rather than undefined. Generation
      // 0 remains the pre-emergence value, so the legacy-open scenario is
      // still exercised.
      browse: false, browseGeneration: 0,
      browseOpener: null, browseOpenerRole: null,
    }));
    expect(sendUiSync).toHaveBeenCalledTimes(1);   // legacy opener seed
    sendUiSync.mockClear();

    // The pair upgrades in place (both members re-advertise) — generation
    // metadata appears without any close/open edge, and the serialized
    // opener of the member-drive generation is the FOLLOWER. The leader's
    // legacy unlock must not survive into the new generation.
    drive(state({
      role: 'leader', memberId: 'm-leader',
      browseGeneration: 1,
      browseOpener: 'm-follower', browseOpenerRole: 'follower',
    }));
    localScroll(30);
    hook.flush();
    expect(sendUiSync).not.toHaveBeenCalled();

    // The follower's opener frame unlocks the leader into the new generation.
    hook.ctlEvent({type: 'ui-sync', payload: {
      view: 'browse', path: null, top: 5, viewH: 100, mode: 'tile',
      browseGeneration: 1,
    }});
    localScroll(42);
    hook.flush();
    expect(sendUiSync).toHaveBeenCalledTimes(1);
    expect(sentPayloads()[0].browseGeneration).toBe(1);
  });

  it('explicit closed browse metadata disarms sending across memberDrive loss', () => {
    drive(state());
    sendUiSync.mockClear();

    drive(state({
      memberDrive: false,
      browse: false,
      browseGeneration: 2,
      browseOpener: null,
      browseOpenerRole: null,
    }));
    localScroll(35);
    hook.flush();
    expect(sendUiSync).not.toHaveBeenCalled();
  });
});
