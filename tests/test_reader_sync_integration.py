"""S09 (#84) viewer composition: PairController wiring PairUI ⇄ PairClient ⇄
ViewerNavigation ⇄ PairedView is exercised end-to-end over the real
``/ws/reader-sync`` transport — two real browser contexts against the live
test server, no protocol fakes.

Covers the #84 machine-checkable criteria: shared-spread establishment from
the leader's current PageRef, exactly one wire request per user input on
every input path, leader/follower convergence, leader browse→selecting→
cancel→work-change phases, member-drive follower work changes, shared-anchor
URL/progress writes (blank side never saves null), one hashchange listener,
swipe/remote races converging on the latest commit, transport fallback, and
zero sockets in solo mode.
"""

import json
import sys
import time
from pathlib import Path

import pytest
from playwright.sync_api import expect

sys.path.insert(0, str(Path(__file__).parent))
from viewer_touch import drag, settle, touch_end, touch_session


# Injected before any page script: counts addEventListener registrations by
# type (the hash-listener-count criterion) and spies on every WebSocket
# constructed + frame sent (socket-count / request-count criteria).
INSTRUMENT = """(() => {
  window.__listenerCount = {};
  const origAdd = EventTarget.prototype.addEventListener;
  EventTarget.prototype.addEventListener = function (t, f, o) {
    window.__listenerCount[t] = (window.__listenerCount[t] || 0) + 1;
    return origAdd.call(this, t, f, o);
  };
  window.__wsLog = [];
  window.__wsConns = [];
  const RealWS = window.WebSocket;
  function SpyWS(url, p) {
    const ws = (p !== undefined) ? new RealWS(url, p) : new RealWS(url);
    window.__wsConns.push(ws);
    const send = ws.send.bind(ws);
    ws.send = (d) => {
      try { window.__wsLog.push(JSON.parse(d)); } catch (e) { /* non-JSON */ }
      return send(d);
    };
    return ws;
  }
  SpyWS.prototype = RealWS.prototype;
  SpyWS.CONNECTING = 0; SpyWS.OPEN = 1; SpyWS.CLOSING = 2; SpyWS.CLOSED = 3;
  window.WebSocket = SpyWS;
})()"""


def _dev_page(browser, server, viewport=None):
    """A second-device window: fresh context + page landed on the app."""
    ctx = browser.new_context(
        viewport=viewport or {"width": 900, "height": 600},
        has_touch=True)
    ctx.add_init_script(INSTRUMENT)
    pg = ctx.new_page()
    pg.goto(server)
    pg.wait_for_selector(".tile")
    return ctx, pg


@pytest.fixture
def devs(browser, server):
    ctx_l, pl = _dev_page(browser, server)
    ctx_f, pf = _dev_page(browser, server)
    yield pl, pf
    ctx_l.close()
    ctx_f.close()


def _open(pg, folder, name=None):
    """Open a work (and optional page) through the navigation port."""
    pg.evaluate(
        "(f) => window.ViewerNavigation.request("
        "{type:'openWork', folder:f, via:'tile'})",
        folder,
    )
    pg.wait_for_function("() => (window.images || []).length > 0")
    if name:
        pg.evaluate(
            "([f, n]) => window.ViewerNavigation.request("
            "{type:'goto', page:{folder:f, name:n}, via:'test'})",
            [folder, name],
        )
        pg.wait_for_function(
            "(n) => (window.images[window.currentIdx] || {}).name === n",
            arg=name,
        )
    settle(pg)


def _pair_now(pl, pf, timeout=15000):
    """Drive the real pairing handshake through the controller surface."""
    pl.evaluate("() => window.PairController.create()")
    pl.wait_for_function("() => !!window.PairController.state.code",
                         timeout=timeout)
    code = pl.evaluate("() => window.PairController.state.code")
    assert code and len(str(code)) == 6
    pf.evaluate("(c) => window.PairController.join(c)", code)
    # #114: the leader controller auto-approves on joinRequest — the join
    # alone must complete the handshake with no explicit approve() call.
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.status === 'connected'"
            " || window.PairController.state.status === 'loading'",
            timeout=timeout)
        p.wait_for_function(
            "() => !!(window.PairedView && window.PairedView.state"
            " && window.PairedView.state().active)",
            timeout=timeout)
        # 'loading' drops reading-gated intents — wait for the READY
        # round-trip to settle the session into 'reading' before ops.
        p.wait_for_function(
            "() => window.PairController.state.phase === 'reading'",
            timeout=timeout)


def _pair_without_work(pl, pf, timeout=15000):
    """Pair two top-screen devices with no current reader work.

    The initial no-manifest state is intentionally phase='selecting' even
    though shared browse is still closed (ADR 0004), so this is the state
    machine edge that a plain phase-only mirror arm cannot distinguish.
    """
    pl.evaluate("() => window.PairController.create()")
    pl.wait_for_function("() => !!window.PairController.state.code",
                         timeout=timeout)
    code = pl.evaluate("() => window.PairController.state.code")
    pf.evaluate("(c) => window.PairController.join(c)", code)
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'selecting'"
            " && window.PairController.state.memberDrive === true"
            " && window.PairController.state.spreadId === null"
            " && Object.keys(window.PairController.state.presence || {}).length >= 2",
            timeout=timeout)


def _cstate(pg):
    return pg.evaluate("() => window.PairController.state")


def _pv(pg):
    return pg.evaluate("() => window.PairedView.state()")


def _synced(pg1, pg2, timeout=15000):
    """Wait until device 2 displays device 1's committed spread+revision."""
    pg1.wait_for_function(
        "() => window.PairController.state.spreadId != null", timeout=timeout)
    sid, rev = pg1.evaluate(
        "() => { var s = window.PairController.state;"
        " return [s.spreadId, s.revision]; }")
    pg2.wait_for_function(
        "([s, r]) => window.PairController.state.spreadId === s"
        " && window.PairController.state.revision === r",
        arg=[sid, rev], timeout=timeout)
    return sid, rev


