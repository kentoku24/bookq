"""Browse-list scroll mirror in paired mode — UI_SYNC end-to-end.

Two real browser contexts over the real ``/ws/reader-sync`` transport.
While the leader browses the work/folder list (session phase 'selecting'),
``browse/pairSync.js`` on each device relays its own ``{path, scrollTop,
clientHeight, scrollHeight, viewMode}`` as ephemeral UI_SYNC frames; the
peer applies them under the progress-mirror invariant — same scroll
progress on both sides:

    progress = scrollTop / (scrollHeight - clientHeight)
    own.scrollTop = peerProgress * own maxScrollTop

Mapping by progress (not px) keeps both devices at the same fraction of
the list even when the tile grid's column count differs across screen
widths (the tablet-divergence fix). A frame without ``scrollH`` falls
back to the legacy px transform (``followerTop = top + viewH``).

Covered: follower sidebar auto-open + path/scroll adoption, progress
convergence with unequal viewport heights AND unequal tile column counts,
bidirectional scroll AND bidirectional folder nav, leader-close disarm
(follower returns to the shared reader), leader-search suspend, follower
work pick = LEAVE + solo, the legacy no-scrollH fallback, and the absence
of a send/apply echo storm.
"""

import sys
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).parent))
from test_reader_sync_integration import (  # noqa: E402
    _dev_page, _open, _pair_now, _cstate, _pv, _sent,
)

_SC = "document.getElementById('sidebar-scroll')"
_SB = "document.getElementById('sidebar')"


def _devs_diff_heights(browser, server):
    """Two 'devices' with DIFFERENT viewport heights — same tile column
    count (equal scrollHeight) but unequal maxScrollTop, so progress and
    px mappings predict different positions."""
    ctx_l, pl = _dev_page(browser, server,
                          viewport={"width": 390, "height": 620})
    ctx_f, pf = _dev_page(browser, server,
                          viewport={"width": 390, "height": 460})
    return ctx_l, pl, ctx_f, pf


def _devs_diff_widths(browser, server):
    """Two 'devices' with DIFFERENT viewport widths — the tile grid lays
    out with different column counts (2 vs 6), so scrollHeight itself
    differs: the tablet-divergence case this change fixes."""
    ctx_l, pl = _dev_page(browser, server,
                          viewport={"width": 390, "height": 620})
    ctx_f, pf = _dev_page(browser, server,
                          viewport={"width": 900, "height": 620})
    return ctx_l, pl, ctx_f, pf


def _scroll(pg):
    return pg.evaluate(f"() => ({_SC}).scrollTop")


def _view_h(pg):
    return pg.evaluate(f"() => ({_SC}).clientHeight")


def _scroll_h(pg):
    return pg.evaluate(f"() => ({_SC}).scrollHeight")


def _set_scroll(pg, top):
    pg.evaluate(f"([t]) => ({_SC}).scrollTop = t", [top])


def _sidebar_open(pg):
    return pg.evaluate(f"() => ({_SB}).classList.contains('open')")


def _browse_path(pg):
    return pg.evaluate("() => window.currentBrowsePath")


def _ui_syncs(pg):
    return _sent(pg, {"UI_SYNC"})


def _start_browse(pl, pf, timeout=20000):
    """Leader ☰ -> selecting on both -> follower's mirrored sidebar open.

    Retry: a stale 'reading'-phase commit landing in the window between the
    sidebar opening and the 'selecting' STATE arriving can re-close it via
    applyPairedCommit -> enterPairStrip -> closeSidebar (pre-existing race,
    unrelated to the mirror). Re-tapping ☰ — as a user would — re-issues the
    browse intent and converges once the settle traffic drains.
    """
    deadline = time.time() + timeout / 1000.0
    while True:
        if not _sidebar_open(pl):
            pl.eval_on_selector("#menu-btn", "el => el.click()")
        try:
            pl.wait_for_function(
                "() => document.getElementById('sidebar')"
                ".classList.contains('open')", timeout=4000)
            pl.wait_for_function(
                "() => window.PairController.state.phase === 'selecting'",
                timeout=4000)
            break
        except Exception:
            if time.time() > deadline:
                raise
    pf.wait_for_function(
        "() => window.PairController.state.phase === 'selecting'",
        timeout=timeout)
    pf.wait_for_function(
        "() => document.getElementById('sidebar').classList.contains('open')",
        timeout=timeout)


def _geom(pg):
    """{top, viewH, scrollH} of the device's browse scroller."""
    return {"top": _scroll(pg), "viewH": _view_h(pg),
            "scrollH": _scroll_h(pg)}


def _expected_top(src, dst):
    """Map src's scroll progress onto dst's scroll range — the invariant."""
    s, d = _geom(src), _geom(dst)
    smax = s["scrollH"] - s["viewH"]
    dmax = max(0.0, d["scrollH"] - d["viewH"])
    if smax <= 0:
        return 0.0
    return min(1.0, s["top"] / smax) * dmax


def _wait_follower_offset(pl, pf, timeout=10000):
    """follower's scroll progress converges to the leader's."""
    pl.wait_for_function(
        "() => !!window.__pairBrowseSync", timeout=timeout)
    pf.wait_for_function(
        "() => !!window.__pairBrowseSync", timeout=timeout)
    # converge: sample leader's current progress, then wait for follower to
    # land on the same progress mapped onto its own scroll range.
    deadline = time.time() + timeout / 1000.0
    lt = ft = expected = 0
    while time.time() < deadline:
        lt = _scroll(pl)
        ft = _scroll(pf)
        expected = _expected_top(pl, pf)
        if abs(ft - expected) <= 2:
            return lt, ft, expected
        time.sleep(0.05)
    raise AssertionError(
        f"follower scrollTop {ft} never reached leader progress "
        f"(expected {expected})")


