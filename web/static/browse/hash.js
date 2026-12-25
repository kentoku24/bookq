/* bookq browse/hash — hash routing & URL state.
 * Plain global script: defines window.parseViewerHash, viewerHash,
 * parseBrowseHash, browseHash, currentViewerState, urlStack etc,
 * and the SINGLE hash listener (applyUrlState).
 * Load before the shell bundle; the shell exposes mutable state via window getters.
 */
(function () {
  var VIEWER_HASH_PREFIX = "#/view/";
  var BROWSE_HASH_PREFIX = "#/browse/";

  // These are mirrored from the shell IIFE closure via window getters.
  // Access through window.* at call-time so ordering (this loads before app.js)
  // does not matter — lookups happen when functions are invoked.
  function _getTree() {
    if (typeof window.tree !== 'undefined') return window.tree;
    if (window.__BOOKQ_DEBUG && window.__BOOKQ_DEBUG.getTree) {
      try { return window.__BOOKQ_DEBUG.getTree(); } catch(e) { console.warn(e); }
    }
    return [];
  }
  function _getCurrentFolder() { return window.currentFolder; }
  function _getImages() { return window.images || []; }
  function _getChapterList() { return window.chapterList || []; }
  function _getCurrentBrowsePath() { return window.currentBrowsePath; }
  function _getTreeLoaded() { return window.treeLoaded; }

  function parseViewerHash() {
    var raw = location.hash;
    if (!raw.startsWith(VIEWER_HASH_PREFIX)) return null;
    var rest = raw.slice(VIEWER_HASH_PREFIX.length);
    var q = rest.indexOf("?");
    var rawPath = q === -1 ? rest : rest.slice(0, q);
    var folder;
    try { folder = decodeURIComponent(rawPath); } catch { return null; }
    var query = q === -1 ? "" : rest.slice(q + 1);
    var m = query.match(/(?:^|&)p=(\d+)/);
    var ms = query.match(/(?:^|&)s=([12])/);
    var mo = query.match(/(?:^|&)o=([01])/);
    return {
      folder,
      page: m ? parseInt(m[1], 10) : 0,
      s: ms ? parseInt(ms[1], 10) : null,
      o: mo ? parseInt(mo[1], 10) : null,
    };
  }

  // 既定値（横持ち 2P、ずらし無し）は書かない。1P では o は無意味なので落とす。
  function viewerHash(folder, page, layout) {
    var enc = folder.split("/").map(encodeURIComponent).join("/");
    var h = VIEWER_HASH_PREFIX + enc + "?p=" + page;
    if (layout) {
      if (layout.landscapeSpread === false) h += "&s=1";
      else if (layout.spreadOffset === 1) h += "&o=1";
    }
    return h;
  }

  function parseBrowseHash() {
    var raw = location.hash;
    if (!raw.startsWith(BROWSE_HASH_PREFIX)) return null;
    var rest = raw.slice(BROWSE_HASH_PREFIX.length);
    var q = rest.indexOf("?");
    var rawPath = q === -1 ? rest : rest.slice(0, q);
    var path;
    try { path = decodeURIComponent(rawPath); } catch { return { path: "", v: null }; }
    // NOTE: asymmetric with parseViewerHash (returns null): malformed browse
    // falls back to root via restoreBrowse("") per test_malformed_browse_hash_falls_back_to_root.
    var query = q === -1 ? "" : rest.slice(q + 1);
    var mv = query.match(/(?:^|&)v=(list|card)(?:$|&)/);
    return { path, v: mv ? mv[1] : null };
  }

  // 既定 tile は書かない。ルートで tile なら "" （従来どおりハッシュ無し）。
  function browseHash(path, viewMode) {
    var p = (path === null || path === undefined) ? "" : path;
    var suffix = (viewMode === "list" || viewMode === "card") ? "?v=" + viewMode : "";
    if (p === "" && suffix === "") return "";
    return BROWSE_HASH_PREFIX + p.split("/").map(encodeURIComponent).join("/") + suffix;
  }

  // ── helpers that need tree — use window proxies at call time ──
  function _findNodeByPath(nodes, targetPath) {
    for (var node of nodes) {
      if (node._fullPath === targetPath) return node;
      if (node.children && targetPath.startsWith(node._fullPath + "/")) {
        var found = _findNodeByPath(node.children, targetPath);
        if (found) return found;
      }
    }
    return null;
  }
  function _getNodeAt(path) {
    if (!path) return null;
    // Prefer window.getNodeAt if app.js has exposed it (canonical tree walk)
    if (typeof window.getNodeAt === 'function' && window.getNodeAt !== _getNodeAt) {
      try { return window.getNodeAt(path); } catch(e) { console.warn(e); }
    }
    var t = _getTree();
    return _findNodeByPath(t, path);
  }
  function _findParentPath(nodes, targetPath, parentPath) {
    for (var node of nodes) {
      if (node._fullPath === targetPath) return parentPath;
      if (node.children && targetPath.startsWith(node._fullPath + "/")) {
        var found = _findParentPath(node.children, targetPath, node._fullPath);
        if (found !== null) return found;
      }
    }
    return null;
  }
  function _getParentPath(path) {
    if (!path) return null;
    if (typeof window.getParentPath === 'function' && window.getParentPath !== _getParentPath) {
      try { return window.getParentPath(path); } catch(e) { console.warn(e); }
    }
    var t = _getTree();
    return _findParentPath(t, path, null);
  }

  function _getCurrentChapterInfo(globalIdx) {
    if (typeof window.getCurrentChapterInfo === 'function') {
      try { return window.getCurrentChapterInfo(globalIdx); } catch(e) { console.warn(e); }
    }
    var chapterBoundaries = window.chapterBoundaries || [];
    var chapterList = _getChapterList();
    var chapterIdx = 0;
    for (var i = 1; i < chapterBoundaries.length; i++) {
      if (globalIdx >= chapterBoundaries[i]) chapterIdx = i;
      else break;
    }
    var chapter = chapterList[chapterIdx];
    var localIdx = globalIdx - (chapterBoundaries[chapterIdx] || 0);
    return { chapterIdx, chapterName: chapter ? chapter.name : "", localIdx };
  }

  function currentViewerState() {
    var currentFolder = _getCurrentFolder();
    var images = _getImages();
    var chapterList = _getChapterList();
    if (!currentFolder || !images.length || !chapterList.length) return null;
    var currentIdx = (typeof window.currentIdx !== 'undefined') ? window.currentIdx : 0;
    var info = _getCurrentChapterInfo(currentIdx);
    var chapter = chapterList[info.chapterIdx];
    if (!chapter) return null;
    return {
      folder: chapter.fullPath, page: info.localIdx,
      landscapeSpread: window.landscapeSpread !== false,
      spreadOffset: window.spreadOffset === 1 ? 1 : 0,
    };
  }

  function pushViewerState() {
    var st = currentViewerState();
    if (!st) return;
    var target = location.pathname + location.search + viewerHash(st.folder, st.page, st);
    if (location.pathname + location.search + location.hash === target) return;
    history.pushState(null, "", target);
    urlStackPush(target);
  }

  function replaceViewerState() {
    var st = currentViewerState();
    if (!st) return;
    var target = location.pathname + location.search + viewerHash(st.folder, st.page, st);
    if (location.pathname + location.search + location.hash === target) return;
    history.replaceState(null, "", target);
    urlStackReplace(target);
  }

  var _urlSyncTimer = null;
  function scheduleUrlSync() {
    clearTimeout(_urlSyncTimer);
    _urlSyncTimer = setTimeout(replaceViewerState, 200);
  }

  function clearViewerState() {
    if (location.hash || location.href.endsWith("#")) {
      var target = location.pathname + location.search;
      history.replaceState(null, "", target);
      urlStackReplace(target);
    }
  }

  // ── browse history stack ──
  var urlStack = [];
  var urlStackPos = -1;
  function urlStackPush(target) {
    urlStack.length = urlStackPos + 1;
    urlStack.push(target);
    urlStackPos = urlStack.length - 1;
  }
  function urlStackReplace(target) {
    if (urlStackPos >= 0 && urlStackPos < urlStack.length) urlStack[urlStackPos] = target;
  }
  function reconcileUrlStack() {
    var full = location.pathname + location.search + location.hash;
    var idx = urlStack.indexOf(full);
    if (idx !== -1) { urlStackPos = idx; }
    else { urlStack = [full]; urlStackPos = 0; }
  }
  // Path-only key for urlStack ancestor matching: a plain "?v=..." string
  // compare breaks once the view mode differs between when an entry was
  // pushed and now (e.g. root visited in tile mode → "/", later popped to
  // from list mode → target "/#/browse/?v=list" — same tree level, different
  // query, and root's bare "no hash" form doesn't even share the "#/browse/"
  // prefix). Normalize both the query and the bare-root/#/browse/ asymmetry
  // away so ancestor lookups key on tree path alone. Non-browse (viewer)
  // entries never collide with a browse key — see test_breadcrumb_back_after_mode_change_uses_history.
  function _browseStackKey(u) {
    var hashIdx = u.indexOf("#");
    var hash = hashIdx === -1 ? "" : u.slice(hashIdx);
    if (hash === "") return "path:"; // canonical bare root
    if (hash.indexOf(BROWSE_HASH_PREFIX) !== 0) return "other:" + hash; // e.g. #/view/... — never a browse ancestor
    var rest = hash.slice(BROWSE_HASH_PREFIX.length);
    var q = rest.indexOf("?");
    var rawPath = q === -1 ? rest : rest.slice(0, q);
    return "path:" + rawPath;
  }
  function pushBrowseUrl(target) {
    var current = location.pathname + location.search + location.hash;
    if (target === current) return;
    // Ancestor (ↄ breadcrumb "up") matching only looks BACKWARD (i <
    // urlStackPos) — a forward entry (from a prior Back) can carry a stale
    // view mode from before it was superseded (e.g. tapping "series" again
    // from root(tile) after having visited it in list mode used to
    // history.go(+1) onto that old "?v=list" entry and silently flip the
    // mode). Forward entries are never key-matched, only pushed fresh.
    var key = _browseStackKey(target);
    var idx = -1;
    for (var i = 0; i < urlStackPos; i++) {
      if (_browseStackKey(urlStack[i]) === key) { idx = i; break; }
    }
    if (idx !== -1) { history.go(idx - urlStackPos); urlStackPos = idx; return; }
    history.pushState(null, "", target);
    urlStackPush(target);
  }
  function writeBrowseStateWith(path) {
    pushBrowseUrl(location.pathname + location.search + browseHash(path, window.viewMode));
  }
  function writeBrowseState() {
    var cur = _getCurrentBrowsePath();
    // currentBrowsePath is window.currentBrowsePath — read via getter
    if (typeof window.currentBrowsePath !== 'undefined') cur = window.currentBrowsePath;
    writeBrowseStateWith(cur);
  }

  // ── view-mode-only URL update: replaceState, not pushState ──
  // pushBrowseUrl()/writeBrowseState() push a history entry, which is right
  // for folder navigation (Back should return to the previous folder) but
  // wrong for a pure view-mode toggle (Back must not step through
  // tile/list/card one at a time — same contract as replaceViewerState()
  // for s/o in the viewer, see test_layout_change_uses_replace_state_not_push).
  function replaceBrowseUrl(target) {
    var current = location.pathname + location.search + location.hash;
    if (target === current) return;
    history.replaceState(null, "", target);
    urlStackReplace(target);
  }
  function writeBrowseStateWithReplace(path) {
    replaceBrowseUrl(location.pathname + location.search + browseHash(path, window.viewMode));
  }
  function writeBrowseStateReplace() {
    var cur = _getCurrentBrowsePath();
    if (typeof window.currentBrowsePath !== 'undefined') cur = window.currentBrowsePath;
    writeBrowseStateWithReplace(cur);
  }

  // ── URL state flags (proxied) ──
  // urlRestoring / urlRestoreGen / urlSyncPaused / treeLoaded live in app.js;
  // we expose setters that write through window when possible.
  function _setUrlRestoring(v) { try { window.urlRestoring = v; } catch(e) { console.warn(e); } }
  function _getUrlRestoring() { return window.urlRestoring; }
  function _incUrlRestoreGen() {
    if (typeof window.urlRestoreGen !== 'undefined') return ++window.urlRestoreGen;
    return 0;
  }
  function _getUrlRestoreGen() { return window.urlRestoreGen; }

  // Tear down helpers — need resetStrip / teardownViewer which live in spread/viewer.
  // Call through window if available, else no-op (fallback defined below).
  function _resetStrip() {
    if (typeof window.resetStrip === 'function') return window.resetStrip();
    // minimal fallback if viewer not yet loaded
    var track = document.getElementById("img-track");
    if (track) { track.style.transition = "none"; track.style.transform = "translateX(0)"; }
  }
  function _teardownViewer() {
    try { if (window.Overview) window.Overview.close(); if (window.Zoom) window.Zoom.reset(false); } catch (e) { console.warn(e); }
    if (typeof window.teardownViewer === 'function') return window.teardownViewer();
    var track = document.getElementById("img-track");
    if (track) { track.style.transition = "none"; track.style.transform = "translateX(0)"; }
    try { window.currentFolder = null; window.images = []; window.chapterList = []; window.chapterBoundaries = []; window.currentIdx = 0; } catch(e) { console.warn(e); }
    var folderName = document.getElementById("folder-name");
    var counter = document.getElementById("counter");
    var pageSliderWrap = document.getElementById("page-slider-wrap");
    var imgContainer = document.getElementById("img-container");
    var spinner = document.getElementById("spinner");
    if (folderName) folderName.textContent = "";
    if (counter) counter.textContent = "";
    if (pageSliderWrap) pageSliderWrap.classList.remove("visible");
    if (imgContainer) imgContainer.classList.remove("loading");
    if (spinner) spinner.style.display = "none";
    // Even the degraded fallback must not mutate sidebar state directly:
    // provenance travels through SidebarUI's synchronous transition API.
    // A partial-SWR shell without it may use the legacy app open API, but
    // never re-opens the class mutation side door.
    if (window.SidebarUI && typeof window.SidebarUI.open === 'function') {
      try { window.SidebarUI.open({explicit: false, source: 'viewer-teardown'}); }
      catch(e) { console.warn(e); }
    } else if (typeof window.openSidebar === 'function') {
      try { window.openSidebar({explicit: false, source: 'viewer-teardown'}); }
      catch(e) { console.warn(e); }
    } else if (typeof window.syncSidebarA11y === 'function') {
      try { window.syncSidebarA11y(); } catch(e) { console.warn(e); }
    }
  }

  function resetToTop() {
    try { if (window.SidebarUI) window.SidebarUI.settleViewerRestore(); } catch(e) { console.warn(e); }
    // ルート（作品一覧）はアンカーを使わない: 常に上端。ビューア復帰の文脈も切る。
    try { if (window.BrowseScroll) window.BrowseScroll.clearViewerReturn(); } catch(e) { console.warn(e); }
    _teardownViewer();
    var empty = document.getElementById("empty");
    if (empty) { empty.innerHTML = "<p>\uD83D\uDCC2 サイドバーからフォルダを選んでください</p>"; empty.style.display = "flex"; }
    try { window.currentBrowsePath = null; } catch(e) { console.warn(e); }
    if (typeof window.updateBrowseHeader === 'function') try { window.updateBrowseHeader(); } catch(e) { console.warn(e); }
    if (typeof window.renderView === 'function') try { window.renderView({ scrollAnchor: null }); } catch(e) { console.warn(e); }
    clearViewerState();
  }

  function restoreBrowse(path) {
    try { if (window.SidebarUI) window.SidebarUI.settleViewerRestore(); } catch(e) { console.warn(e); }
    // ビューア復帰の章は teardown 前の live 状態から確定する（URL の p= は 200ms
    // デバウンスで古いので使わない）。☰ 復帰はこの関数が 2 回走る
    // （returnToBrowse と、pushBrowseUrl の history.go(-1) 後の hashchange）ため、
    // BrowseScroll 側にマーカーとして残し、2 回目も同じ位置を返せるようにする。
    var BS = window.BrowseScroll;
    if (BS && path) {
      try {
        var vst = currentViewerState();
        if (vst && vst.folder) BS.noteViewerReturn(path, vst.folder);
      } catch(e) { console.warn(e); }
    }
    // 直接呼び出しでも同じ拒否: 通常モードで非表示配下ならトップへ。
    // 判定不能（loading / error 無snapshot）は teardown せずキューだけ —
    // navigateToFolder が _pendingNav に積み、復旧後の drain が潜り直す。
    var _FV = window.FolderVisibility;
    if (_FV && !_FV.showAll){
      // app.js の fvGuardPath はオフライン+snapshot無し fail-open (spec §9) を
      // 含む — ここも同じ判定に揃える (未定義なら素の guardPath)。
      var _g = (window.fvGuardPath || _FV.guardPath.bind(_FV))(path);
      if (_g === "pending"){
        if (typeof window.navigateToFolder === "function") window.navigateToFolder(path);
        return;
      }
      if (_g === "hidden" && typeof window.redirectHiddenToTop === "function"){
        window.redirectHiddenToTop();
        return;
      }
    }
    // Bump token first so in-flight loadImages cannot overwrite
    try { ++window.urlRestoreGen; window.urlRestoring = false; } catch(e) { console.warn(e); }
    _teardownViewer();
    var node = path ? _getNodeAt(path) : null;
    var dead = !!path && !node; // a path was requested but doesn't resolve — dead/nonexistent folder
    try { window.currentBrowsePath = (path && node) ? path : null; } catch(e) { console.warn(e); }
    if (typeof window.updateBrowseHeader === 'function') try { window.updateBrowseHeader(); } catch(e) { console.warn(e); }
    // 検索クエリは updateBrowseHeader → BrowseMatchSort.syncLevel が
    // レベル変化時にクリアする (同一レベル restore では維持が正しい)。
    // 位置は BrowseScroll.decide が一元管理する: 保存位置（従来の rAF 復元）か
    // アンカー（ビューア復帰 / 最大既読 / 上端）のどちらか一方だけを書く。
    var savedTop;
    try {
      var getScrollKey = window.getScrollKey;
      var scrollPositions = window.scrollPositions;
      if (getScrollKey && scrollPositions) {
        var key = getScrollKey(window.currentBrowsePath);
        if (scrollPositions[key] !== undefined) savedTop = scrollPositions[key];
      }
    } catch(e) { console.warn(e); }
    var decision = null;
    if (BS) {
      try {
        decision = BS.decide({
          level: window.currentBrowsePath || null,
          cause: 'restore',
          hasSaved: savedTop !== undefined,
        });
      } catch(e) { console.warn(e); }
    }
    // 書き込みは常に 1 系統: アンカー（viewer/progress/top）か保存位置（saved）のどちらか。
    var useSaved = decision ? decision.via === 'saved' : savedTop !== undefined;
    if (typeof window.renderView === 'function') {
      try {
        window.renderView((!useSaved && decision) ? { scrollAnchor: decision.anchor } : undefined);
      } catch(e) { console.warn(e); }
    }
    if (useSaved && savedTop !== undefined) {
      requestAnimationFrame(function () {
        var ss = document.getElementById("sidebar-scroll");
        if (ss) ss.scrollTop = savedTop;
      });
    }
    // Clear the hash back to canonical root when: (a) a dead/nonexistent
    // folder was requested — CLAUDE.md "a dead or empty folder clears the
    // hash" is unconditional, view mode notwithstanding (a bogus
    // "?v=list" must not survive); or (b) we're genuinely at root in tile
    // mode, where the bare URL IS the canonical form. Root in list/card mode
    // keeps its "#/browse/?v=..." hash — that's not dead, it's the real URL.
    if (!window.currentBrowsePath && location.hash.startsWith(BROWSE_HASH_PREFIX) &&
        (dead || window.viewMode === "tile")) {
      history.replaceState(null, "", location.pathname + location.search);
      urlStackReplace(location.pathname + location.search);
    }
  }

  function returnToBrowse() {
    var level = window.currentBrowsePath || (window.currentFolder ? _getParentPath(window.currentFolder) : null);
    var node = level ? _getNodeAt(level) : null;
    restoreBrowse((level && node) ? level : null);
    writeBrowseState();
  }

  /* `#/join/<code>?gt=<token>` — guest-access deep link (unlogged-in QR):
   * the plain code rides along so native apps/member scans still parse
   * it. Consumed ONCE via replaceState like #/join/ — but only after
   * every bail path below has passed, so a reload nudge or a dead
   * invite keeps the same URL retryable. Reaching this shell already
   * means a bookq_guest cookie (or a full login) exists — the redeem
   * POST refreshes the grant's Max-Age and re-validates it is still
   * live, then joinGuest binds the follower pair. A dead link toasts
   * instead of joining. Returns true when the hash was a guest link. */
  function _handleGuestJoin() {
    var gtoken = globalThis.BookqGuest ? BookqGuest.parseHash(location.hash) : null;
    if (!gtoken) return false;
    var guestHash = location.hash;
    var pc = window.PairController;
    // Capability gate FIRST — a script set can pass the shell-version
    // watchdog while still missing pieces of the guest path: an old
    // controller lacks joinGuest/pairActive, and a cached old
    // PairClient produces clients without joinGuest (controller joins
    // through it). Redeeming anyway would swap the cookie, then fail —
    // so the token must survive for the reload we nudge.
    var guestCapable = !!(pc && typeof pc.joinGuest === 'function' &&
                          typeof pc.pairActive === 'function' &&
                          window.PairClient &&
                          window.PairClient.supportsGuest === true);
    if (!guestCapable) {
      if (typeof window.showErrorToast === 'function') {
        window.showErrorToast('ページを再読み込みしてください');
      }
      return true;
    }
    // Member path (#676): the composite QR always carries the plain 6-digit
    // code beside the bearer grant. An authenticated member joins by that
    // code directly — the redeem endpoint intentionally short-circuits
    // authenticated callers without validating the grant, so relying on its
    // result would strand members on a dead/expired grant instead of using
    // the universal manual-code fallback. Since no guest cookie is swapped,
    // this follows the bare-code link rule and only cares whether THIS tab
    // is already paired; a foreign tab's heartbeat must not block it.
    var cm = guestHash.match(/^#\/join\/(\d{6})\?gt=/);
    if (!BookqGuest.isGuest() && cm && typeof pc.join === 'function') {
      var localActive = typeof pc.pairActiveLocal === 'function'
        ? pc.pairActiveLocal() : pc.pairActive();
      if (localActive) {
        if (window.PairUI && typeof window.PairUI.open === 'function') {
          window.PairUI.open();
        }
        return true;
      }
      try { history.replaceState(null, "", location.pathname + location.search); } catch (e) {}
      try { urlStackReplace(location.pathname + location.search); } catch (e) {}
      try {
        var cr = pc.join(cm[1]);
        if (cr && typeof cr.catch === 'function') cr.catch(function () {});
        if (window.PairUI && typeof window.PairUI.open === 'function') {
          window.PairUI.open();
        }
      } catch (e) {}
      return true;
    }
    // Guest live-or-pending pair check — BEFORE redeem: swapping the guest
    // cookie for a different invite must not starve a running pair of
    // its auth. pairActive covers the bound member (an 'error' surface
    // can still hold it), a saved-creds boot rejoin still in flight,
    // and a foreign tab heartbeating the pair — the cookie is
    // origin-wide, so a sibling's invite would re-auth us silently.
    if (pc.pairActive()) {
      if (window.PairUI && typeof window.PairUI.open === 'function') {
        window.PairUI.open();
      }
      return true;
    }
    try { history.replaceState(null, "", location.pathname + location.search); } catch (e) {}
    try { urlStackReplace(location.pathname + location.search); } catch (e) {}
    // Generation token for the .catch URL restore: loadImages claims a
    // new urlRestoreGen on every navigation, so a redeem that fails
    // AFTER the user already opened another work must not clobber the
    // new view URL with the stale invite hash.
    var navGen = window.urlRestoreGen;
    BookqGuest.redeem(gtoken).then(function (res) {
      if (!res.ok) {
        // A guest link has no code fallback — guests are forbidden from
        // JOIN{code} because the short manual code must not become a bearer
        // capability independent of the pair invite.
        if (typeof window.showErrorToast === 'function') {
          window.showErrorToast('ゲストリンクが無効か期限切れです');
        }
        return;
      }
      try {
        var jr = pc.joinGuest(gtoken);
        if (jr && typeof jr.catch === 'function') jr.catch(function () {});
        if (window.PairUI && typeof window.PairUI.open === 'function') {
          window.PairUI.open();
        }
      } catch (e) {}
    }).catch(function () {
      // Transient failure — the invite itself may be fine. Put the deep
      // link back via replaceState (fires no hashchange, so no
      // auto-retry loop) so a manual reload can retry the redeem —
      // unless the user navigated meanwhile (a bumped urlRestoreGen
      // means this hash no longer owns the address bar) — and mirror
      // the urlStack entry the consume path replaced, and say it was
      // the network, not the link.
      if (typeof window.urlRestoreGen !== 'number' ||
          window.urlRestoreGen === navGen) {
        try { history.replaceState(null, "", guestHash); } catch (e) {}
        try { urlStackReplace(location.pathname + location.search + location.hash); } catch (e) {}
      }
      if (typeof window.showErrorToast === 'function') {
        window.showErrorToast('ネットワークエラーです。もう一度お試しください');
      }
    });
    return true;
  }

  function applyUrlState() {
    // Guest-access deep link — handled by _handleGuestJoin so the redeem/
    // capability/pair gates live outside the routing body.
    if (_handleGuestJoin()) return;
    // #/join/<6桁> — pairing deep link (URL-QR): consumed ONCE via
    // replaceState. It is a join input, never a view/browse state, so it
    // must not reach the parsers below or pollute the url stack.
    var jm = (location.hash || '').match(/^#\/join\/(\d{6})$/);
    if (jm) {
      try { history.replaceState(null, "", location.pathname + location.search); } catch (e) {}
      try { urlStackReplace(location.pathname + location.search); } catch (e) {}
      var pc = window.PairController;
      // Already in a session IN THIS TAB: joining here would tear the
      // link down without a LEAVE, leaving the partner in 'peer-away'
      // for the whole resume window. Just surface the current session
      // panel instead — leaving an active pair is an explicit gesture,
      // never a link click. pairActiveLocal also covers the boot-resume
      // window; a FOREIGN tab's pair is irrelevant here (no shared
      // cookie rides a code join — only the guest gate consults it), so
      // a closed tab's still-fresh heartbeat can't eat the link. A stale
      // controller lacking it falls back to the status check.
      var occupied = !!(pc && (typeof pc.pairActiveLocal === 'function'
        ? pc.pairActiveLocal()
        : (function () {
            var pst = pc.state || null;
            return pst && pst.status && pst.status !== 'idle' &&
                   pst.status !== 'ended' && pst.status !== 'error';
          })()));
      if (occupied) {
        if (window.PairUI && typeof window.PairUI.open === 'function') {
          window.PairUI.open();
        }
        return;
      }
      if (pc && typeof pc.join === 'function') {
        try {
          var jr = pc.join(jm[1]);
          if (jr && typeof jr.catch === 'function') jr.catch(function () {});
          // surface the outcome — waiting / connected / error
          if (window.PairUI && typeof window.PairUI.open === 'function') {
            window.PairUI.open();
          }
        } catch (e) {}
      }
      return;
    }
    reconcileUrlStack();
    var st = parseViewerHash();
    var bs = parseBrowseHash();
    var cur = currentViewerState();
    if (!window.treeLoaded) return;
    // A link from before the server read the names in this ZIP rightly.
    var OC = window.OfflineCore;
    var linked = st ? st.folder : (bs ? bs.path : null);
    var now = linked && OC && OC.nameNow
      ? OC.nameNow(linked, function (p) { return !!_getNodeAt(p); }) : null;
    if (now) {
      var at = location.hash.indexOf("?");
      var url = location.pathname + location.search +
        (st ? VIEWER_HASH_PREFIX : BROWSE_HASH_PREFIX) +
        now.split("/").map(encodeURIComponent).join("/") +
        (at === -1 ? "" : location.hash.slice(at));
      try { history.replaceState(null, "", url); } catch (e) { console.warn(e); }
      urlStackReplace(url);
      st = parseViewerHash();
      bs = parseBrowseHash();
    }
    // 設定GETの判断が着くまでは URL 復元を進めない — intent をキューへ
    // 退避し、hash は保留のまま（error・snapshot 無しも同じ扱い）。
    // positive hidden だけトップへ戻す — ペア早期 return より前。
    var _FV = window.FolderVisibility;
    if (_FV){
      var _vTarget = st ? st.folder : (bs ? bs.path : null);
      var _vGuard = (window.fvGuardPath || _FV.guardPath.bind(_FV))(_vTarget);
      if (_vGuard === "pending"){
        try {
          if (st && st.folder){
            try { window.urlRestoring = true; } catch(e2) { console.warn(e2); }
            if (typeof window.loadImages === "function") window.loadImages(st.folder);
          } else if (bs && typeof window.navigateToFolder === "function"){
            // 保留中の drain は現在 viewMode で browse hash を書き直す —
            // URL の ?v= を先に反映しないと tile で上書きされる。
            var _nextMode = bs.v ? bs.v : "tile";
            if (window.viewMode !== _nextMode){
              window.viewMode = _nextMode;
              if (window.updateViewMenu) window.updateViewMenu();
            }
            window.navigateToFolder(bs.path);
          }
          if (typeof window.renderView === "function") window.renderView();
        } catch(e) { console.warn(e); }
        return;
      }
      if (_vGuard === "hidden" && typeof window.redirectHiddenToTop === "function"){
        window.redirectHiddenToTop();
        return;
      }
    }

    // A paired session renders the committed shared spread — the URL hash
    // mirrors it (written synchronously by applyPairedCommit) but is NOT the
    // source of truth. A stray empty/browse hashchange landing mid-session —
    // the boot's post-full-load applyUrlState, a manual hash edit, Back —
    // must not resetToTop/loadImages the committed display out from under
    // the remote controller. Pairing ends only through the LEAVE-equivalent
    // committed state / PairedView.leave() hook.
    if (window.PairedView && window.PairedView.state && window.PairedView.state().active) return;

    // The URL is the source of truth for view mode: an explicit v=list|card
    // sets it, and its absence — including the bare/no-hash canonical root,
    // which is only ever written for root+tile (browseHash("", "tile") ===
    // "") — resets it to the default tile. Done unconditionally here (not
    // folded into the branches below) because a Back/Forward or
    // pushBrowseUrl's history.go() can land on a URL that looks like a no-op
    // to the branches below (currentBrowsePath already matches, no viewer
    // state) while still needing the mode corrected — see
    // test_breadcrumb_back_after_mode_change_uses_history /
    // test_browse_url_without_v_resets_to_tile.
    var modeChanged = false;
    if (!st) {
      var nextMode = (bs && bs.v) ? bs.v : "tile";
      if (window.viewMode !== nextMode) {
        window.viewMode = nextMode;
        if (window.updateViewMenu) window.updateViewMenu();
        modeChanged = true;
      }
    }

    if (st && (!cur || st.folder !== cur.folder || st.page !== cur.page)) {
      try { window.urlRestoring = true; } catch(e) { console.warn(e); }
      if (typeof window.loadImages === 'function') window.loadImages(st.folder);
    } else if (bs !== null) {
      restoreBrowse(bs.path);
    } else if (!st && (cur || window.currentFolder || window.currentBrowsePath)) {
      try { ++window.urlRestoreGen; window.urlRestoring = false; } catch(e) { console.warn(e); }
      resetToTop();
    } else if (modeChanged && bs === null && typeof window.renderView === 'function') {
      // Bare-root arrival (e.g. breadcrumb ↩ dedup'd onto a pre-toggle
      // history entry via history.go()) whose synchronous caller already
      // rendered and updated state BEFORE this async hashchange fired, so
      // none of the branches above see anything to do — but viewMode just
      // changed above, and nothing re-rendered the grid for it. A second
      // render here is cheap; see test_breadcrumb_back_after_mode_change_uses_history.
      try { window.renderView(); } catch(e) { console.warn(e); }
    }
  }

  // ── SINGLE hash listener (MUST be only one in codebase) ──
  window.addEventListener("hashchange", applyUrlState);

  // Expose
  window.parseViewerHash = parseViewerHash;
  window.viewerHash = viewerHash;
  window.parseBrowseHash = parseBrowseHash;
  window.browseHash = browseHash;
  window.currentViewerState = currentViewerState;
  window.pushViewerState = pushViewerState;
  window.replaceViewerState = replaceViewerState;
  window.scheduleUrlSync = scheduleUrlSync;
  window.clearViewerState = clearViewerState;
  window.applyUrlState = applyUrlState;
  window.restoreBrowse = restoreBrowse;
  window.resetToTop = resetToTop;
  window.returnToBrowse = returnToBrowse;
  window.reconcileUrlStack = reconcileUrlStack;
  window.writeBrowseState = writeBrowseState;
  window.writeBrowseStateWith = writeBrowseStateWith;
  window.writeBrowseStateReplace = writeBrowseStateReplace;
  window.writeBrowseStateWithReplace = writeBrowseStateWithReplace;
  window.pushBrowseUrl = pushBrowseUrl;
  window.VIEWER_HASH_PREFIX = VIEWER_HASH_PREFIX;
  window.BROWSE_HASH_PREFIX = BROWSE_HASH_PREFIX;
  // urlStack accessors
  Object.defineProperty(window, 'urlStack', {
    get: function () { return urlStack; },
    set: function (v) { urlStack = v; },
    configurable: true
  });
  Object.defineProperty(window, 'urlStackPos', {
    get: function () { return urlStackPos; },
    set: function (v) { urlStackPos = v; },
    configurable: true
  });
  window.urlStackPush = urlStackPush;
  window.urlStackReplace = urlStackReplace;
  window.HashRouter = {
    parseViewerHash, viewerHash, parseBrowseHash, browseHash,
    currentViewerState, pushViewerState, replaceViewerState,
    scheduleUrlSync, clearViewerState, applyUrlState,
    restoreBrowse, resetToTop, returnToBrowse,
    reconcileUrlStack, writeBrowseState, writeBrowseStateWith,
    writeBrowseStateReplace, writeBrowseStateWithReplace
  };
})();