def _sent(pg, types=None):
    log = pg.evaluate("() => window.__wsLog")
    if types is None:
        return log
    return [f for f in log if f.get("type") in types]


def _intents(pg, types=None):
    log = pg.evaluate("() => (window.PairController._sentLog || [])")
    if types is None:
        return log
    return [e for e in log if e.get("type") in types]


def _await_reinviting_leader(pg, previous_invite_epoch=1, timeout=15000):
    """Follower removal keeps a lifecycle session alive: the leader is back
    in the one-member waiting/inviting state with a rotated invitation."""
    pg.wait_for_function(
        "(epoch) => { var s = window.PairController.state;"
        " return s.sessionId && s.phase === 'waiting'"
        " && s.endReason === null"
        " && s.invite && s.invite.state === 'open'"
        " && s.invite.inviteEpoch > epoch"
        " && typeof s.code === 'string' && !!s.code"
        " && typeof s.guestToken === 'string' && !!s.guestToken"
        " && Object.keys(s.presence || {}).length === 1; }",
        arg=previous_invite_epoch, timeout=timeout)
    assert pg.evaluate("() => window.PairController.state.status") != "ended"


# ── solo mode is untouched ────────────────────────────────────────────────

def test_solo_opens_no_socket_and_pair_idle(browser, server):
    """Browsing + reading solo must never open a pairing socket."""
    ctx, pg = _dev_page(browser, server)
    try:
        _open(pg, "long")
        pg.keyboard.press("ArrowLeft")          # next spread
        pg.wait_for_function("() => window.currentIdx === 2")
        assert pg.evaluate("() => window.__wsConns.length") == 0
        assert pg.evaluate("() => window.__wsLog.length") == 0
        assert pg.evaluate("() => window.PairController.state.status") == "idle"
    finally:
        ctx.close()


# ── pairing establishment ─────────────────────────────────────────────────

def test_match_explicit_choice_pairs_two_devices(devs):
    timeout = 15000
    """The 🔗 launcher opens the pair panel; MATCH fires on the explicit
    近くの相手とつながる pick (#160) — the first device becomes the
    waiting leader, the second MATCHes onto it as follower,
    auto-approve runs, and a leader work pick then lands the shared
    spread on both."""
    pl, pf = devs
    # sidebar is open on boot → the header launcher is a real click target;
    # #160: MATCH fires on the explicit 近くの相手とつながる pick
    pl.locator("#pair-btn").click()
    pl.locator("#pair-create").click()
    pl.wait_for_function(
        "() => window.PairController.state.role === 'leader'",
        timeout=timeout)
    code = pl.evaluate("() => window.PairController.state.code")
    assert code and len(str(code)) == 6
    expect(pl.locator("#pair-sec-leader")).to_be_visible()
    pf.locator("#pair-btn").click()
    pf.locator("#pair-create").click()
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.status === 'connected'"
            " || window.PairController.state.status === 'loading'",
            timeout=timeout)
    # exactly one MATCH left each device; nothing else rode the wire
    assert len(_sent(pl, ["MATCH"])) == 1
    assert len(_sent(pf, ["MATCH"])) == 1
    assert _sent(pf, ["JOIN", "CREATE"]) == []
    # leader picks a work → shared spread lands on both devices
    _open(pl, "long")
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'reading'",
            timeout=timeout)
    _synced(pl, pf)


def test_match_without_a_waiter_leaves_a_joinable_code(devs):
    timeout = 15000
    """The MATCH-created waiting session still exposes its code — the
    classic JOIN stays a working fallback on the very same session."""
    pl, pf = devs
    pl.locator("#pair-btn").click()
    pl.locator("#pair-create").click()   # 近くの相手とつながる (#160)
    pl.wait_for_function(
        "() => window.PairController.state.role === 'leader'"
        " && !!window.PairController.state.code", timeout=timeout)
    code = pl.evaluate("() => window.PairController.state.code")
    pf.evaluate("(c) => window.PairController.join(c)", code)
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.status === 'connected'"
            " || window.PairController.state.status === 'loading'",
            timeout=timeout)


def test_pair_establish_shares_leader_spread(devs):
    """The shared spread contains the leader's current PageRef; the
    follower's saved ReadingProgress has no say in the placement."""
    pl, pf = devs
    # Seed a stale resume point on the follower — it must be ignored.
    pf.evaluate(
        "() => localStorage.setItem(window.OfflineCore.progressKey(), JSON.stringify("
        "{'long': {page: 20, total: 30, ts: Date.now()}}))")
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    ls, fs = _pv(pl), _pv(pf)
    assert ls["active"] is True and fs["active"] is True
    assert ls["side"] == "left" and fs["side"] == "right"   # leader-left default
    assert ls["spreadId"] == fs["spreadId"]
    # offset-0 pairing: p005 is right, p006 is left of spread c0:s2
    assert ls["ref"]["name"] == "p006.png"
    assert fs["ref"]["name"] == "p005.png"
    assert ls["anchorRef"]["name"] == "p005.png"
    assert fs["anchorRef"]["name"] == "p005.png"
    # Both devices render the leader's manifest, not the follower's progress.
    for p in (pl, pf):
        assert p.evaluate("() => window.images.length") == 30
        assert p.evaluate("() => window.images[4].name") == "p005.png"


# ── one request per operation, every input path ───────────────────────────