def test_mirror_open_adopts_leader_progress(browser, server):
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        assert not _sidebar_open(pf)

        _start_browse(pl, pf)

        # The leader sits on the root list; the follower mirrors path and
        # the leader's scroll progress on its own scroll range.
        assert _browse_path(pf) == _browse_path(pl)
        lt, ft, expected = _wait_follower_offset(pl, pf)
        assert ft >= 0 and expected >= 0
        assert _ui_syncs(pl), "leader must emit UI_SYNC"
        assert pf.evaluate("() => window.__pairBrowseSync.unlocked") is True
        # the mirrored sidebar is fully interactive (tiles exist to tap)
        assert pf.locator("#tile-grid .tile").count() == \
            pl.locator("#tile-grid .tile").count()
    finally:
        ctx_l.close(); ctx_f.close()


def test_leader_scroll_tracks_progress(browser, server):
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        for top in (150, 420, 60):
            _set_scroll(pl, top)
            lt, ft, expected = _wait_follower_offset(pl, pf)
            assert lt == top
            assert ft == pytest.approx(expected, abs=2), \
                f"follower must mirror leader progress: {ft} vs {expected}"
    finally:
        ctx_l.close(); ctx_f.close()


def test_follower_scroll_drives_leader_progress(browser, server):
    """Bidirectional: a follower-originated scroll moves the leader too —
    the leader lands on the same scroll progress."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        fmax = _scroll_h(pf) - _view_h(pf)
        target_f = min(fmax - 10, _view_h(pl) + 300)  # inside the range
        _set_scroll(pf, target_f)
        pf.wait_for_function(
            f"() => Math.abs(({_SC}).scrollTop - {target_f}) <= 2",
            timeout=5000)
        # leader converges to the follower's progress on its own range
        expected = _expected_top(pf, pl)
        pl.wait_for_function(
            f"() => Math.abs(({_SC}).scrollTop - {expected}) <= 2",
            timeout=10000)
        assert _ui_syncs(pf), "follower must emit UI_SYNC back to the leader"
    finally:
        ctx_l.close(); ctx_f.close()


def test_folder_nav_and_viewmode_propagate_bidirectionally(browser, server):
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        # leader drills into 'group' — follower navigates to the same level.
        pl.eval_on_selector(
            "#tile-grid .tile[data-path='group']", "el => el.click()")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.currentBrowsePath === 'group'", timeout=10000)

        # follower drills into 'series' — the leader follows to 'group' first
        # (its nav is relative), so drive the follower back to root then into
        # 'series' to keep the shared level deterministic.
        pf.eval_on_selector("#browse-header", "el => el.click()")   # back: group -> root
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.currentBrowsePath === null", timeout=10000)
        pf.eval_on_selector(
            "#tile-grid .tile[data-path='series']", "el => el.click()")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.currentBrowsePath === 'series'", timeout=10000)

        # display mode: leader tile -> list via the ⋯menu radio; the JS
        # .click() reaches the item's own listener even while #header-menu
        # is hidden.
        pl.eval_on_selector("#menu-view-list", "el => el.click()")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.viewMode === 'list'", timeout=10000)
        assert pf.evaluate(
            "() => document.getElementById('tile-grid').classList"
            ".contains('list-mode')")
    finally:
        ctx_l.close(); ctx_f.close()


def test_leader_close_disarms_and_follower_returns_to_reader(browser, server):
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        pl.evaluate("() => window.closeSidebar({explicit: true})")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'reading'",
                timeout=15000)
        pf.wait_for_function(
            "() => !document.getElementById('sidebar')"
            ".classList.contains('open')",
            timeout=10000)
        # the shared spread is back in front on both devices
        assert _pv(pl)["active"] is True and _pv(pf)["active"] is True
        assert _pv(pl)["spreadId"] == _pv(pf)["spreadId"]
    finally:
        ctx_l.close(); ctx_f.close()


def test_follower_browse_open_seeds_mirror_to_leader(browser, server):
    """member-drive: the follower can be the browse opener — the leader's
    list mirrors open even though the fixed legacy seed was leader-only."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)

        pf.keyboard.press("f")
        pf.wait_for_function(
            "() => document.getElementById('sidebar').classList.contains('open')",
            timeout=10000)
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'selecting'"
                " && window.PairController.state.browse === true",
                timeout=15000)
        pl.wait_for_function(
            "() => document.getElementById('sidebar').classList.contains('open')",
            timeout=10000)
        assert _ui_syncs(pf), "follower opener must seed the first mirror frame"
    finally:
        ctx_l.close(); ctx_f.close()


def test_follower_change_work_survives_state_echo(browser, server):
    """Regression: the selecting echo for the follower's own 作品変更 is a
    same-display no-op and must not rebuild the reader over the open list."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)

        assert pf.evaluate("() => window.PairController.changeWork()") is True
        pf.wait_for_function(
            "() => document.getElementById('sidebar').classList.contains('open')",
            timeout=10000)
        pf.wait_for_function(
            "() => window.PairController.state.phase === 'selecting'"
            " && window.PairController.state.browse === true",
            timeout=15000)
        pf.wait_for_timeout(500)   # let the echo/apply microtasks land
        assert _sidebar_open(pf)
        assert pf.locator("#tile-grid .tile").count() > 0
    finally:
        ctx_l.close(); ctx_f.close()


def test_follower_close_ends_shared_browse_on_both_sides(browser, server):
    """Either member can close the single shared browse: the follower's
    explicit close also closes the leader opener's list and restores reading."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        pf.evaluate("() => window.closeSidebar({explicit: true})")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'reading'"
                " && window.PairController.state.browse === false",
                timeout=15000)
            p.wait_for_function(
                "() => !document.getElementById('sidebar')"
                ".classList.contains('open')",
                timeout=10000)
        assert _pv(pl)["active"] is True and _pv(pf)["active"] is True
    finally:
        ctx_l.close(); ctx_f.close()


