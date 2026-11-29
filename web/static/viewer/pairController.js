/* dual-reader viewer composition — S09 (#84).
 *
 * The single integration point that glues the pairing UI, the protocol
 * client, the navigation port and the paired-view projection:
 *
 *     PairUI ⇄ PairController ⇄ PairClient ⇄ ViewerNavigation ⇄ PairedView
 *
 * Responsibilities (parent spec #75 §3.3–§3.6):
 *  - Lazily owns the PairClient — no socket exists until create()/join()/
 *    resume() actually runs, and stored credentials re-attach a member on
 *    every page boot so a reload inside the resume window rejoins the pair.
 *  - While the session is member-bound, installs the paired handler via
 *    ViewerNavigation.use(): every user intent becomes exactly one wire
 *    request through client.sendIntent(); committed STATE frames return
 *    through ViewerNavigation.applyCommittedState() → PairedView — never
 *    through request(), so a remote apply can never echo as a user intent.
 *  - Sidebar transition semantics: in the member-drive composition an
 *    explicit user open/close drives the orthogonal shared-browse control
 *    plane through SidebarUI events. The older leader-only pause/resume
 *    reading of sidebar close remains only as the legacy/mixed-pair
 *    fallback; it is not the end-state authority model.
 *  - Session end (leave/END/reject/expiry) restores the solo handler,
 *    tears paired rendering down and drops every subscription/listener.
 */