def test_all_input_paths_one_request_and_converge(devs):
    """key / tap-zone / slider / overview / offset each emit exactly one
    wire request and both devices land on the same shared spread."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    # — keyboard: ArrowLeft = next spread (RT-L), crossChapter=False —
    s0 = _pv(pl)["spreadId"]
    n0 = len(_intents(pl, {"turn"}))
    pl.keyboard.press("ArrowLeft")
    pl.wait_for_function("(s) => window.PairedView.state().spreadId !== s", arg=s0)
    _synced(pl, pf)
    assert len(_intents(pl, {"turn"})) == n0 + 1

    # — tap zone: #zone-prev is "next" under the RT-L default —
    s0 = _pv(pl)["spreadId"]
    n0 = len(_intents(pl, {"turn"}))
    pl.eval_on_selector("#zone-prev", "el => el.click()")
    pl.wait_for_function("(s) => window.PairedView.state().spreadId !== s", arg=s0)
    _synced(pl, pf)
    assert len(_intents(pl, {"turn"})) == n0 + 1

    # — slider: one input event = one goto request —
    s0 = _pv(pl)["spreadId"]
    n0 = len(_intents(pl, {"goto"}))
    pl.eval_on_selector(
        "#page-slider",
        "el => { el.value = '7'; el.dispatchEvent(new Event('input')); }")
    pl.wait_for_function("(s) => window.PairedView.state().spreadId !== s", arg=s0)
    _synced(pl, pf)
    assert len(_intents(pl, {"goto"})) == n0 + 1

    # — overview: one cell click = one goto request —
    s0 = _pv(pl)["spreadId"]
    n0 = len(_intents(pl, {"goto"}))
    pl.eval_on_selector("#overview-btn", "el => el.click()")
    pl.wait_for_selector(".ov-cell")
    # prebuild scrolls the grid on open; a cell tap inside INERTIA_MS (100ms)
    # is treated as momentum-stop, not a pick.
    pl.wait_for_timeout(200)
    pl.eval_on_selector(".ov-cell[data-gidx='0']", "el => el.click()")
    pl.wait_for_function("(s) => window.PairedView.state().spreadId !== s", arg=s0)
    _synced(pl, pf)
    assert len(_intents(pl, {"goto"})) == n0 + 1

    # — offset toggle: one click = one setOffset request; the shared table
    #   is rebuilt server-side (manifestVersion bumps on both) —
    mv0 = _cstate(pl)["manifestVersion"]
    n0 = len(_intents(pl, {"setOffset"}))
    pl.eval_on_selector("#spread-shift", "el => el.click()")
    pl.wait_for_function(
        "(v) => window.PairController.state.manifestVersion !== v", arg=mv0)
    pf.wait_for_function(
        "(v) => window.PairController.state.manifestVersion === v", arg=mv0 + 1)
    # The rebuilt manifest re-enters 'loading' until READY settles.
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'reading'",
            timeout=15000)
    _synced(pl, pf)
    assert len(_intents(pl, {"setOffset"})) == n0 + 1

    # — swipe: release past the threshold = one turn request —
    s0 = _pv(pl)["spreadId"]
    n0 = len(_intents(pl, {"turn"}))
    sess = touch_session(pl)
    drag(sess, 100, 300, 750, 300, steps=8)    # right drag = next (RT-L)
    pl.wait_for_function("(s) => window.PairedView.state().spreadId !== s", arg=s0)
    _synced(pl, pf)
    assert len(_intents(pl, {"turn"})) == n0 + 1


def test_follower_initiated_turn_converges(devs):
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)
    s0 = _pv(pf)["spreadId"]
    n0 = len(_intents(pf, {"turn"}))
    pf.keyboard.press("ArrowLeft")
    pf.wait_for_function("(s) => window.PairedView.state().spreadId !== s", arg=s0)
    sid, _ = _synced(pl, pf)
    assert len(_intents(pf, {"turn"})) == n0 + 1
    assert _pv(pl)["spreadId"] == sid


# ── leader browse / work change ───────────────────────────────────────────

def test_legacy_first_change_work_sends_browse_open(devs):
    """Compatibility-mode regression: with member-drive capability absent,
    the no-work phase is still derived as selecting, but that phase alone is
    not proof that shared browse is open. The leader's first explicit
    changeWork must still put SET_ACTIVITY selecting on the wire; otherwise
    the server browse bit never opens (and guests cannot drive the list)."""
    pl, pf = devs
    for p in (pl, pf):
        p.evaluate("() => { window.BOOKQ_BROWSE_SYNC_API = 0; }")
    pl.evaluate("() => window.PairController.create()")
    pl.wait_for_function("() => !!window.PairController.state.code",
                         timeout=15000)
    code = pl.evaluate("() => window.PairController.state.code")
    pf.evaluate("(c) => window.PairController.join(c)", code)
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'selecting'"
            " && window.PairController.state.memberDrive === false"
            " && window.PairController.state.spreadId === null"
            " && Object.keys(window.PairController.state.presence || {}).length >= 2",
            timeout=15000)

    n0 = len(_sent(pl, {"SET_ACTIVITY"}))
    assert pl.evaluate("() => window.PairController.changeWork()") is True
    # Legacy STATE intentionally hides the browse boolean unless the
    # member-drive intersection exists, so the client-side regression oracle
    # is the wire request itself: the first explicit changeWork must emit
    # exactly one selecting frame even though the derived phase is already
    # selecting in the no-work state.
    frames = _sent(pl, {"SET_ACTIVITY"})
    assert len(frames) == n0 + 1
    assert (frames[-1].get("payload") or {}).get("state") == "selecting"


def test_initial_shared_work_selection_syncs_list(devs):
    """member-drive regression: pair two devices before either has opened a
    work, close one side's local launcher list, then open shared browse from
    the other side. Because the no-work phase is already 'selecting', browse
    opening does NOT produce a phase edge — the mirror must arm on the
    orthogonal browse edge, send the first frame, auto-open the peer list,
    and mirror the first folder navigation."""
    pl, pf = devs
    pl.evaluate("() => window.closeSidebar()")
    _pair_without_work(pl, pf)

    assert pf.evaluate("() => window.PairController.changeWork()") is True
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.browse === true"
            " && window.PairController.state.phase === 'selecting'",
            timeout=15000)
        p.wait_for_function(
            "() => document.getElementById('sidebar').classList.contains('open')",
            timeout=10000)

    pf.eval_on_selector(
        "#tile-grid .tile[data-path='series']", "el => el.click()")
    for p in (pl, pf):
        p.wait_for_function("() => window.currentBrowsePath === 'series'",
                            timeout=15000)
    assert any(f.get("type") == "UI_SYNC" for f in _sent(pf)), \
        "the member opening shared browse must put mirror frames on the wire"


def test_passive_mirror_autoopen_emits_no_set_activity(devs):
    """t-wada round-8 mutation killer: a valid post-commit casual mirror
    frame passively auto-opens the receiver sidebar. Without the
    open-intent suppression, the controller's observer would treat that
    programmatic open as a user open and emit SET_ACTIVITY selecting —
    flipping the pair into explicit shared browse with the PASSIVE
    receiver serialized as opener. Assert no such frame leaves the
    receiver and the server browse stays closed; positive control: a real
    user open afterwards still emits the explicit open."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'reading'",
            timeout=15000)
    pf.wait_for_function(
        "() => window.PairController.state.browse === false"
        " && window.PairController.state.browseGeneration >= 1",
        timeout=15000)
    # follower's own sidebar is closed in the reader
    pf.evaluate("() => window.closeSidebar()")
    pf.wait_for_function(
        "() => !document.getElementById('sidebar').classList.contains('open')",
        timeout=5000)
    sent_before = len(_sent(pf))

    # leader emits a valid tagged post-commit casual mirror frame
    pl.evaluate(
        """() => window.PairController.sendUiSync({
             view: 'browse', path: null, top: 0, viewH: 100, mode: 'tile',
             browseGeneration: window.PairController.state.browseGeneration})""")
    # it must relay and passively open the follower's sidebar
    pf.wait_for_function(
        "() => document.getElementById('sidebar').classList.contains('open')",
        timeout=10000)
    pf.wait_for_timeout(800)
    # the passive open must NOT have produced any SET_ACTIVITY — the wire
    # spy is the oracle: control-plane frames travel the websocket even
    # when the data plane is WebRTC (the navigation-port intent log never
    # records direct setActivity calls, so it cannot pin this).
    new_frames = _sent(pf)[sent_before:]
    assert not any(
        f.get("type") == "SET_ACTIVITY" for f in new_frames), \
        f"passive mirror open must not enter the control plane: {new_frames}"
    assert pf.evaluate("() => window.PairController.state.browse") is False

    # t-wada round-9 (b) killer: an explicit user close in this window —
    # passively mirror-opened sidebar, no authoritative browse open — must
    # still emit endBrowse. Gating emission on the locally observed browse
    # bit drops the user's close authority exactly here.
    close_baseline = len(_sent(pf))
    pf.evaluate("() => window.closeSidebar({explicit: true})")
    pf.wait_for_function(
        "() => (window.__wsLog || []).some("
        "f => f.type === 'SET_ACTIVITY' && f.payload && f.payload.endBrowse === true)",
        timeout=5000)
    close_frames = _sent(pf)[close_baseline:]
    assert any(
        f.get("type") == "SET_ACTIVITY"
        and (f.get("payload") or {}).get("endBrowse") is True
        for f in close_frames), \
        f"explicit close of a passive mirror must emit endBrowse: {close_frames}"

    # positive control: the observer is not broken — a deliberate user open
    # via changeWork still enters explicit shared browse
    assert pf.evaluate("() => window.PairController.changeWork()") is True
    pf.wait_for_function(
        "() => window.PairController.state.browse === true", timeout=15000)