def test_explicit_close_while_peer_suspended_still_ends_browse(browser, server):
    """paused masks selecting in the derived phase, but the orthogonal browse
    flag still lets the active member end shared browse while the peer is away."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        pf.evaluate("() => window.PairController.client.setActivity('suspended')")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'paused'"
                " && window.PairController.state.browse === true",
                timeout=15000)

        pl.evaluate("() => window.closeSidebar({explicit: true})")
        pl.wait_for_function(
            "() => window.PairController.state.browse === false",
            timeout=15000)
        assert any(
            f.get("type") == "SET_ACTIVITY"
            and (f.get("payload") or {}).get("endBrowse") is True
            for f in _sent(pl, {"SET_ACTIVITY"})
        ), "explicit close must reach the wire even while phase=paused"

        pf.evaluate("() => window.PairController.client.setActivity('active')")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'reading'"
                " && window.PairController.state.browse === false",
                timeout=15000)
    finally:
        ctx_l.close(); ctx_f.close()


def test_query_sort_suspends_mirror(browser, server):
    """Leader typing a query stops its scroll relay — the follower keeps the
    last mirrored level (the sorted order is local-only, so scroll positions
    would not correspond across devices)."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        pl.eval_on_selector(
            "#search-input",
            "el => { el.value='manga'; el.dispatchEvent(new Event('input')); }")
        pl.wait_for_function(
            "() => window.BrowseMatchSort && window.BrowseMatchSort.isActive()",
            timeout=10000)
        ft0 = _scroll(pf)
        fp0 = _browse_path(pf)
        # the leader's sorted list scrolls — nothing may reach the follower
        _set_scroll(pl, 500)
        time.sleep(1.2)
        assert _scroll(pf) == ft0
        assert _browse_path(pf) == fp0
        # clearing the query re-enables the relay on the leader's next render
        pl.eval_on_selector(
            "#search-input",
            "el => { el.value=''; el.dispatchEvent(new Event('input')); }")
        pl.wait_for_function(
            "() => !window.BrowseMatchSort.isActive()",
            timeout=10000)
        _set_scroll(pl, 90)
        lt, ft, expected = _wait_follower_offset(pl, pf)
        assert ft == pytest.approx(expected, abs=2)
    finally:
        ctx_l.close(); ctx_f.close()


def test_apply_echo_does_not_reemit(browser, server):
    """A remote apply must not echo back: after convergence the follower's
    UI_SYNC send count stays flat."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        n0 = len(_ui_syncs(pf))
        _set_scroll(pl, 260)
        _wait_follower_offset(pl, pf)
        # settle past the 400ms suppression window + 120ms trail — the applied
        # position must not re-emit at all (one-shot tolerance would mask a
        # broken echo guard).
        time.sleep(0.7)
        assert len(_ui_syncs(pf)) == n0, \
            f"echo storm: follower sent {len(_ui_syncs(pf))} frames " \
            f"after applying a remote scroll"
    finally:
        ctx_l.close(); ctx_f.close()


def test_follower_work_pick_commits_shared_work(browser, server):
    """member-drive: a follower tile tap is a shared OPEN_WORK commit — the
    pair stays bound, both readers open the picked work, and the shared list
    closes on both sides."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        pf.eval_on_selector(
            "#tile-grid .tile[data-path='simple_manga']", "el => el.click()")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.currentFolder === 'simple_manga'"
                " && window.PairController.state.phase === 'reading'"
                " && window.PairController.state.status === 'connected'"
                " && window.PairController.state.browse === false",
                timeout=15000)
            p.wait_for_function(
                "() => !document.getElementById('sidebar')"
                ".classList.contains('open')",
                timeout=10000)
            assert p.evaluate(
                "() => !!(window.PairedView && window.PairedView.state"
                " && window.PairedView.state().active)")
            assert p.evaluate("() => window.images.length") == 5
    finally:
        ctx_l.close(); ctx_f.close()