(function () {
  'use strict';

  var CREDS_KEY = 'bookq.readerSync.v1';
  var SENT_CAP = 200;

  var _client = null;
  var _subs = [];            // PairUI subscribers (unsub via returned fn)
  var _eventSubs = [];       // client event subscribers (ui-sync relay etc.)
  var _navUnuse = null;      // installed ViewerNavigation handler's unuse()
  var _sideObs = null;       // legacy MutationObserver fallback on #sidebar class
  var _sideOpen = null;      // last observed .open state in that fallback
  var _sideListener = null;  // semantic sidebar-transition listener
  var _openWorkSent = false; // leader bootstrap OPEN_WORK already dispatched
  var _selIssued = false;    // a SET_ACTIVITY selecting is outstanding
  var _wireBrowse = null;    // last authoritative shared-browse bool (member-drive)
  var _sawJoinReq = false;   // boolean-only legacy client auto-approve edge
  var _lastAutoJoinReq = null; // memberId auto-approval dedupe
  var _heldCommit = null;    // newest suppressed commit while a member browses
  var _pendingCommit = null; // newest commit held while visibility is pending
  var _lastApply = null;     // newest committed args, for display re-arm
  var _appliedKey = null;    // display key of the newest APPLIED commit
  var _applyDepth = 0;       // re-entrancy guard around committed display applies
  var _resolveGen = 0;       // generation guard for async page resolution
  var _sent = [];            // intent audit log (tests: 1 op = 1 request)

  function _VN() { return globalThis.ViewerNavigation; }
  function _PV() { return globalThis.PairedView; }

  function _paired(st) {
    var p = st && st.presence;
    return !!p && Object.keys(p).length >= 2;
  }

  /* Member-bound && alive — the window where user movement is a wire op.
   * 'error'/'ended' are terminal surfaces, 'idle' means no session. */
  function _memberBound(st) {
    return !!st && !!st.sessionId && st.status !== 'idle' &&
           st.status !== 'ended' && st.status !== 'error';
  }

  function _sidebarOpen() {
    var el = typeof document !== 'undefined' &&
             document.getElementById('sidebar');
    return !!(el && el.classList && el.classList.contains('open'));
  }

  /* Committed display applies are re-entrant in the synchronous-transition
   * shell: enterPairStrip programmatically closes the sidebar, and that
   * close event returns to this controller before the new manifest's apply
   * has finished. The depth guard lets the close handler tell that internal
   * close apart from a user cancel without reintroducing source inference. */
  function _applyDisplay(snap, manifest, o) {
    _applyDepth++;
    try {
      return _VN().applyCommittedState(snap, manifest, o);
    } finally {
      _applyDepth--;
    }
  }

  /* ── FolderVisibility gates (hidden top-level roots) ──
   * No socket opens before the settings judgment resolves (create/join/
   * connect/resume and the _boot rejoin all wait on ready()); a picked or
   * committed work whose root is hidden in normal mode is denied locally —
   * the pair is left and the user lands on the top list via the shared
   * redirectHiddenToTop. Module absent (stale-shell mix) ⇒ everything
   * passes through as before; the watchdog repairs. */

  function _visReady() {
    try {
      var FV = window.FolderVisibility;
      if (FV && typeof FV.ready === 'function') {
        return Promise.resolve(FV.ready());
      }
    } catch (e) { /* fall through */ }
    return Promise.resolve();
  }

  /* Send-side judgment for an intent folder — same convention as the solo
   * navigation guards: while the first judgment is still loading, don't
   * deny (the navigation layer queues instead). */
  function _visBlocksFolder(folder) {
    var FV = window.FolderVisibility;
    // positive hidden のみ拒否 — error/unknown では通さない対象を
    // 「非表示扱い」にしない（ナビ層がキューするのと同じ約束）。
    return !!(FV && FV.readyState !== 'loading' && !FV.showAll &&
              typeof FV.isHidden === 'function' && folder &&
              FV.isHidden(folder));
  }

  function _denyHiddenWork() {
    try {
      if (typeof window.redirectHiddenToTop === 'function') {
        window.redirectHiddenToTop();
      }
    } catch (e) { /* denial must never throw back into the client */ }
  }

  /* ── committed-state sink ── */

  /* Drive authority for this client/mode. The new client surface exposes
   * `canDrive` (trust-aware). Only a stale pre-trust pairClient shell has
   * no such field — a rolled-back server still yields a boolean because the
   * new pairClient infers legacy member trust when the server omits it —
   * `undefined` there means the legacy surface, whose authority is purely
   * role-based, so fall back to `role === 'leader'` rather than dead-ending
   * every drive action or bailing picks to solo. An explicit boolean
   * `false` is the new client genuinely denying drive and never falls back. */
  function _driveAllowed(st) {
    if (!st) return false;
    if (typeof st.canDrive === 'boolean') return st.canDrive;
    return st.role === 'leader';
  }

  /* What the display actually shows for a commit — phase/presence flaps
   * (selecting/active/paused activity echoes) don't move it, but a work
   * pick or a remote turn does. */
  function _displayKey(snap) {
    if (!snap) return '';
    return [snap.manifestVersion, snap.spreadId, snap.offset,
            snap.leaderSide].join('|');
  }

  /* May this client/mode be holding a shared-browse echo behind the open
   * list? `localRole` is the role of THIS member (never the commit's
   * origin): legacy mode lets only the leader drive that list. In
   * member-drive mode the snapshot's explicit browse bit is the authority
   * that the list is a shared surface — except during the open roundtrip:
   * after we issue SET_ACTIVITY selecting and before the browse:true STATE
   * lands, every snap still carries the bit false, so the bit alone would
   * deny the hold exactly while the user is opening the list. `selIssued`
   * covers that window; it clears on the wire close edge and on local
   * close, so it cannot outlive the shared browse itself. Guests never
   * hold that echo. */
  function _mayHoldSharedBrowseEcho(localRole, memberDrive, trust, browseOpen, selIssued) {
    // Only an explicit guest is denied. A pre-trust server never emits trust
    // and an old pairClient never infers it, so absent trust is the legacy
    // case where every member was full — treating it as guest denial would
    // strip the legacy leader of echo-holding in the mixed-shell direction
    // (new controller + old pairClient).
    if (trust === 'guest') return false;
    if (memberDrive === true) return browseOpen === true || selIssued === true;
    return localRole === 'leader';
  }

  function _applyCommitted(snap, manifest, o) {
    // A committed work whose root is hidden in normal mode is never
    // applied — the pair is released before any image renders, and the
    // denial records nothing in _lastApply/_heldCommit so the sidebar-close
    // replay paths cannot resurrect it.
    var FV = window.FolderVisibility;
    if (FV && !FV.showAll &&
        (FV.readyState === 'loading' || !FV.hasSnapshot)) {
      // 判定不能（idle/loading/error・snapshot 無し — guardPath の pending
      // と同じ条件）— 適用も拒否もせず最新 1 件だけ保持する。ready /
      // readonly への遷移エッジで retryPendingCommit がこの同じ経路へ戻し、
      // hidden かどうかはその時点で再評価される。
      _pendingCommit = {snap: snap, manifest: manifest, o: o};
      return;
    }
    if (FV && FV.readyState !== 'loading' &&
        typeof FV.committedFolderHidden === 'function' &&
        FV.committedFolderHidden(manifest, snap)) {
      _denyHiddenWork();
      return;
    }
    _lastApply = {snap: snap, manifest: manifest, o: o};
    var stNow = _client ? _client.state : null;
    var memberDrive = !!(stNow && stNow.memberDrive === true);
    var mayHoldSharedBrowseEcho = _mayHoldSharedBrowseEcho(
      o && o.role, memberDrive, stNow && stNow.trust,
      !!(snap && snap.browse === true), _selIssued);
    if (mayHoldSharedBrowseEcho && _sidebarOpen() &&
        _displayKey(snap) === _appliedKey) {
      // A member is browsing the shared-work list: an echo that changes
      // nothing on screen must not rip the grid away — hold it; the
      // newest held commit replays on close. This has to key on display
      // state, not phase: a dead member pins the derived phase at
      // 'paused' even while the member selects, so a peer-away STATE
      // would otherwise apply, re-enter the torn-down pair strip and
      // slam the sidebar shut. Real display moves (work pick, remote
      // turn) still apply immediately and close the list.
      _heldCommit = _lastApply;
      return;
    }
    // This commit is being applied rather than held. Any older held commit
    // is causally superseded now; keeping it would let the programmatic
    // close inside enterPairStrip replay the previous work into the middle
    // of this apply.
    _heldCommit = null;
    var ret = _applyDisplay(snap, manifest, o);
    _appliedKey = _displayKey(snap);
    return ret;
  }

  /* ── sidebar transitions: user browse intent enters/leaves the control plane ── */

  function _legacyLeaderCloseEndsBrowse(st, selectionIssued) {
    return !!(st && st.role === 'leader' &&
              (selectionIssued || st.phase === 'selecting'));
  }

  /* Consume one semantic transition. `explicit` is immutable provenance
   * captured at the producer, so the display replay below cannot overwrite
   * or race it the way the old mutable close token could. */
  function _handleSidebarTransition(open, explicit) {
    var st = _client ? _client.state : null;
    if (!_memberBound(st) || !_paired(st)) return;
    if (open) {
      // Only a direct user open foregrounds shared selection. Mirror,
      // restore, teardown and wire-driven opens are all programmatic — an
      // ephemeral receipt must never flip the pair into explicit shared
      // browse by itself.
      if (!explicit) return;
      var mayOpen = _driveAllowed(st);
      var wireOpen = _browseOpenOnWire(st);
      var precommit = st.phase === 'selecting' && !st.spreadId;
      if (mayOpen && !_selIssued && !wireOpen && !precommit) {
        // Only a real wire send counts as outstanding — a socket-drop
        // local look must not make a later close emit endBrowse. The
        // pre-pair launcher is not shared browse either: before the first
        // committed work the derived phase is already selecting, and both
        // tabs can still have their local folder list open.
        _selIssued = _client.setActivity('selecting') === true;
      }
      return;
    }
    // Re-arm the shared display first, then resume the session — covers
    // cancel-after-browse on the leader and any member whose local browse
    // tore the paired strip down without a commit landing. A close emitted
    // by enterPairStrip itself is internal to an in-progress commit apply,
    // not a cancel; replaying there would nest the previous manifest inside
    // the new one (the synchronous event has no microtask delay to hide it).
    var pv = _PV();
    if (_applyDepth === 0 && _heldCommit) {
      var c = _heldCommit;
      _heldCommit = null;
      try {
        _applyDisplay(c.snap, c.manifest, c.o);
        _appliedKey = _displayKey(c.snap);
      } catch (e) { /* display replays are best-effort */ }
    } else if (_applyDepth === 0 && _lastApply && pv &&
               typeof pv.isActive === 'function' && !pv.isActive()) {
      var d = _lastApply;
      try {
        _applyDisplay(d.snap, d.manifest, d.o);
        _appliedKey = _displayKey(d.snap);
      } catch (e2) { /* idem */ }
    }
    if (st.memberDrive === true) {
      // New close semantics: active/suspended alone never end shared
      // browse. Only an explicit local close gesture carries endBrowse;
      // programmatic closes (mirror disarm, work pick, navigation) do not.
      // An explicit member close emits endBrowse unconditionally: the
      // server close is idempotent, so conditioning on the locally
      // observed browse/open-request state can only drop a real user
      // intent — a mirror auto-open can precede the browse:true STATE,
      // and a close in that window would otherwise leave the server-side
      // open standing exactly when the user is rejecting it (Hickey).
      if (explicit && _driveAllowed(st)) {
        _selIssued = false;
        _client.setActivity('active', {endBrowse: true});
      } else {
        _selIssued = false;
      }
    } else if (_legacyLeaderCloseEndsBrowse(st, _selIssued)) {
      // Mixed-capability fallback: preserve the legacy leader-close
      // meaning exactly, because the old peer has no endBrowse concept.
      _selIssued = false;
      _client.setActivity('active');
    }
  }

  function _sidebarTransitionsComposed() {
    try {
      return window.BOOKQ_SIDEBAR_TRANSITION_API >= 1 &&
        !!(window.SidebarUI && window.SidebarUI.apiVersion >= 1);
    } catch (e) {
      return false;
    }
  }

  function _ensureSidebarBridge() {
    if (typeof document === 'undefined') return;
    if (_sidebarTransitionsComposed()) {
      // Composition can only improve while deferred scripts finish loading:
      // if an early state notification installed the partial-shell observer
      // before app.js published its marker, retire that approximation as soon
      // as the synchronous provenance channel is actually available.
      if (_sideObs) {
        try { _sideObs.disconnect(); } catch (e) { /* idempotent */ }
        _sideObs = null;
        _sideOpen = null;
      }
      if (!_sideListener) {
        _sideListener = function (e) {
          var d = e && e.detail;
          if (!d) return;
          _handleSidebarTransition(d.open === true, d.explicit === true);
        };
        window.addEventListener('bookq:sidebar-transition', _sideListener);
      }
      return;
    }
    if (_sideListener || _sideObs) return;
    // Partial-SWR fallback only: an old app.js mutates classes without
    // provenance. member-drive is composition-gated off there, so this
    // observer preserves legacy role semantics until the watchdog repairs
    // the script set. It is never installed in the consistent shell.
    if (typeof MutationObserver !== 'function') return;
    var el = document.getElementById('sidebar');
    if (!el) return;
    _sideOpen = el.classList.contains('open');
    _sideObs = new MutationObserver(function () {
      var open = el.classList.contains('open');
      if (open === _sideOpen) return;
      _sideOpen = open;
      // Legacy provenance approximation: opens are user-visible browse
      // intent; closes are treated as programmatic for member-drive purposes
      // (legacy close authority does not use the explicit bit).
      _handleSidebarTransition(open, open);
    });
    _sideObs.observe(el, {attributes: true, attributeFilter: ['class']});
  }

  function _dropSidebarBridge() {
    if (_sideListener) {
      try { window.removeEventListener('bookq:sidebar-transition', _sideListener); }
      catch (e) { /* idempotent */ }
      _sideListener = null;
    }
    if (_sideObs) {
      try { _sideObs.disconnect(); } catch (e) { /* idempotent */ }
      _sideObs = null;
    }
    _sideOpen = null;
  }

  /* ── paired navigation handler ── */

  /* Leave the pair, then run the intent as the solo operation it became.
   * Used for follower picks (spec: follower work change = LEAVE + solo) and
   * as the safety valve when the session is already gone. */
  function _bailToSolo(intent) {
    _uninstallNav();
    if (_client) { try { _client.leave(); } catch (e) { /* idempotent */ } }
    return _VN().request(intent);   // re-enters the default (solo) handler
  }

  function _browseOpenOnWire(st) {
    return !!(st && (st.memberDrive === true
      ? st.browse === true
      : st.phase === 'selecting'));
  }

  /* The one non-data drive intent: browsing the work list. */
  function _driveBrowse(via) {
    // A sidebar user-open reaches here immediately after its synchronous
    // transition event already issued the same SET_ACTIVITY. The open is
    // server-idempotent, but one gesture must not put two opens on the wire;
    // _selIssued is the same-gesture dedupe. Do not use the derived phase as
    // proof of an already-open browse here: in compatibility mode the
    // pre-commit no-work state is also selecting, and skipping on that basis
    // would swallow the leader's first explicit changeWork.
    if (!_selIssued) {
      var ok = _client ? _client.sendIntent({type: 'browse'}) : false;
      _record({type: 'browse', via: via}, ok);
      _selIssued = _selIssued || ok;
    }
    if (typeof window.returnToBrowse === 'function') {
      try { window.returnToBrowse(); } catch (e) { /* browse is local */ }
    }
    return true;
  }

  /* The current displayed page as a PageRef — skips spacer cells. */
  function _currentPageRef() {
    var imgs = window.images || [];
    var i = typeof window.currentIdx === 'number' ? window.currentIdx : 0;
    for (var d = 0; d < imgs.length; d++) {
      var lo = i - d, hi = i + d;
      if (lo >= 0) {
        var a = imgs[lo];
        if (a && !a.isSpacer && typeof a.name === 'string') {
          return {folder: a.folder, name: a.name};
        }
      }
      if (d > 0 && hi < imgs.length) {
        var b = imgs[hi];
        if (b && !b.isSpacer && typeof b.name === 'string') {
          return {folder: b.folder, name: b.name};
        }
      }
      if (lo < 0 && hi >= imgs.length) break;
    }
    return null;
  }

  /* Chapter-page names for a leaf folder — the same precedence catalog.py's
   * _chapter_pages applies server-side: leaf folders list all children,
   * mixed folders list image children only. */
  function _treeNames(folder) {
    var node = (window.getNodeAt && folder) ? window.getNodeAt(folder) : null;
    var OC = window.OfflineCore || {};
    if (!node || !Array.isArray(node.children)) return null;
    if (OC.folderHasOnlyImages && OC.folderHasOnlyImages(node)) {
      return node.children.map(function (c) { return c.name; });
    }
    if (OC.folderHasImages && OC.folderHasImages(node)) {
      return node.children
        .filter(function (c) { return c.type === 'image'; })
        .map(function (c) { return c.name; });
    }
    return null;
  }

  function _pickRef(folder, names) {
    if (!names || !names.length) return null;
    var idx = 0;
    try {
      var saved = window.ReadingProgress && window.ReadingProgress.get
        ? window.ReadingProgress.get(folder) : null;
      if (saved && typeof saved.page === 'number' && saved.page > 0) {
        idx = Math.min(saved.page, names.length - 1);
      }
    } catch (e) { /* resume is best-effort */ }
    return {folder: folder, name: names[idx]};
  }

  /* Resolve the initial PageRef for a leader OPEN_WORK: the saved resume
   * point inside that chapter when one exists, else its first page. The
   * tree answers synchronously; a fetch covers paths the tree lacks. */
  function _resolveInitialPageRef(folder, done) {
    var names = _treeNames(folder);
    if (names) { done(_pickRef(folder, names)); return; }
    var _cf = (window.Connectivity && window.Connectivity.fetch) || fetch;
    _cf(globalThis.BookqApi.imagesUrl(folder))
      .then(function (r) { if (!r.ok) throw new Error(String(r.status)); return r.json(); })
      .then(function (list) {
        done(globalThis.BookqApi.imagesOf(list) ? _pickRef(folder, globalThis.BookqApi.imagesOf(list)) : null);
      })
      .catch(function () { done(null); });
  }

  function _driveOpenWork(intent) {
    var gen = ++_resolveGen;
    function emit(page) {
      // A leader pick of a hidden work (incl. one whose root was hidden
      // while the async page-ref resolve was in flight) never reaches the
      // wire — same denial as the solo pick, and _sent stays clean.
      if (_visBlocksFolder(intent.folder)) {
        _denyHiddenWork();
        return true;
      }
      if (!page || typeof page.folder !== 'string' ||
          typeof page.name !== 'string') {
        _record({type: 'openWork', via: intent.via, folder: intent.folder,
                 page: page || null}, false);
        // The resolve failed (fetch error / vanished tree node) — without
        // feedback the tap looks dead, exactly like the old silent picks.
        if (typeof window.showErrorToast === 'function') {
          window.showErrorToast('作品を開けませんでした');
        }
        return false;
      }
      var ok = _client && _client.sendIntent({
        type: 'openWork', folder: intent.folder, page: page,
      });
      _record({type: 'openWork', via: intent.via, folder: intent.folder,
               page: page}, ok);
      // Dropped (link not open / pair torn down mid-tap): no queueing —
      // a delayed open would surprise the user, so surface it instead.
      if (!ok && typeof window.showErrorToast === 'function') {
        window.showErrorToast('作品を開けませんでした');
      }
      return ok;
    }
    if (intent.page) return emit(intent.page);
    _resolveInitialPageRef(intent.folder, function (ref) {
      if (gen === _resolveGen) emit(ref);
    });
    return true;   // consumed — the async resolve decides the wire op
  }

  function _navHandler(intent) {
    var st = _client ? _client.state : null;
    if (!_memberBound(st) || !st.role) return _bailToSolo(intent);
    switch (intent && intent.type) {
      case 'turn': case 'goto': case 'setOffset': {
        var ok = _client.sendIntent(intent);
        _record(intent, ok);
        if (!ok && intent.type === 'turn' && intent.via === 'swipe' &&
            typeof window.viewerSnapTo === 'function') {
          // Dropped (e.g. mid-reconnect): the drag must not strand the
          // strip away from the committed page — bounce back to current.
          try { window.viewerSnapTo(window.currentIdx, false); }
          catch (e) { /* visual only */ }
        }
        return ok;
      }
      case 'openWork':
        // 通常モードでの禁止作品 pick — wire に出さず同期を解除してトップへ。
        // (_driveOpenWork re-checks at emit time for the async resolve.)
        if (_visBlocksFolder(intent.folder)) {
          _denyHiddenWork();
          return true;
        }
        if (_driveAllowed(st)) {
          return _driveOpenWork(intent);
        }
        return _bailToSolo(intent);
      case 'browse':
        if (_driveAllowed(st)) {
          return _driveBrowse(intent.via);
        }
        // Legacy follower browsing is a local look at the list — the pair
        // stays (a work PICK is what releases it); the next commit pulls the
        // shared display back in front. Mirrors the solo browse case.
        _record({type: 'browse', via: intent.via, local: true}, true);
        if (typeof window.returnToBrowse === 'function') {
          try { window.returnToBrowse(); } catch (e) { /* local only */ }
        }
        return true;
      default:
        return false;
    }
  }

  function _installNav() {
    if (_navUnuse || !_VN() || typeof _VN().use !== 'function') return;
    _navUnuse = _VN().use(_navHandler);
  }

  function _uninstallNav() {
    if (!_navUnuse) return;
    try { _navUnuse(); } catch (e) { /* idempotent */ }
    _navUnuse = null;
  }

  /* ── session lifecycle ── */

  /* Pair established with no shared work: the leader opens its current
   * book as the session's first manifest — the shared spread then contains
   * the leader's current PageRef (parent spec §3.3). */
  function _maybeBootstrapWork(st) {
    if (_openWorkSent || !st || st.role !== 'leader' ||
        st.phase !== 'selecting' || st.manifestVersion) return;
    var folder = window.currentFolder;
    var page = _currentPageRef();
    // Opening the sidebar ran returnToBrowse() and cleared the live reader
    // before pairing could bind — the last-read snapshot carries the book
    // the leader was on, so the pair opens it instead of landing on an
    // empty 'selecting'. Only falls back for THAT work's page.
    if ((!folder || !page) && window.lastReaderPos) {
      var snap = window.lastReaderPos;
      if (!folder && typeof snap.workFolder === 'string') folder = snap.workFolder;
      if (!page && snap.workFolder === folder &&
          typeof snap.folder === 'string' && typeof snap.name === 'string') {
        page = {folder: snap.folder, name: snap.name};
      }
    }
    if (typeof folder !== 'string' || !folder || !page) return;
    // The open book is a hidden root in normal mode — never send it as the
    // shared work; deny like a solo open of the same folder.
    if (_visBlocksFolder(folder)) { _denyHiddenWork(); return; }
    var ok = _client.sendIntent({type: 'openWork', folder: folder, page: page,
                                 auto: true});
    _record({type: 'openWork', via: 'pair-bootstrap', folder: folder,
             page: page}, ok);
    // A dropped send (transient link loss) retries on the next state notify.
    _openWorkSent = !!ok;
  }

  function _teardown() {
    _uninstallNav();
    _openWorkSent = false;
    _selIssued = false;
    _wireBrowse = null;
    _heldCommit = null;
    _pendingCommit = null;
    _lastApply = null;
    _appliedKey = null;
    _resolveGen++;
    _dropSidebarBridge();
    try {
      var pv = _PV();
      if (pv && typeof pv.leave === 'function') pv.leave();
    } catch (e) { /* teardown must never throw into the client */ }
  }

  function _onClientState(st) {
    var browseExplicit = !!(st && (st.memberDrive === true ||
        st.browse === true || (st.browseGeneration || 0) > 0));
    if (browseExplicit) {
      // Track the authoritative shared-browse boolean independently of the
      // derived phase and independently of the current capability
      // intersection. A RESUME downgrade closes browse and loses memberDrive
      // in the same STATE; the additive browse:false+generation encoding is
      // what lets that close reach this handler. The closeSidebar call is
      // deliberately programmatic (no explicit marker), so it cannot echo
      // endBrowse.
      var browseNow = st.browse === true;
      if (_wireBrowse === true && !browseNow) {
        _selIssued = false;
        if (_sidebarOpen() && typeof window.closeSidebar === 'function') {
          try { window.closeSidebar(); } catch (e) { /* best-effort */ }
        }
      }
      _wireBrowse = browseNow;
    } else {
      _wireBrowse = null;
      // Legacy mixed-pair fallback keeps the old phase-derived meaning.
      if (st && st.phase !== 'selecting') _selIssued = false;
    }
    // Auto-approve (#114): a JOIN reaching the leader is answered at once —
    // there is no manual approve step in the UI. Edge-triggered so a pending
    // request yields exactly one APPROVE; client.approve() is idempotent for
    // explicit/programmatic callers.
    var hasReq = !!(st && st.joinRequest && st.role === 'leader');
    if (hasReq && _client) {
      var joinReqId = st.joinRequestMemberId || null;
      var fresh = joinReqId ? joinReqId !== _lastAutoJoinReq : !_sawJoinReq;
      if (fresh) _client.approve().catch(function () { /* wire outcome lands via REJECT/STATE */ });
      if (joinReqId) _lastAutoJoinReq = joinReqId;
    } else {
      _lastAutoJoinReq = null;
    }
    _sawJoinReq = hasReq;
    var bound = _memberBound(st) && _paired(st);
    if (bound && !_navUnuse) {
      _installNav();
      _ensureSidebarBridge();
    } else if (!bound && _navUnuse) {
      _uninstallNav();
    }
    if (!bound && (_sideObs || _sideListener)) {
      _dropSidebarBridge();
      _heldCommit = null;
      _pendingCommit = null;
      _appliedKey = null;
      _wireBrowse = null;
    }
    if (bound) _maybeBootstrapWork(st);
    _notify();
  }

  function _onClientEvent(e) {
    if (e && e.type === 'error' && e.reason === 'load_cancelled') {
      // Follower removal invalidates an uncommitted leader load server-side.
      // The session survives in lifecycle mode, so the bootstrap latch must
      // re-arm; otherwise the replacement follower is approved into a
      // selecting session that can never receive the initial OPEN_WORK.
      _openWorkSent = false;
    }
    if (e && e.type === 'ended') {
      _teardown();
      if (e.reason === 'incompatible' &&
          typeof window.showErrorToast === 'function') {
        // Version skew: sync must stop; updating the shell is the remedy.
        try { window.showErrorToast('更新あり: 再読み込みで最新版が適用されます'); }
        catch (x) { /* notice is best-effort */ }
      }
    }
    if (e && e.type === 'error' &&
        typeof window.showErrorToast === 'function') {
      // Server-side load failure (timeout / not_found / size / …) or a local
      // manifest/apply error: the STATE that follows re-arms the session but
      // nothing else surfaces the failure — without this the pick still
      // looks like a dead tap, the exact class this audit removes.
      try { window.showErrorToast('作品を開けませんでした'); }
      catch (x) { /* notice is best-effort */ }
    }
    _eventSubs.slice().forEach(function (cb) {
      try { cb(e); } catch (x) { /* subscriber isolation */ }
    });
    // 'ui-sync' frames carry no state change — notifying every state
    // subscriber per scroll frame is pure waste.
    if (e && e.type === 'ui-sync') return;
    _notify();
  }

  function _pairSyncSupportsMemberDrive() {
    try {
      // member-drive is a composition property, not a pairSync property:
      // - pairSync (API>=3) consumes transition provenance plus generation semantics;
      // - app.js sidebar-transition API emits synchronous provenance — without it
      //   an explicit user close is indistinguishable from a programmatic one,
      //   endBrowse never emits, and shared browse wedges open server-side;
      // - pairClient (API>=2) forwards browseGeneration — without it the
      //   client's own frames drop server-side during explicit opens.
      // Any SWR-stale component fails the whole composition closed into
      // legacy leader-drive semantics.
      return window.BOOKQ_BROWSE_SYNC_API >= 3 &&
        window.BOOKQ_SIDEBAR_TRANSITION_API >= 1 &&
        window.BOOKQ_PAIR_CLIENT_API >= 2;
    } catch (e) {
      return false;
    }
  }

  function _ensureClient() {
    if (_client) return _client;
    if (!globalThis.PairClient ||
        typeof globalThis.PairClient.createClient !== 'function') {
      throw new Error('pairClient unavailable');
    }
    _client = globalThis.PairClient.createClient({
      // This controller implements explicit member-drive close/endBrowse,
      // but that is only half of the composition: pairSync must also
      // understand generation/open-close semantics. A stale SWR-cached
      // pairSync cannot be detected by the old boolean marker, so opt in
      // only when its versioned API marker is present. Mixed shells fail
      // closed into legacy leader-drive semantics.
      features: (function () {
        var out = [];
        // Lifecycle is independent of member-drive, but only advertise it
        // when the loaded pairClient itself exposes the new capability
        // marker; an SWR-stale client cannot apply MEMBER_EPOCH/INVITE.
        if (globalThis.PairClient.CAP_PAIR_LIFECYCLE) {
          out.push(globalThis.PairClient.CAP_PAIR_LIFECYCLE);
        }
        if (_pairSyncSupportsMemberDrive()) {
          out.push(globalThis.PairClient.CAP_MEMBER_DRIVE || 'member-drive-v1');
        }
        return out;
      })(),
      webrtc: {},                 // enable the webrtc-dc upgrade path
      applyState: _applyCommitted,
      onEvent: _onClientEvent,
    });
    _client.subscribe(_onClientState);
    return _client;
  }

  function _notify() {
    var s = api.state;
    _subs.slice().forEach(function (cb) {
      try { cb(s); } catch (e) { /* subscriber isolation */ }
    });
  }

  function _record(intent, ok) {
    _sent.push({type: intent.type, via: intent.via || null,
                folder: intent.folder, page: intent.page, ok: !!ok});
    if (_sent.length > SENT_CAP) _sent.shift();
  }

  /* Boot: a still-valid credential rejoins the pair without touching the
   * UI — the reload lands straight back on the shared spread (S07 resume).
   * No credentials ⇒ zero sockets, zero subscriptions (solo untouched). */
  function _readCreds() {
    try {
      var raw = window.sessionStorage &&
                window.sessionStorage.getItem(CREDS_KEY);
      if (!raw) return null;
      var d = JSON.parse(raw);
      return (d && d.sessionId && d.memberId && d.resumeToken) ? d : null;
    } catch (e) { return null; }
  }

  /* A closed tab leaves only the cross-tab persist record (localStorage):
   * still inside the resume window and its owner heartbeat stale ⇒ this
   * fresh tab should silently rejoin instead of landing on idle. */
  function _hasPersistedResume() {
    var PC = window.PairClient;
    if (!PC || typeof PC.peekPersistedResume !== 'function') return null;
    return PC.peekPersistedResume();
  }

  function _boot() {
    if (!_readCreds() && !_hasPersistedResume()) {
      // #157: a tombstone left by an offline leave still owes the peer its
      // LEAVE — creating the client fires the boot flush (RESUME+LEAVE on
      // a throwaway link) even though this tab itself has no session.
      try {
        var PC = window.PairClient;
        if (PC && typeof PC.peekLeaveTombstone === 'function' &&
            PC.peekLeaveTombstone()) {
          _ensureClient();
        }
      } catch (e) { /* tombstone flush is best-effort */ }
      return;
    }
    var FV = window.FolderVisibility;
    if (!FV || typeof FV.ready !== 'function') {
      // Module absent (stale shell): keep the old immediate rejoin — the
      // watchdog repairs the mixed deploy.
      try { _ensureClient().resume(); } catch (e) { /* rejoin is best-effort */ }
      return;
    }
    FV.ready().then(function () {
      // The credential rejoin waits for the settings judgment — a hidden
      // shared work is then denied by _applyCommitted before it can render.
      if (!_readCreds() && !_hasPersistedResume()) {
        return;   // a leave during the wait dropped the creds
      }
      try { _ensureClient().resume(); } catch (e) { /* rejoin is best-effort */ }
    });
  }

  /* ── public controller surface (PairUI contract + S09 additions) ── */

  var api = {
    /* Socket-opening entry points wait on FolderVisibility.ready() — no
     * socket exists before the settings judgment lands. */
    create: function () {
      return _visReady().then(function () { return _ensureClient().create(); });
    },
    join: function (code) {
      return _visReady().then(function () { return _ensureClient().join(code); });
    },
    /* Guest-access join (`/#/join/<code>?gt=<token>` deep link): same follower
     * binding as join(code) but keyed by the grant token instead of the
     * 6-digit code. Stale-shell skew: a cached old PairClient produces a
     * client without joinGuest — surface a clean rejection instead of a
     * TypeError after the caller already redeemed the invite. */
    joinGuest: function (token) {
      return _visReady().then(function () {
        var c = _ensureClient();
        if (typeof c.joinGuest !== 'function') {
          return Promise.reject(new Error('pairClient lacks joinGuest'));
        }
        return c.joinGuest(token);
      });
    },
    /* Live-or-pending pair in THIS tab — the member bind (even on an
     * 'error' surface, where _errorSt can outlive the last STATE), and
     * saved creds / a dead-owner record meaning this tab's boot rejoin
     * is still in flight. The #/join/<code> gate uses this view: a code
     * join swaps no shared cookie, so a foreign tab's heartbeat must
     * not block it — a closed tab's persist record reads 'live' for
     * RESUME_HB_STALE_MS after pagehide and would eat the link. */
    pairActiveLocal: function () {
      var st = _client ? _client.state : null;
      if (st && (st.sessionId || st.memberId)) return true;
      if (st && st.status && st.status !== 'idle' &&
          st.status !== 'ended' && st.status !== 'error') return true;
      return !!(_readCreds() || _hasPersistedResume());
    },
    /* Live-or-pending pair anywhere the origin's auth could depend on —
     * hash.js's guest-redeem gate consults it BEFORE swapping the
     * bookq_guest cookie: pairActiveLocal plus a foreign tab currently
     * heartbeating the pair (the cookie is origin-wide — another tab's
     * redeem would silently re-auth ours). */
    pairActive: function () {
      if (api.pairActiveLocal()) return true;
      var PC = window.PairClient;
      return !!(PC && typeof PC.peekActivePair === 'function' &&
                PC.peekActivePair());
    },
    /* One-tap connect: server-side MATCH — follower if a fresh session is
     * waiting, waiting leader otherwise. connect(pickId) binds a chosen
     * ambiguous candidate. Resolves {ambiguous|candidates} or
     * {unsupported} for UI fallback handling. */
    connect: function (pick) {
      return _visReady().then(function () { return _ensureClient().match(pick); });
    },
    approve: function () {
      return _client ? _client.approve() : Promise.resolve({approved: false});
    },
    reject: function () {
      return _client ? _client.reject() : Promise.resolve({rejected: false});
    },
    kick: function (memberId) {
      return _client && typeof _client.kick === 'function'
        ? _client.kick(memberId)
        : Promise.resolve({kicked: false});
    },
    resume: function () {
      return _visReady().then(function () { return _ensureClient().resume(); });
    },
    leave: function () {
      return _client ? _client.leave() : Promise.resolve({left: false});
    },
    swapSides: function () {
      return _client ? _client.swapSides() : false;
    },
    /* Member "作品変更": legacy pairs keep this leader-only; when the
     * member-drive capability intersects, either member may enter shared
     * browse. Guests remain excluded through canDrive. */
    changeWork: function () {
      var st = _client ? _client.state : null;
      if (!_memberBound(st) ||
          !(_driveAllowed(st))) return false;
      return _driveBrowse('change-work');
    },
    sendIntent: function (intent) {
      return _client ? _client.sendIntent(intent) : false;
    },
    /* Ephemeral mirrored-UI relay (browse scroll mirror). Fire-and-forget
     * boolean — the companion onEvent('ui-sync') subscription receives
     * peer frames verbatim. */
    sendUiSync: function (payload) {
      return _client && typeof _client.sendUiSync === 'function'
        ? _client.sendUiSync(payload) : false;
    },
    /* Raw client-event subscription (same shape as PairClient's onEvent
     * sink). Unlike subscribe() — which notifies with the public state —
     * this delivers events verbatim; PairBrowseSync consumes 'ui-sync'
     * frames through it. */
    onEvent: function (cb) {
      if (typeof cb !== 'function') throw new Error('subscriber must be a function');
      _eventSubs.push(cb);
      return function () {
        var i = _eventSubs.indexOf(cb);
        if (i >= 0) _eventSubs.splice(i, 1);
      };
    },
    attachDataChannel: function (dc) {
      if (_client && typeof _client.attachDataChannel === 'function') {
        _client.attachDataChannel(dc);
      }
    },
    subscribe: function (cb) {
      if (typeof cb !== 'function') throw new Error('subscriber must be a function');
      _subs.push(cb);
      return function () {
        var i = _subs.indexOf(cb);
        if (i >= 0) _subs.splice(i, 1);
      };
    },
    destroy: function () {
      _teardown();
      _subs = [];
      _eventSubs = [];
      if (_client) {
        try { _client.destroy(); } catch (e) { /* idempotent */ }
        _client = null;
      }
    },
    /* 判定 pending 中に保持した commit の再適用 — app.js の visibility
     * onChange が ready/readonly エッジで呼ぶ。保持は最新 1 件のみで、
     * deny/適用の再評価は _applyCommitted 自身が行う。 */
    retryPendingCommit: function () {
      var c = _pendingCommit;
      _pendingCommit = null;
      if (!c) return;
      try { _applyCommitted(c.snap, c.manifest, c.o); }
      catch (e) { /* replay is best-effort */ }
    },
    get client() { return _client; },
    get state() {
      return _client ? _client.state : {status: 'idle'};
    },
    _sentLog: _sent,
  };

  /* Test seam: an injected controller (test_reader_pairing_ui.py installs
   * window.PairController before defer scripts run) always wins. */
  if (window.__BOOKQ_TEST_MODE__ === 'true') {
    window.__pairCtlTest = {
      applyCommitted: _applyCommitted,
      driveAllowed: _driveAllowed,
      mayHoldSharedBrowseEcho: _mayHoldSharedBrowseEcho,
      get pendingCommit() { return _pendingCommit; },
      get heldCommit() { return _heldCommit; },
    };
  }
  if (!globalThis.PairController) {
    globalThis.PairController = api;
    if (typeof document !== 'undefined' &&
        document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', _boot);
    } else if (typeof document !== 'undefined') {
      /* Defer-script execution is already after parsing, but pairSync is
       * still a later sibling script. Boot-time credential resume must not
       * compose the client before that script has had a chance to publish
       * its versioned API marker. */
      setTimeout(_boot, 0);
    }
  }
})();