def test_leader_reload_during_reading_does_not_yank_peer_sidebar(devs):
    """Linus round-8 HIGH regression: the sidebar starts open in the HTML,
    and a RESUME state can arm pairSync before reader restoration runs.
    The arm-edge auto-seed must not fire from that unrestored DOM — the
    peer must stay in the reader and no mirror frame may leave the
    reloaded leader before real browsing input."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)
    # both are reading the committed work
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'reading'",
            timeout=15000)

    # Make the boot race deterministic instead of depending on a warm
    # offline snapshot winning before RESUME. A cold boot has no tree snapshot
    # to restore from, and the delayed tree fetch keeps the HTML-initial open
    # sidebar unrestored long enough for the pair rejoin to arm pairSync.
    # Without the boot gate this window is exactly where the arm-edge seed
    # leaves the reloaded leader and yanks the peer back to the list.
    pl.evaluate(
        """() => Promise.all([
             window.OfflineTree && window.OfflineTree.delTree
               ? window.OfflineTree.delTree() : Promise.resolve(),
             window.caches && caches.delete ? caches.delete('bookq-api-v2') : Promise.resolve()
           ])""")
    def slow_tree(route):
        time.sleep(0.4)
        route.continue_()
    pl.route("**/api/v1/tree*", slow_tree)
    pl.reload()
    pl.wait_for_selector(".tile", timeout=15000)
    # leader rejoins the pair via stored credentials
    pl.wait_for_function(
        "() => window.PairController.state.status === 'connected'"
        " || window.PairController.state.status === 'loading'",
        timeout=20000)
    # settle: boot restoration, RESUME processing, any stray timers
    pf.wait_for_timeout(1500)
    # no mirror frame may have left the reloaded leader
    assert not any(f.get("type") == "UI_SYNC" for f in _sent(pl)), \
        "a reload during reading must not emit mirror frames before real input"
    # the follower must still be in the reader, sidebar closed
    assert pf.evaluate(
        "() => document.getElementById('sidebar').classList.contains('open')") is False
    assert pf.evaluate(
        "() => !!(window.PairedView && window.PairedView.state"
        " && window.PairedView.state().active)") is True


def test_sidebar_open_sends_exactly_one_browse_open(devs):
    """☰ is one user input: the synchronous transition provenance and the
    navigation-port browse intent must not both put SET_ACTIVITY selecting
    on the wire."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    n0 = len(_sent(pl, {"SET_ACTIVITY"}))
    pl.eval_on_selector("#menu-btn", "el => el.click()")
    pl.wait_for_function(
        "() => window.PairController.state.browse === true",
        timeout=15000)
    assert len(_sent(pl, {"SET_ACTIVITY"})) == n0 + 1