def test_work_pick_never_replays_previous_manifest_during_first_apply(browser, server):
    """The commit application's own programmatic close is not a browse-cancel:
    it must not replay the held pre-pick manifest inside the first apply.
    READY/reading traffic later converges back to the new work, which is why
    this records the display channel itself instead of only the final state."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.browse === true",
                timeout=15000)

        # Prove the pre-pick display commit is really being held before the
        # work selection. A duplicate open is idempotent server-side but still
        # advances the committed STATE revision; pairClient invokes the
        # controller apply for that revision before notifying. Because the
        # sidebar is open, the controller must hold it rather than call the
        # display channel. Without this oracle the regression below could pass
        # vacuously on a run where no commit was held.
        pf.evaluate(
            """() => {
              const vn = window.ViewerNavigation;
              const orig = vn.applyCommittedState;
              window.__applyLog = [];
              vn.applyCommittedState = function (snap, manifest, o) {
                window.__applyLog.push(manifest && manifest.folder);
                return orig(snap, manifest, o);
              };
            }""")
        rev0 = pf.evaluate("() => window.PairController.state.revision")
        pl.evaluate(
            """() => {
              const st = window.PairController.state;
              const ws = (window.__wsConns || [])
                .find((w) => w.readyState === WebSocket.OPEN);
              ws.send(JSON.stringify({
                v: 1, requestId: 'dup-open-' + Math.random(),
                sessionId: st.sessionId, workEpoch: st.workEpoch,
                baseRevision: st.revision, type: 'SET_ACTIVITY',
                payload: {state: 'selecting'},
              }));
            }""")
        pf.wait_for_function(
            "(r) => window.PairController.state.revision > r",
            arg=rev0, timeout=15000)
        assert pf.evaluate("() => window.__applyLog.length") == 0, \
            "the duplicate-open echo must be held while shared browse is open"

        pf.eval_on_selector(
            "#tile-grid .tile[data-path='simple_manga']", "el => el.click()")
        pf.wait_for_function(
            "() => window.currentFolder === 'simple_manga'"
            " && window.PairController.state.phase === 'reading'"
            " && window.PairController.state.browse === false",
            timeout=15000)
        folders = pf.evaluate("() => window.__applyLog")
        assert folders, "the picked commit must reach the display channel"
        assert "long" not in folders,             f"first apply reverted to the previous manifest: {folders}"
        assert folders[0] == "simple_manga"
    finally:
        ctx_l.close(); ctx_f.close()


# ── Deterministic single-page drives (no real pair; fake controller state) ──


def _solo_armed(pg, role):
    """Arm the mirror module on a plain page: patch PairController.state with
    a mutable fake + spy on sendUiSync, then drive a 'selecting' state."""
    return pg.evaluate(
        """([role]) => {
          const pbs = window.__pairBrowseSync;
          window.__uiSent = [];
          window.PairController.sendUiSync = (p) => {
            window.__uiSent.push(JSON.parse(JSON.stringify(p)));
            return true;
          };
          window.__fakeState = {status: 'idle'};
          Object.defineProperty(window.PairController, 'state',
            {configurable: true, get: () => window.__fakeState});
          window.__arm = (over) => {
            window.__fakeState = Object.assign({
              status: 'active', sessionId: 'S', phase: 'selecting', role,
              presence: {A: {status: 'connected', role: 'leader'},
                         B: {status: 'connected', role: 'follower'}},
            }, over);
            pbs.onState(window.__fakeState);
          };
          window.__disarm = () => {
            window.__fakeState = {status: 'idle'};
            pbs.onState(window.__fakeState);
          };
          window.__arm();
          return pbs.armed;
        }""", [role])


def test_presence_change_forces_resend(browser, server):
    """A presence-sig change re-emits the current position even when nothing
    scrolled — a reconnecting peer's missed frames get resent."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        pg.evaluate("() => window.openSidebar()")
        assert _solo_armed(pg, "leader") is True
        n0 = pg.evaluate("() => window.__uiSent.length")
        assert n0 >= 1, "leader arm-edge must emit its position"
        # follower link flaps -> presence sig changes -> forced resend of an
        # otherwise-identical (deduped) payload
        pg.evaluate(
            """() => window.__arm({presence: {
                 A: {status: 'connected', role: 'leader'},
                 B: {status: 'connecting', role: 'follower'}}})""")
        pg.evaluate("() => window.__pairBrowseSync.flush()")
        assert pg.evaluate("() => window.__uiSent.length") == n0 + 1
    finally:
        ctx.close()


def test_stale_pending_frame_dropped_on_rearm(browser, server):
    """A frame stashed while disarmed expires: re-arming after the TTL must
    not yank the user to a stale folder/position."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert _solo_armed(pg, "follower") is True
        pg.evaluate("() => window.__disarm()")
        # the shell opens the sidebar during initial browse restore — put it
        # in the closed state a real follower (which opened a work) has
        pg.evaluate("() => window.closeSidebar()")
        # in-flight frame stashes on disarm — backdate past the 2s TTL
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: 'group', top: 100, viewH: 500,
                  scrollH: 3000},
                 Date.now() - 5000)""")
        pg.evaluate("() => window.__arm()")
        time.sleep(0.3)
        assert _browse_path(pg) is None
        assert not _sidebar_open(pg)
        # a fresh stash still applies on arm — TTL isn't overly aggressive
        pg.evaluate("() => window.__disarm()")
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: 'series', top: 50, viewH: 500,
                  scrollH: 3000})""")
        pg.evaluate("() => window.__arm()")
        pg.wait_for_function(
            "() => window.currentBrowsePath === 'series'", timeout=5000)
        assert _sidebar_open(pg)
    finally:
        ctx.close()


def test_remote_nav_updates_url_and_scroll_positions(browser, server):
    """Remote folder nav keeps local URL state truthful (replaceState —
    no extra history entry) and preserves the departing level's scroll
    position exactly like local navigateToFolder does."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert _solo_armed(pg, "follower") is True
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 0, viewH: 500,
                  scrollH: 3000})""")
        pg.wait_for_function(
            "() => document.getElementById('sidebar')"
            ".classList.contains('open')", timeout=5000)
        # user sits at a scrolled root position, then the peer navigates
        sat = pg.evaluate(
            f"() => {{ ({_SC}).scrollTop = 123; return ({_SC}).scrollTop; }}")
        assert sat > 0
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: 'group', top: 0, viewH: 500,
                  scrollH: 3000})""")
        pg.wait_for_function(
            "() => window.currentBrowsePath === 'group'", timeout=5000)
        assert pg.evaluate("() => location.hash") == "#/browse/group"
        # departing root position was stored under the same key local nav uses
        assert pg.evaluate(
            "() => window.scrollPositions[window.getScrollKey(null)]") == sat
    finally:
        ctx.close()


def test_user_closed_sidebar_stays_closed_until_next_arm(browser, server):
    """If the follower user closes the mirrored sidebar, incoming frames
    still apply state but never re-open it during the same arm."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert _solo_armed(pg, "follower") is True
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 0, viewH: 500})""")
        pg.wait_for_function(
            "() => document.getElementById('sidebar')"
            ".classList.contains('open')", timeout=5000)
        # user closes it (Esc / menu) — those gestures call
        # closeSidebar({explicit:true}), and the intent marker is what
        # distinguishes a user close from the many programmatic ones.
        pg.evaluate("() => window.closeSidebar({explicit: true})")
        pg.wait_for_function(
            "() => window.__pairBrowseSync.userClosed === true",
            timeout=5000)
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 80, viewH: 500})""")
        time.sleep(0.3)
        assert not _sidebar_open(pg)
        # state still applies — this frame carries NO scrollH, so it goes
        # through the legacy px fallback (follower transform top + viewH)
        assert _scroll(pg) == 580
        # a new arm clears the flag — mirroring resumes normally
        pg.evaluate("() => window.__disarm()")
        pg.evaluate("() => window.__arm()")
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 20, viewH: 500})""")
        pg.wait_for_function(
            "() => document.getElementById('sidebar')"
            ".classList.contains('open')", timeout=5000)
    finally:
        ctx.close()