def test_leader_browse_selecting_cancel_then_change_work(devs):
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)
    before = _pv(pl)["spreadId"]

    # ☰ on the leader pauses the session at 'selecting' on both devices.
    pl.eval_on_selector("#menu-btn", "el => el.click()")
    pl.wait_for_function(
        "() => document.getElementById('sidebar').classList.contains('open')")
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'selecting'",
            timeout=15000)

    # Cancel: closing the sidebar returns the leader to the shared spread.
    pl.evaluate("() => window.closeSidebar({explicit: true})")
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'reading'",
            timeout=15000)
    assert _pv(pl)["active"] is True
    assert _pv(pl)["spreadId"] == before

    # Pick a different work — both devices follow into the new manifest.
    pl.eval_on_selector("#menu-btn", "el => el.click()")
    pl.wait_for_function(
        "() => window.PairController.state.phase === 'selecting'",
        timeout=15000)
    pl.eval_on_selector(".tile[data-path='simple_manga']", "el => el.click()")
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.phase === 'reading'",
            timeout=15000)
        p.wait_for_function(
            "() => (window.images[0] || {}).folder === 'simple_manga'")
        assert p.evaluate("() => window.images.length") == 5
    _synced(pl, pf)
    assert _pv(pl)["spreadId"] == _pv(pf)["spreadId"]