def test_programmatic_close_does_not_suppress_auto_open(browser, server):
    """A programmatic close (work commit, wire browse close, reader restore)
    is not a user choice: the next mirror frame must auto-open again."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert _solo_armed(pg, "follower") is True
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 0, viewH: 500})""")
        pg.wait_for_function(
            "() => document.getElementById('sidebar')"
            ".classList.contains('open')", timeout=5000)
        # programmatic close — no explicit intent, as a commit/wire close does
        pg.evaluate("() => window.closeSidebar()")
        pg.wait_for_function(
            "() => document.getElementById('sidebar')"
            ".classList.contains('open') === false", timeout=5000)
        time.sleep(0.2)
        assert pg.evaluate(
            "() => window.__pairBrowseSync.userClosed") is False
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 40, viewH: 500})""")
        pg.wait_for_function(
            "() => document.getElementById('sidebar')"
            ".classList.contains('open')", timeout=5000)
    finally:
        ctx.close()


def test_clamped_remote_position_is_not_echoed(browser, server):
    """A progress beyond 1.0 clamps scrollTop; the clamped value must never
    echo back — the peer's reverse transform would drag it upward."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert _solo_armed(pg, "follower") is True
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 1e7, viewH: 500,
                  scrollH: 2000})""")
        pg.wait_for_function(
            "() => document.getElementById('sidebar')"
            ".classList.contains('open')", timeout=5000)
        max_top = pg.evaluate(
            f"() => ({_SC}).scrollHeight - ({_SC}).clientHeight")
        pg.wait_for_function(
            f"() => Math.abs(({_SC}).scrollTop - {max_top}) <= 2",
            timeout=5000)
        pg.evaluate("() => window.__pairBrowseSync.flush()")
        assert pg.evaluate("() => window.__uiSent.length") == 0, \
            "clamped remote position must not echo back"
        # a genuine user scroll away from the held position DOES send
        pg.evaluate(f"() => ({_SC}).scrollTop = {max_top - 50}")
        pg.evaluate("() => window.__pairBrowseSync.flush()")
        sent = pg.evaluate("() => window.__uiSent")
        assert len(sent) == 1
        assert sent[0]["top"] == pytest.approx(max_top - 50, abs=2)
    finally:
        ctx.close()


def test_shell_watchdog_marks_healthy_and_stale(browser, server):
    """Deploy-consistency watchdog: a page running this deploy's full shell
    reports healthy; deleting any marker the new html requires reports stale
    (the new-html + old-js mix that killed pair browse-sync after #122)."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert pg.evaluate("() => window.__shellStale()") is False
        # Each marker independently — delete one, check, restore before the
        # next case so a later assert can't pass on an earlier deletion.
        assert pg.evaluate(
            "() => { const f = window.openSidebar; delete window.openSidebar;"
            "        const r = window.__shellStale();"
            "        window.openSidebar = f; return r; }"
        ) is True
        assert pg.evaluate(
            "() => { const b = window.BOOKQ_BROWSE_SYNC;"
            "        window.BOOKQ_BROWSE_SYNC = false;"
            "        const r = window.__shellStale();"
            "        window.BOOKQ_BROWSE_SYNC = b; return r; }"
        ) is True
        assert pg.evaluate(
            "() => { const b = window.BOOKQ_BROWSE_SYNC_API;"
            "        window.BOOKQ_BROWSE_SYNC_API = undefined;"
            "        const r = window.__shellStale();"
            "        window.BOOKQ_BROWSE_SYNC_API = b; return r; }"
        ) is True
        assert pg.evaluate(
            "() => { const b = window.BOOKQ_SIDEBAR_TRANSITION_API;"
            "        window.BOOKQ_SIDEBAR_TRANSITION_API = undefined;"
            "        const r = window.__shellStale();"
            "        window.BOOKQ_SIDEBAR_TRANSITION_API = b; return r; }"
        ) is True
        assert pg.evaluate(
            "() => { const f = window.PairController.sendUiSync;"
            "        window.PairController.sendUiSync = undefined;"
            "        const r = window.__shellStale();"
            "        window.PairController.sendUiSync = f; return r; }"
        ) is True
        assert pg.evaluate(
            "() => { const b = window.BOOKQ_UI_SYNC_V2;"
            "        window.BOOKQ_UI_SYNC_V2 = false;"
            "        const r = window.__shellStale();"
            "        window.BOOKQ_UI_SYNC_V2 = b; return r; }"
        ) is True
        # 新 app.js はローカル検索 (matchSort) 前提 — 旧 app.js が SWR で
        # 残ると SearchFacets.doSearch 不在で検索が死ぬので検出対象。
        assert pg.evaluate(
            "() => { const b = window.BOOKQ_LOCAL_SEARCH;"
            "        window.BOOKQ_LOCAL_SEARCH = false;"
            "        const r = window.__shellStale();"
            "        window.BOOKQ_LOCAL_SEARCH = b; return r; }"
        ) is True
        # spread.js is SWR like the rest of the shell — a stale copy under
        # new app.js lacks padChapterSpacers and loadImages would throw on
        # any cross-chapter open (#441 review).
        assert pg.evaluate(
            "() => { const f = window.padChapterSpacers;"
            "        delete window.padChapterSpacers;"
            "        const r = window.__shellStale();"
            "        window.padChapterSpacers = f; return r; }"
        ) is True
        # everything restored — back to healthy
        assert pg.evaluate("() => window.__shellStale()") is False

        # Repair must prune only .js entries — '/', offline.html, css and
        # icons stay so an offline boot still has a shell to boot from.
        # (TEST_MODE skips SW registration, so seed the shell cache directly.)
        pg.evaluate(
            "() => caches.open('bookq-shell-v2').then(c => Promise.all(["
            "  '/', '/static/offline.html', '/static/style.css',"
            "  '/static/app.js', '/static/browse/pairSync.js',"
            "  '/static/icons/icon-192.png'"
            "].map(u => c.add(u))))"
        )
        pg.evaluate("() => window.__shellDropStaleJs()")
        kept = pg.evaluate(
            "() => caches.open('bookq-shell-v2').then(c => c.keys())"
            "      .then(rs => rs.map(r => new URL(r.url).pathname))"
        )
        assert "/" in kept
        assert "/static/offline.html" in kept
        assert "/static/style.css" in kept
        assert "/static/icons/icon-192.png" in kept
        assert not any(p.endswith(".js") for p in kept), kept
    finally:
        ctx.close()


def test_remote_stream_over_suppression_sends_no_echo(browser, server):
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        n0 = len(_ui_syncs(pf))
        for top in (120, 200, 300, 240):
            _set_scroll(pl, top)
            time.sleep(0.15)
        _wait_follower_offset(pl, pf)
        time.sleep(0.6)
        assert len(_ui_syncs(pf)) == n0, \
            f"follower echoed remote applies: {len(_ui_syncs(pf))} frames"
    finally:
        ctx_l.close(); ctx_f.close()


def test_follower_direct_input_beats_incoming_remote(browser, server):
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        sc = "document.getElementById('sidebar-scroll')"
        pf.evaluate(
            f"() => {{ ({sc}).dispatchEvent(new PointerEvent('pointerdown',"
            " {bubbles: true, isPrimary: true, pointerId: 1,"
            " pointerType: 'touch'}));"
            f" ({sc}).dispatchEvent(new Event('touchstart',"
            " {bubbles: true})); }")
        st0 = _scroll(pf)
        _set_scroll(pl, 300)
        time.sleep(0.8)
        assert _scroll(pf) == st0, \
            "remote must not move the list while the follower holds a finger"
        pf.evaluate(
            f"() => {{ ({sc}).dispatchEvent(new Event('touchend',"
            " {bubbles: true}));"
            f" ({sc}).dispatchEvent(new PointerEvent('pointerup',"
            " {bubbles: true, isPrimary: true, pointerId: 1,"
            " pointerType: 'touch'})); }")
        time.sleep(0.7)
        _set_scroll(pl, 140)
        _wait_follower_offset(pl, pf)
    finally:
        ctx_l.close(); ctx_f.close()


def test_leader_reversal_converges_without_snap(browser, server):
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        _set_scroll(pl, 600)
        time.sleep(0.3)
        _set_scroll(pl, 80)
        deadline = time.time() + 2.0
        saw_follow = False
        while time.time() < deadline:
            sm = pf.evaluate("() => window.__pairBrowseSync.smoothing")
            if sm and sm["active"]:
                saw_follow = True
                break
            time.sleep(0.02)
        assert saw_follow, \
            "reversal must retarget through the follow animation, not snap"
        _wait_follower_offset(pl, pf)
    finally:
        ctx_l.close(); ctx_f.close()


def test_list_mode_remote_scroll_stays_immediate(browser, server):
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        pl.eval_on_selector("#menu-view-list", "el => el.click()")
        for p in (pl, pf):
            p.wait_for_function("() => window.viewMode === 'list'",
                                timeout=10000)
        _set_scroll(pl, 20)
        deadline = time.time() + 1.0
        while time.time() < deadline:
            sm = pf.evaluate("() => window.__pairBrowseSync.smoothing")
            assert not (sm and sm["active"]), \
                "list-mode remote must stay an immediate apply"
            time.sleep(0.02)
        _wait_follower_offset(pl, pf)
    finally:
        ctx_l.close(); ctx_f.close()


def test_progress_ratio_spans_unequal_column_layouts(browser, server):
    """Core scenario: phone-width leader (2 tile columns) vs tablet-width
    follower (6 columns) — scrollHeights differ, so only a progress map
    can put the follower at the same fraction of the list."""
    ctx_l, pl, ctx_f, pf = _devs_diff_widths(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        assert _scroll_h(pl) != _scroll_h(pf), \
            "precondition: column counts must differ across widths"
        assert _scroll_h(pf) - _view_h(pf) > 0, \
            "precondition: follower must actually have a scroll range — " \
            "otherwise expected==0 and the test proves nothing"
        for top in (120, 400, 250):
            _set_scroll(pl, top)
            lt, ft, expected = _wait_follower_offset(pl, pf)
            assert lt == top
            assert ft == pytest.approx(expected, abs=2)
            # px copy would land elsewhere — this is what the fix prevents
            if abs(expected - (top + _view_h(pl))) > 4:
                assert ft != pytest.approx(top + _view_h(pl), abs=2)
    finally:
        ctx_l.close(); ctx_f.close()


def test_ui_sync_payload_carries_scroll_height(browser, server):
    """Outbound frames must carry the sender's scrollHeight — it is what
    lets the peer map progress instead of copying px."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        pg.evaluate("() => window.openSidebar()")
        assert _solo_armed(pg, "leader") is True
        sent = pg.evaluate("() => window.__uiSent")
        assert sent, "leader arm-edge must emit its position"
        assert sent[-1]["scrollH"] == pytest.approx(_scroll_h(pg), abs=1)
        assert sent[-1]["viewH"] == pytest.approx(_view_h(pg), abs=1)
    finally:
        ctx.close()


def test_ui_sync_pred_reaches_the_wire(browser, server):
    """#262: pairSync produces `pred` (fling-endpoint estimate) but the old
    sendUiSync whitelist dropped it, so the peer never saw it — production
    silently degraded to measured-only follow while unit fakes passed.
    Drive the REAL sendUiSync on a paired leader and assert pred appears
    in its outbound WS frame (the __wsLog send-spy records egress, so this
    IS the wire; relay forwarding is verbatim — pairing suite)."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        n0 = pl.evaluate("() => window.__wsLog.length")
        ok = pl.evaluate(
            "() => window.PairController.sendUiSync("
            "  {view: 'browse', path: null, top: 300, viewH: 460, pred: 900})")
        assert ok is True
        pl.wait_for_function(
            f"() => window.__wsLog.slice({n0}).some("
            "  f => f.type === 'UI_SYNC' && f.payload && f.payload.pred === 900)",
            timeout=5000)
    finally:
        ctx_l.close(); ctx_f.close()


def test_legacy_frame_without_scrollh_uses_px_transform(browser, server):
    """Mixed-version guard: a frame carrying no scrollH (old client, or a
    device whose sendUiSync can't carry it) falls back to the legacy px
    transform on BOTH roles — mixed pairs stay symmetric."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert _solo_armed(pg, "follower") is True
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 100, viewH: 500})""")
        # follower legacy: top + viewH
        pg.wait_for_function(
            f"() => Math.abs(({_SC}).scrollTop - 600) <= 2", timeout=5000)

        # re-arm as leader — same no-scrollH frame maps to top - own viewH
        pg.evaluate("() => window.__arm({role: 'leader'})")
        pg.evaluate("() => window.openSidebar()")
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 1000, viewH: 500})""")
        expected = 1000 - _view_h(pg)
        pg.wait_for_function(
            f"() => Math.abs(({_SC}).scrollTop - {expected}) <= 2",
            timeout=5000)
    finally:
        ctx.close()


def test_mixed_shell_falls_back_to_symmetric_legacy(browser, server):
    """new pairSync + old pairClient (SWR asset mix): the device can't put
    scrollH on the wire, so it must NOT apply the progress transform either
    — both directions degrade to legacy px, keeping the pair symmetric."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        pg.evaluate("() => window.BOOKQ_UI_SYNC_V2 = false")
        pg.evaluate("() => window.openSidebar()")
        assert _solo_armed(pg, "leader") is True
        # own sends carry no scrollH — the peer will treat them as legacy
        sent = pg.evaluate("() => window.__uiSent")
        assert sent and "scrollH" not in sent[-1]
        # a scrollH-bearing remote frame is still applied via legacy px —
        # NOT progress, or the two directions would diverge ~1 screen/turn
        pg.evaluate("() => window.__arm({role: 'follower'})")
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 100, viewH: 500,
                  scrollH: 4000})""")
        pg.wait_for_function(
            f"() => Math.abs(({_SC}).scrollTop - 600) <= 2", timeout=5000)
    finally:
        ctx.close()


def test_resize_remaps_last_remote_position(browser, server):
    """Local resize changes own maxTop — while the applied position is still
    remote-owned (hold alive), the last peer frame is remapped onto the new
    geometry instead of leaving the progress mismatched."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert _solo_armed(pg, "follower") is True
        pg.evaluate(
            """() => window.__pairBrowseSync.applyRemote(
                 {view: 'browse', path: null, top: 500, viewH: 500,
                  scrollH: 2500})""")
        pg.wait_for_function(
            "() => document.getElementById('sidebar')"
            ".classList.contains('open')", timeout=5000)
        # prog = 500 / (2500-500) = 0.25 -> top = 0.25 * own maxTop
        m0 = _scroll_h(pg) - _view_h(pg)
        pg.wait_for_function(
            f"() => Math.abs(({_SC}).scrollTop - {0.25 * m0}) <= 2",
            timeout=5000)
        # taller viewport -> clientHeight grows -> maxTop shrinks -> the
        # same px would be a *larger* progress; re-apply pulls us back to
        # the peer's 0.25 on the new geometry
        pg.set_viewport_size({"width": 390, "height": 620})
        pg.wait_for_function(
            "() => document.getElementById('sidebar-scroll')"
            ".clientHeight > 0", timeout=5000)
        m1 = _scroll_h(pg) - _view_h(pg)
        assert m1 < m0, "viewport growth must shrink maxTop"
        pg.wait_for_function(
            f"() => Math.abs(({_SC}).scrollTop - {0.25 * m1}) <= 2",
            timeout=5000)
    finally:
        ctx.close()


def test_mirror_needs_tree_level_scrollable(browser, server):
    """Precondition guard: the fixture's root level must actually scroll at
    the small viewports used here — otherwise the offset tests above can
    silently prove nothing."""
    ctx, pg = _dev_page(browser, server,
                        viewport={"width": 390, "height": 460})
    try:
        pg.wait_for_selector(".tile")
        assert _scroll_h(pg) > _view_h(pg), \
            "root tile list is not scrollable at 390x460 — fixture changed?"
    finally:
        ctx.close()


def test_follower_explicit_close_survives_stale_reject_snapshot(browser, server):
    """A2 regression: a REJECT snapshot is a complete STATE-shaped snapshot.
    After the follower receives one, capability detection must not flap off —
    its explicit close still reaches the wire as endBrowse."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        # Observe the protocol-level REJECT before racing the explicit close.
        pf.evaluate("""() => {
          const ws = window.__wsConns[0];
          const old = ws.onmessage;
          window.__staleRejectSeen = false;
          ws.onmessage = (ev) => {
            try {
              const f = JSON.parse(ev.data);
              if (f.type === 'REJECT' && f.reason === 'stale_revision') {
                window.__staleRejectSeen = true;
              }
            } catch (e) {}
            return old.call(ws, ev);
          };
        }""")
        st = pf.evaluate("() => window.PairController.state")
        sid = st["sessionId"]
        pf.evaluate(
            "([sid, epoch]) => window.__wsConns[0].send(JSON.stringify({"
            "v:1, requestId:'stale-goto', sessionId:sid, workEpoch:epoch,"
            "baseRevision:0, type:'GOTO', payload:{page:{folder:'long',name:'p001.png'}}"
            "}))",
            [sid, st["workEpoch"]],
        )
        pf.wait_for_function("() => window.__staleRejectSeen === true", timeout=10000)

        pf.evaluate("() => window.closeSidebar({explicit: true})")
        pf.wait_for_function(
            "() => window.PairController.state.browse === false",
            timeout=15000)
        assert any(
            f.get("type") == "SET_ACTIVITY"
            and (f.get("payload") or {}).get("endBrowse") is True
            for f in _sent(pf, {"SET_ACTIVITY"})
        ), "explicit close after a stale-reject snapshot must still send endBrowse"
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'reading'"
                " && window.PairController.state.browse === false",
                timeout=15000)
    finally:
        ctx_l.close(); ctx_f.close()


def _hold_inbound(pg):
    """Queue the pair socket's inbound frames until _release_inbound()."""
    pg.evaluate("""() => {
      const ws = window.__wsConns.find(w => w.readyState === WebSocket.OPEN);
      const deliver = ws.onmessage;
      const held = window.__heldInbound = [];
      ws.onmessage = (ev) => { held.push(ev); };
      window.__releaseInbound = () => {
        ws.onmessage = deliver;
        held.splice(0).forEach((ev) => deliver.call(ws, ev));
      };
    }""")