def test_follower_work_change_relays_over_real_datachannel(devs):
    """member-drive: a follower OPEN_WORK stays in the pair and, once the
    real browser WebRTC upgrade is up, rides the follower→leader DataChannel.
    The follower's control WS must not carry the sequenced op; the leader's
    relayed copy must carry payload.origin='follower'."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _open(pf, "series/vol1")
    _pair_now(pl, pf)
    assert _pv(pl)["active"] is True
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.transport === 'webrtc-dc'",
            timeout=15000)

    f0 = len(_sent(pf, {"OPEN_WORK"}))
    l0 = len(_sent(pl, {"OPEN_WORK"}))
    pf.evaluate(
        "() => window.ViewerNavigation.request("
        "{type:'openWork', folder:'simple_manga', via:'tile'})")
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.currentFolder === 'simple_manga'"
            " && window.PairController.state.phase === 'reading'"
            " && window.PairController.state.status === 'connected'",
            timeout=15000)
        assert p.evaluate(
            "() => !!(window.PairedView && window.PairedView.state"
            " && window.PairedView.state().active)")

    follower_wire = _sent(pf, {"OPEN_WORK"})[f0:]
    leader_wire = _sent(pl, {"OPEN_WORK"})[l0:]
    assert not follower_wire,         "follower sequenced ops must leave on the DataChannel, not its control WS"
    relayed = [f for f in leader_wire
               if (f.get("payload") or {}).get("origin") == "follower"]
    assert relayed, "leader must relay the follower's DataChannel OPEN_WORK"
    assert relayed[-1]["payload"]["folder"] == "simple_manga"


def _kill_ws(pg):
    """Sever this page's sync transport permanently: close the live socket
    and poison WebSocket so the client's reconnect loop cannot revive it —
    the server marks the member offline and the peer sees 'peer-away'."""
    pg.evaluate("""() => {
      window.__RealWS = window.WebSocket;
      const Dead = function () { throw new Error('offline'); };
      Dead.prototype = window.WebSocket.prototype;
      window.WebSocket = Dead;
      window.__wsConns.forEach((ws) => { try { ws.close(); } catch (e) {} });
    }""")


def _restore_ws(pg):
    """Undo _kill_ws and fire 'online' — the client's online handler flushes
    any parked leave tombstone on a fresh link (#157)."""
    pg.evaluate("""() => {
      if (window.__RealWS) { window.WebSocket = window.__RealWS; }
      window.dispatchEvent(new Event('online'));
    }""")


def _await_peer_away(pg, timeout=15000):
    pg.wait_for_function(
        "() => window.PairController.state.status === 'peer-away'"
        " && window.PairController.state.phase === 'paused'",
        timeout=timeout)


def test_peer_away_leader_browse_stays_on_tile_list(devs):
    """相手不在: ☰ on the leader must open the tile list and KEEP it open.
    The peer-away session derives phase 'paused' (not 'selecting'), so the
    selecting→paused echo used to apply over the torn-down pair strip and
    slam the sidebar shut again. Picking a work still applies the commit,
    closing the list and re-entering the shared display."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    _kill_ws(pf)                       # follower unreachable, stays dead
    _await_peer_away(pl)

    rev0 = pl.evaluate("() => window.PairController.state.revision")
    pl.eval_on_selector("#menu-btn", "el => el.click()")
    pl.wait_for_function(
        "() => document.getElementById('sidebar').classList.contains('open')")
    # Wait for the selecting→paused echo to round-trip — that is the commit
    # the regression let through.
    pl.wait_for_function(
        "(r) => window.PairController.state.revision > r",
        arg=rev0, timeout=15000)
    pl.wait_for_timeout(300)
    assert pl.evaluate(
        "() => document.getElementById('sidebar')"
        ".classList.contains('open')")
    assert pl.locator("#tile-grid .tile").count() > 0

    # A work pick is a display-changing commit: it applies, closes the
    # sidebar and re-enters the shared view on the new manifest.
    pl.eval_on_selector(
        ".tile[data-path='simple_manga']", "el => el.click()")
    pl.wait_for_function(
        "() => !document.getElementById('sidebar')"
        ".classList.contains('open')", timeout=15000)
    pl.wait_for_function(
        "() => (window.images[0] || {}).folder === 'simple_manga'",
        timeout=15000)
    assert pl.evaluate(
        "() => window.PairedView.state().active") is True


def test_peer_away_follower_browse_opens_tile_list(devs):
    """相手不在 on the follower: member-drive semantics survive the leader's
    temporary absence — the shared tile list opens and a pick commits in-pair."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _open(pf, "series/vol1")
    _pair_now(pl, pf)

    _kill_ws(pl)                       # leader unreachable, stays dead
    _await_peer_away(pf)

    pf.eval_on_selector("#menu-btn", "el => el.click()")
    pf.wait_for_function(
        "() => document.getElementById('sidebar').classList.contains('open')")
    pf.wait_for_timeout(300)
    assert pf.evaluate(
        "() => document.getElementById('sidebar')"
        ".classList.contains('open')")
    assert pf.locator("#tile-grid .tile").count() > 0

    pf.eval_on_selector(
        ".tile[data-path='simple_manga']", "el => el.click()")
    pf.wait_for_function(
        "() => window.currentFolder === 'simple_manga'"
        " && window.PairController.state.status === 'peer-away'",
        timeout=15000)
    assert pf.evaluate(
        "() => !!(window.PairedView && window.PairedView.state"
        " && window.PairedView.state().active)")


def test_offline_leave_flushes_leave_and_reinvites_peer(devs):
    """#157: leave() while the link is dead still reaches the peer — the
    tombstone flushes RESUME+LEAVE on the next 'online' instead of pinning
    the survivor in peer-away until the resume window lapses; after the
    lifecycle removal the leader returns to the reinviting state."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    _kill_ws(pf)                     # follower unreachable, stays dead
    _await_peer_away(pl)
    pf.evaluate("() => window.PairController.leave()")
    # local end stays immediate and final…
    assert pf.evaluate("() => window.PairController.state.status") == "ended"
    assert pf.evaluate("() => window.PairController.state.endReason") == "left"
    # …and the owed LEAVE is parked as a tombstone, not dropped
    assert pf.evaluate(
        "() => !!localStorage.getItem('bookq.readerSync.leaveTombstone.v1')")

    _restore_ws(pf)                  # connectivity back → online flush
    _await_reinviting_leader(pl)
    # delivered → the tombstone is retired
    pf.wait_for_function(
        "() => !localStorage.getItem('bookq.readerSync.leaveTombstone.v1')",
        timeout=15000)
    # the flush rode a fresh socket: RESUME bound the member, LEAVE ended it
    types = pf.evaluate("() => window.__wsLog.map(f => f.type)")
    assert "RESUME" in types and "LEAVE" in types
    assert types.index("LEAVE") > types.index("RESUME")


def test_offline_leave_flushes_on_fresh_boot(browser, server):
    """#157: a tombstone parked by an offline leave is replayed by a later
    boot — closing the tab after the leave must not strand the peer."""
    ctx_l, pl = _dev_page(browser, server)
    ctx_f, pf = _dev_page(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _kill_ws(pf)
        _await_peer_away(pl)
        pf.evaluate("() => window.PairController.leave()")
        assert pf.evaluate("() => window.PairController.state.status") == "ended"

        pf.close()                   # tab dies before connectivity returns
        pf2 = ctx_f.new_page()       # fresh tab, same context storage
        pf2.goto(server)
        _await_reinviting_leader(pl)
    finally:
        ctx_l.close()
        ctx_f.close()


def test_leave_flush_retries_resume_in_use(browser, server):
    """#157: resume_in_use is transient — the member's old link may still
    be alive server-side when the first flush lands (~15s of heartbeat
    silence before the server reaps it). The flush must keep the
    tombstone and retry instead of dropping the owed LEAVE on the first
    reject — otherwise a short outage still strands the peer for 300s."""
    ctx_l, pl = _dev_page(browser, server)
    ctx_f, pf = _dev_page(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        # Park a tombstone for pf's member while its link stays ALIVE —
        # the flush's RESUME is answered resume_in_use.
        creds = pf.evaluate(
            "() => JSON.parse(sessionStorage.getItem('bookq.readerSync.v1'))")
        assert creds
        pf.evaluate(
            """(c) => localStorage.setItem(
                'bookq.readerSync.leaveTombstone.v1',
                JSON.stringify({sessionId: c.sessionId,
                                memberId: c.memberId,
                                resumeToken: c.resumeToken,
                                at: Date.now()}))""", creds)
        pf.evaluate("() => window.dispatchEvent(new Event('online'))")
        # at least one RESUME→resume_in_use round-trip lands — and the
        # tombstone must survive it (pre-fix it was dropped immediately)
        pf.wait_for_timeout(2000)
        assert pf.evaluate(
            "() => !!localStorage.getItem('bookq.readerSync.leaveTombstone.v1')")

        # the member's link finally drops → a later flush rebinds, sends
        # LEAVE and retires the tombstone — the leader can reinvite.
        pf.close()
        pf2 = ctx_f.new_page()
        pf2.goto(server)
        _await_reinviting_leader(pl)
    finally:
        ctx_l.close()
        ctx_f.close()


# ── shared anchor: URL hash + ReadingProgress on both devices ─────────────

def test_anchor_hash_and_progress_on_both_and_blank_side(devs):
    pl, pf = devs
    _open(pl, "simple_manga")
    _pair_now(pl, pf)
    # Drive to the trailing spread (11.png right, blank left for leader).
    pl.evaluate(
        "() => window.ViewerNavigation.request({type:'goto',"
        " page:{folder:'simple_manga', name:'11.png'}, via:'test'})")
    pl.wait_for_function("() => window.PairedView.state().ref === null")
    pf.wait_for_function("() => window.PairedView.state().ref.name === '11.png'")

    ls = _pv(pl)
    assert ls["blank"] is True or ls["ref"] is None
    # Both URLs mirror the shared anchor, not each device's own side.
    expect(pf.locator("#counter")).to_have_text("5 / 5")
    expect(pl.locator("#counter")).to_have_text("空白")
    pl.wait_for_function("() => location.hash.includes('simple_manga')")
    assert pl.evaluate("() => location.hash") == \
        pf.evaluate("() => location.hash")
    assert "p=4" in pl.evaluate("() => location.hash")
    # ReadingProgress (debounced 500ms): the anchor's chapter-local idx —
    # never null, never the peer's side.
    for p in (pl, pf):
        p.wait_for_function(
            "() => { const k = window.OfflineCore.progressKey();"
            " return JSON.parse(localStorage.getItem(k) || '{}')"
            "['simple_manga'] && JSON.parse(localStorage.getItem(k))"
            "['simple_manga'].page === 4; }",
            timeout=5000)


def test_spread_shift_usable_in_paired_portrait(browser, server):
    """#112: the ◀ spread-shift must be reachable in paired mode even on a
    portrait device (spread-controls are otherwise landscape-only), while
    the solo-only 2P toggle stays hidden."""
    ctx_l, pl = _dev_page(browser, server)
    ctx_f, pf = _dev_page(browser, server,
                          viewport={"width": 390, "height": 844})
    try:
        _open(pl, "simple_manga")
        _pair_now(pl, pf)
        # portrait follower: shift visible via pair-mode, 2P toggle hidden
        expect(pf.locator("#spread-shift")).to_be_visible()
        expect(pf.locator("#spread-toggle")).to_be_hidden()
        # a real click → setOffset intent → shared manifest bump on both
        mv0 = _cstate(pf)["manifestVersion"]
        n0 = len(_intents(pf, {"setOffset"}))
        pf.locator("#spread-shift").click()
        pf.wait_for_function(
            f"() => (window.PairController._sentLog || [])"
            f".filter(e => e.type === 'setOffset').length > {n0}")
        assert _intents(pf, {"setOffset"})[-1]["ok"]
        pf.wait_for_function(
            "(v) => window.PairController.state.manifestVersion !== v",
            arg=mv0)
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'reading'",
                timeout=15000)
        # the lit state mirrors the committed shared offset on both ends
        for p in (pl, pf):
            assert "active" in (
                p.locator("#spread-shift").get_attribute("class") or "")
    finally:
        ctx_l.close()
        ctx_f.close()


def test_side_swap_keeps_anchor_and_projection(devs):
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)
    assert _pv(pl)["ref"]["name"] == "p006.png"

    pl.evaluate("() => window.PairController.swapSides()")
    pl.wait_for_function("() => window.PairedView.state().side === 'right'")
    pf.wait_for_function("() => window.PairedView.state().side === 'left'")
    # Same shared spread/anchor — only the projection flips.
    assert _pv(pl)["spreadId"] == _pv(pf)["spreadId"]
    assert _pv(pl)["anchorRef"]["name"] == "p005.png"
    assert _pv(pl)["ref"]["name"] == "p005.png"      # leader now shows right
    assert _pv(pf)["ref"]["name"] == "p006.png"


# ── session lifecycle ─────────────────────────────────────────────────────

def test_follower_leave_restores_follower_and_leader_reinvites(devs):
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _open(pf, "series/vol1", "p2.png")
    _pair_now(pl, pf)
    # Move the shared episode off the leader's original solo page before the
    # follower leaves; otherwise the assertion below could pass merely by
    # falling back to the pre-pair solo snapshot.
    rev0 = _cstate(pl)["revision"]
    pl.keyboard.press("ArrowLeft")
    pl.wait_for_function(
        "(r) => window.PairController.state.revision > r",
        arg=rev0, timeout=15000)
    _synced(pl, pf)
    shared_page = pl.evaluate("() => window.images[window.currentIdx].name")
    assert shared_page != "p005.png"
    invite_epoch = _cstate(pl)["invite"]["inviteEpoch"]

    pf.evaluate("() => window.PairController.leave()")
    pf.wait_for_function(
        "() => window.PairController.state.status === 'ended'",
        timeout=15000)
    pf.wait_for_function(
        "() => !(window.PairedView && window.PairedView.state"
        " && window.PairedView.state().active)")
    _await_reinviting_leader(pl, invite_epoch)
    # The leader keeps the committed work available for a replacement
    # follower; only the departing follower exits back to its solo snapshot.
    pl.wait_for_function("() => window.currentFolder === 'long'")
    assert pl.evaluate("() => window.images.length") == 30
    assert pl.evaluate("() => window.images[window.currentIdx].name") == shared_page
    pf.wait_for_function("() => window.currentFolder === 'series/vol1'")
    assert pf.evaluate("() => window.images.length") == 2
    assert pf.evaluate("() => window.images[window.currentIdx].name") == "p2.png"


def test_reload_resumes_into_active_pair(devs):
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)
    committed = _cstate(pf)["spreadId"]

    pf.reload()
    pf.wait_for_selector(".tile")
    pf.wait_for_function(
        "() => window.PairController.state.status === 'connected'"
        " || window.PairController.state.status === 'loading'",
        timeout=20000)
    pf.wait_for_function(
        "() => !!(window.PairedView && window.PairedView.state"
        " && window.PairedView.state().active)", timeout=20000)
    assert _pv(pf)["spreadId"] == committed
    assert _pv(pf)["side"] == "right"


# ── hash listener count + URL races ───────────────────────────────────────

def test_single_hashchange_listener_through_pairing(devs):
    pl, pf = devs
    for p in (pl, pf):
        assert p.evaluate("() => window.__listenerCount['hashchange'] || 0") == 1
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)
    pl.keyboard.press("ArrowLeft")
    pl.wait_for_function("() => window.currentIdx === 6")
    for p in (pl, pf):
        assert p.evaluate("() => window.__listenerCount['hashchange'] || 0") == 1


# ── races converge on the latest commit ───────────────────────────────────

def test_swipe_held_while_remote_commit_lands(devs):
    """A remote commit must win over a half-finished local drag; after the
    release the final display equals the last server commit (rollback 0)."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    sess = touch_session(pf)
    drag(sess, 700, 300, 300, 300, steps=4, hold=True)   # finger still down
    # A committed turn arrives mid-drag.
    pl.keyboard.press("ArrowLeft")
    pf.wait_for_function("() => window.PairedView.state().spreadId === 'c0:s3'")
    touch_end(sess)
    settle(pf, 4)
    sid, rev = _synced(pl, pf)
    # Whatever the release decided, the final display is the latest commit.
    assert _pv(pl)["spreadId"] == _pv(pf)["spreadId"] == sid
    assert _cstate(pl)["revision"] == _cstate(pf)["revision"]


def test_rapid_turns_converge_on_latest(devs):
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)
    assert _pv(pl)["spreadId"] == "c0:s2"
    rev0 = _cstate(pl)["revision"]
    n0 = len(_intents(pl, {"turn"}))
    for _ in range(5):
        pl.keyboard.press("ArrowLeft")
    for p in (pl, pf):
        p.wait_for_function(
            "(r) => window.PairController.state.revision >= r"
            " && window.PairedView.state().spreadId === 'c0:s7'",
            arg=rev0 + 5, timeout=15000)
    sid, rev = _synced(pl, pf)
    turns = _intents(pl, {"turn"})[n0:]
    assert len(turns) == 5
    assert all(t["ok"] for t in turns)
    assert _pv(pl)["spreadId"] == _pv(pf)["spreadId"] == sid
    assert _cstate(pl)["revision"] == _cstate(pf)["revision"]
    assert _pv(pl)["anchorRef"] == _pv(pf)["anchorRef"]