def _release_inbound(pg):
    pg.evaluate("() => window.__releaseInbound()")


def test_simultaneous_member_opens_use_server_serialized_opener(browser, server):
    """A5 contract: both members may open on different local paths at once;
    the first SET_ACTIVITY serialized by the server owns the browse generation
    and its path seeds the shared mirror.

    "At once" means neither member has seen the other's open yet. Two
    back-to-back evaluates do not guarantee that: the first open's mirror
    can land on the second page before its evaluate runs, which then
    overwrites the mirrored path without rendering or sending anything — a
    state no user gesture produces, and one that lasts until that page next
    scrolls or re-renders. Holding inbound frames across both opens makes
    the overlap certain.
    """
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)

        for p in (pl, pf):
            _hold_inbound(p)
        # Follower first, so a winner picked by role (the legacy leader-seeds
        # rule) cannot pass for one picked by server order. The leader opens
        # once the server has answered the follower — an answer both pages
        # still hold unread.
        open_at = (
            "(path) => { window.currentBrowsePath = path;"
            " window.openSidebar({explicit: true, source: 'user'}); }")
        pf.evaluate(open_at, "series")
        pf.wait_for_function(
            "() => window.__heldInbound.some((ev) => {"
            " const f = JSON.parse(ev.data);"
            " return f.type === 'STATE' && f.browse === true; })",
            timeout=15000)
        pl.evaluate(open_at, "group")
        for p in (pl, pf):
            opens = [f for f in _sent(p, {"SET_ACTIVITY"})
                     if f["payload"].get("state") == "selecting"]
            assert len(opens) == 1, "both members must request the open"
            assert p.evaluate("() => window.PairController.state.browse") is False
        for p in (pl, pf):
            _release_inbound(p)

        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'selecting'"
                " && window.PairController.state.browse === true"
                " && !!window.PairController.state.browseOpener",
                timeout=15000)

        sl = pl.evaluate("() => window.PairController.state")
        sf = pf.evaluate("() => window.PairController.state")
        assert sl["browseOpener"] == sf["browseOpener"] == sf["memberId"], \
            "the first serialized open must own the generation"
        assert sl["browseGeneration"] == sf["browseGeneration"] >= 1

        for p in (pl, pf):
            p.wait_for_function(
                "() => window.currentBrowsePath === 'series'", timeout=15000)
        assert _ui_syncs(pf), "server-elected opener must seed the mirror"
    finally:
        ctx_l.close(); ctx_f.close()


def test_programmatic_close_and_visibility_return_do_not_end_browse(browser, server):
    """A6 negative browser coverage: a non-explicit sidebar close and a
    suspend/active visibility round-trip are liveness/UI events only — neither
    may synthesize endBrowse nor close the server-side shared browse."""
    ctx_l, pl, ctx_f, pf = _devs_diff_heights(browser, server)
    try:
        _open(pl, "long", "p005.png")
        _pair_now(pl, pf)
        _start_browse(pl, pf)
        _wait_follower_offset(pl, pf)

        pf.evaluate("() => window.closeSidebar()")  # programmatic: no explicit flag
        pf.wait_for_timeout(300)
        assert not any(
            f.get("type") == "SET_ACTIVITY"
            and (f.get("payload") or {}).get("endBrowse") is True
            for f in _sent(pf, {"SET_ACTIVITY"})
        ), "programmatic close must not synthesize endBrowse"
        for p in (pl, pf):
            assert p.evaluate("() => window.PairController.state.browse") is True

        pf.evaluate("() => window.PairController.client.setActivity('suspended')")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'paused'"
                " && window.PairController.state.browse === true",
                timeout=15000)
        pf.evaluate("() => window.PairController.client.setActivity('active')")
        for p in (pl, pf):
            p.wait_for_function(
                "() => window.PairController.state.phase === 'selecting'"
                " && window.PairController.state.browse === true",
                timeout=15000)
        assert not any(
            f.get("type") == "SET_ACTIVITY"
            and (f.get("payload") or {}).get("endBrowse") is True
            for f in _sent(pf, {"SET_ACTIVITY"})
        ), "visibility return must remain liveness-only"
    finally:
        ctx_l.close(); ctx_f.close()