# ── transport switching / fallback ────────────────────────────────────────

FAKE_DC_JS = """() => {
  window.__dc = {
    readyState: 'open',
    bufferedAmount: 0,
    send(d) { this.sentCount = (this.sentCount || 0) + 1; this.lastFrame = d; },
    close() {
      if (this.readyState === 'closed') return;
      this.readyState = 'closed';
      if (this.onclose) this.onclose();
    },
    onopen: null, onclose: null, onmessage: null,
  };
  window.PairController.attachDataChannel(window.__dc);
}"""


def test_dc_close_falls_back_to_server_ws(devs):
    """Dead webrtc-dc must fall back to server-ws; committed state keeps
    converging through the control channel."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    pl.evaluate(FAKE_DC_JS)
    pf.evaluate(FAKE_DC_JS)
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.transport === 'webrtc-dc'",
            timeout=15000)

    # Leader sends still ride the control channel — convergence holds.
    s0 = _pv(pl)["spreadId"]
    pl.keyboard.press("ArrowLeft")
    pl.wait_for_function("(s) => window.PairedView.state().spreadId !== s", arg=s0)
    _synced(pl, pf)

    # Kill both data channels — the session degrades back to server-ws.
    pl.evaluate("() => window.__dc.close()")
    pf.evaluate("() => window.__dc.close()")
    for p in (pl, pf):
        p.wait_for_function(
            "() => window.PairController.state.transport === 'server-ws'",
            timeout=15000)

    s0 = _pv(pf)["spreadId"]
    pf.keyboard.press("ArrowRight")          # follower: prev spread
    pf.wait_for_function("(s) => window.PairedView.state().spreadId !== s", arg=s0)
    _synced(pl, pf)


# ── version incompatibility → ended + update notice ───────────────────────

def test_foreign_protocol_version_ends_with_update_notice(devs):
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    # Inject a foreign-version inbound frame on the follower's socket.
    pf.evaluate(
        "() => window.__wsConns[0].onmessage("
        "{data: JSON.stringify({v: 2, type: 'STATE'})})")
    pf.wait_for_function(
        "() => window.PairController.state.endReason === 'incompatible'",
        timeout=15000)
    # Sync stopped, paired rendering torn down, the update notice surfaced.
    pf.wait_for_function(
        "() => !(window.PairedView && window.PairedView.state"
        " && window.PairedView.state().active)")
    expect(pf.locator("#toast")).to_contain_text("再読み込み")


# ── pick resolve failure → error toast, no silent dead tap ────────────────

def test_open_work_resolve_failure_shows_error_toast(devs):
    """A leader pick whose PageRef can't resolve (folder absent from the
    tree AND /api/images 404s) used to be dropped silently — a dead tap
    with zero feedback. It must surface an error toast and send no wire op."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    before = pl.evaluate("() => window.__wsLog.length")
    pl.evaluate(
        "() => window.ViewerNavigation.request("
        "{type:'openWork', folder:'no_such_folder_xyz', via:'tile'})")
    expect(pl.locator("#toast")).to_contain_text("作品を開けませんでした")
    sent = pl.evaluate(
        "(b) => window.__wsLog.slice(b)"
        ".filter(f => f && f.type === 'OPEN_WORK').length", before)
    assert sent == 0


def test_open_work_send_failure_shows_error_toast(devs):
    """A pick while the link is down used to be dropped silently (sendIntent
    false, record only). No queueing — the tap surfaces an error toast so
    the user knows to retry once reconnected."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    _kill_ws(pl)                       # dead and unable to reconnect —
    # a live resume retry would let sendIntent succeed and drop the toast.
    pl.wait_for_function(
        "() => window.PairController.state.status !== 'connected'",
        timeout=15000)
    pl.evaluate(
        "() => window.ViewerNavigation.request("
        "{type:'openWork', folder:'simple_manga', via:'tile'})")
    expect(pl.locator("#toast")).to_contain_text("作品を開けませんでした")


def test_server_error_frame_shows_error_toast(devs):
    """A pick that fails server-side (resolve timeout, oversize manifest,
    vanished work) is broadcast as an ERROR frame to both members. The
    follow-up STATE re-arms 'selecting' but nothing else told the picker —
    the error event must surface a toast or the tap still looks dead."""
    pl, pf = devs
    _open(pl, "long", "p005.png")
    _pair_now(pl, pf)

    sid = pl.evaluate("() => window.PairController.state.sessionId")
    for pg in (pl, pf):
        pg.evaluate(
            "(s) => window.__wsConns[0].onmessage("
            "{data: JSON.stringify({v: 1, type: 'ERROR', sessionId: s,"
            " code: 'timeout'})})", sid)
        expect(pg.locator("#toast")).to_contain_text("作品を開けませんでした")
