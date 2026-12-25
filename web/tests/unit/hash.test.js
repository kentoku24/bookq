import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';

// browse/hash.js — hash routing & URL state. location/history are real in
// happy-dom; window.* state is the app.js seam. applyUrlState is the single
// hashchange listener — tests dispatch the event explicitly.
const HR = globalThis.HashRouter;

function setHash(h) {
  history.replaceState(null, '', location.pathname + location.search + h);
}

function viewerState() {
  window.currentFolder = 'works/w1';
  window.images = [{}, {}];
  window.chapterList = [{ name: 'ch', fullPath: 'works/w1', images: [] }];
  window.chapterBoundaries = [0];
  window.currentIdx = 0;
  window.landscapeSpread = true;
  window.spreadOffset = 0;
}

beforeEach(() => {
  for (const k of ['tree', 'treeLoaded', 'currentFolder', 'images', 'chapterList',
    'chapterBoundaries', 'currentIdx', 'currentBrowsePath', 'viewMode', 'urlRestoring',
    'urlRestoreGen', 'loadImages', 'renderView', 'updateBrowseHeader',
    'navigateToFolder', 'redirectHiddenToTop', 'fvGuardPath', 'FolderVisibility',
    'PairedView', 'PairController', 'PairUI', 'PairClient', 'BrowseScroll', 'getNodeAt',
    'getParentPath', 'getScrollKey', 'scrollPositions', 'resetStrip', 'teardownViewer',
    'updateFooterBtn', 'getCurrentChapterInfo']) delete window[k];
  window.urlStack = [];
  window.urlStackPos = -1;
  document.body.innerHTML = '<div id="empty" style="display:none"></div><input id="search-input"><div id="sidebar-scroll"></div>';
  setHash('');
});

afterEach(() => setHash(''));

describe('parseViewerHash / viewerHash', () => {
  it('parses #/view/<path>?p=&s=&o=', () => {
    setHash('#/view/a%20b/c?p=3&s=1&o=1');
    expect(HR.parseViewerHash()).toEqual({ folder: 'a b/c', page: 3, s: 1, o: 1 });
  });

  it('defaults page=0, s/o=null; rejects non-viewer hashes', () => {
    setHash('#/view/folder');
    expect(HR.parseViewerHash()).toEqual({ folder: 'folder', page: 0, s: null, o: null });
    setHash('#/browse/x');
    expect(HR.parseViewerHash()).toBeNull();
    setHash('');
    expect(HR.parseViewerHash()).toBeNull();
  });

  it('returns null on malformed percent-encoding', () => {
    setHash('#/view/%E0%A4%A');
    expect(HR.parseViewerHash()).toBeNull();
  });

  it('viewerHash encodes path segments and omits defaults', () => {
    expect(HR.viewerHash('a b/c', 2)).toBe('#/view/a%20b/c?p=2');
    expect(HR.viewerHash('f', 0, { landscapeSpread: true, spreadOffset: 0 })).toBe('#/view/f?p=0');
    expect(HR.viewerHash('f', 1, { landscapeSpread: false })).toBe('#/view/f?p=1&s=1');
    expect(HR.viewerHash('f', 1, { landscapeSpread: true, spreadOffset: 1 })).toBe('#/view/f?p=1&o=1');
    expect(HR.viewerHash('f', 1, null)).toBe('#/view/f?p=1');
  });
});

describe('parseBrowseHash / browseHash', () => {
  it('parses #/browse/<path>?v=list|card', () => {
    setHash('#/browse/a%20b?v=list');
    expect(HR.parseBrowseHash()).toEqual({ path: 'a b', v: 'list' });
    setHash('#/browse/x?v=card');
    expect(HR.parseBrowseHash()).toEqual({ path: 'x', v: 'card' });
    setHash('#/browse/x');
    expect(HR.parseBrowseHash()).toEqual({ path: 'x', v: null });
  });

  it('non-browse hash → null; malformed → {path:"",v:null}', () => {
    setHash('#/view/f');
    expect(HR.parseBrowseHash()).toBeNull();
    setHash('#/browse/%E0%A4%A');
    expect(HR.parseBrowseHash()).toEqual({ path: '', v: null });
  });

  it('browseHash: root+tile → "", encodes path, v suffix only for list/card', () => {
    expect(HR.browseHash('', 'tile')).toBe('');
    expect(HR.browseHash(null, 'tile')).toBe('');
    expect(HR.browseHash('a b', 'tile')).toBe('#/browse/a%20b');
    expect(HR.browseHash('', 'list')).toBe('#/browse/?v=list');
    expect(HR.browseHash('x', 'card')).toBe('#/browse/x?v=card');
    expect(HR.browseHash('x', 'grid')).toBe('#/browse/x');
  });
});

describe('currentViewerState', () => {
  it('returns null without folder/images/chapterList', () => {
    expect(HR.currentViewerState()).toBeNull();
    viewerState();
    delete window.chapterList;
    expect(HR.currentViewerState()).toBeNull();
  });

  it('projects chapter + local page + layout flags', () => {
    viewerState();
    window.chapterBoundaries = [0, 1];
    window.chapterList = [
      { name: 'ch0', fullPath: 'works/w1' },
      { name: 'ch1', fullPath: 'works/w1/ch1' },
    ];
    window.currentIdx = 1;
    expect(HR.currentViewerState()).toEqual({
      folder: 'works/w1/ch1', page: 0,
      landscapeSpread: true, spreadOffset: 0,
    });
    window.landscapeSpread = false;
    window.spreadOffset = 1;
    expect(HR.currentViewerState()).toMatchObject({ landscapeSpread: false, spreadOffset: 1 });
  });
});

describe('pushViewerState / replaceViewerState / clearViewerState', () => {
  it('pushViewerState writes #/view/ URL via pushState (slashes literal)', () => {
    viewerState();
    HR.pushViewerState();
    expect(location.hash).toBe('#/view/works/w1?p=0');
    expect(window.urlStack.length).toBeGreaterThan(0);
  });

  it('replaceViewerState uses replaceState (no stack growth)', () => {
    viewerState();
    HR.replaceViewerState();
    expect(location.hash).toBe('#/view/works/w1?p=0');
  });

  it('no-ops when already at target', () => {
    viewerState();
    HR.pushViewerState();
    const calls = [];
    const orig = history.pushState.bind(history);
    history.pushState = (...a) => { calls.push(a); return orig(...a); };
    try { HR.pushViewerState(); } finally { history.pushState = orig; }
    expect(calls).toHaveLength(0);
  });

  it('clearViewerState strips the hash', () => {
    setHash('#/view/x?p=1');
    HR.clearViewerState();
    expect(location.hash).toBe('');
  });
});

describe('urlStack', () => {
  it('push/replace/reconcile keep pos in range', () => {
    window.urlStackPush('/a');
    window.urlStackPush('/b');
    expect(window.urlStack).toEqual(['/a', '/b']);
    expect(window.urlStackPos).toBe(1);
    window.urlStackReplace('/b2');
    expect(window.urlStack[1]).toBe('/b2');
    // truncate forward entries on push
    window.urlStackPush('/a0');
    history.replaceState(null, '', '/b2');
    HR.reconcileUrlStack();
    expect(window.urlStackPos).toBe(1);
  });
});

describe('browse URL writers', () => {
  it('writeBrowseStateWith pushes #/browse/ hash for non-root path', () => {
    window.currentBrowsePath = 'series/v1';
    window.viewMode = 'tile';
    HR.writeBrowseState();
    expect(location.hash).toBe('#/browse/series/v1');
  });

  it('writeBrowseStateWithReplace uses replaceState — same URL, no push', () => {
    window.currentBrowsePath = 'x';
    window.viewMode = 'list';
    HR.writeBrowseStateWithReplace('x');
    expect(location.hash).toBe('#/browse/x?v=list');
  });

  it('pushBrowseUrl navigates history.go to a backward ancestor ignoring ?v=', () => {
    // A backward entry pushed while viewMode=list carries "?v=list"; arriving
    // now in tile mode must still key-match it on path alone and go(-1) —
    // the stale query is corrected by applyUrlState after the pop.
    history.replaceState(null, '', '/');
    window.urlStackPush('/#/browse/series?v=list');
    window.urlStackPush('/');
    window.urlStackPos = 1;
    const goSpy = vi.spyOn(history, 'go').mockImplementation(() => {});
    try {
      window.pushBrowseUrl('/#/browse/series');
      expect(goSpy).toHaveBeenCalledWith(-1);
      expect(window.urlStackPos).toBe(0);
    } finally { goSpy.mockRestore(); }
  });
});

describe('applyUrlState (hashchange listener)', () => {
  function fireHash() {
    window.dispatchEvent(new Event('hashchange'));
  }

  it('does nothing until treeLoaded', () => {
    viewerState();
    const load = vi.fn();
    window.loadImages = load;
    setHash('#/view/works%2Fw1?p=0');
    fireHash();
    expect(load).not.toHaveBeenCalled();
  });

  it('consumes #/join/<code> once via replaceState', () => {
    window.treeLoaded = true;
    const join = vi.fn(() => Promise.resolve());
    window.PairController = { state: { status: 'idle' }, join };
    setHash('#/join/123456');
    fireHash();
    expect(join).toHaveBeenCalledWith('123456');
    expect(location.hash).toBe('');   // consumed — never reaches parsers
  });

  it('#/join/<code> joins despite a foreign tab pair — no shared cookie at stake', () => {
    // Regression: a closed tab's persist record reports a FRESH heartbeat
    // for RESUME_HB_STALE_MS after pagehide. pairActive() would see that
    // foreign 'live' pair and refuse, eating the consumed link — the
    // 6-digit gate must consult only THIS tab (pairActiveLocal), so a
    // sibling's pair or a dead tab's leftover never blocks a code join.
    window.treeLoaded = true;
    const join = vi.fn(() => Promise.resolve());
    window.PairController = {
      state: { status: 'idle' },
      join,
      pairActiveLocal: vi.fn(() => false),   // this tab is free…
      pairActive: vi.fn(() => true),         // …a sibling owns the record
    };
    setHash('#/join/314159');
    fireHash();
    expect(join).toHaveBeenCalledWith('314159');
  });

  it('#/join/<code> blocked while THIS tab is occupied — panel, no join', () => {
    window.treeLoaded = true;
    const join = vi.fn(() => Promise.resolve());
    const open = vi.fn();
    window.PairController = {
      state: { status: 'idle' },
      join,
      pairActiveLocal: vi.fn(() => true),    // own pair or boot resume
    };
    window.PairUI = { open };
    setHash('#/join/314159');
    fireHash();
    expect(join).not.toHaveBeenCalled();
    expect(open).toHaveBeenCalled();
  });

  it('#/join/<code> stale controller falls back to status check', () => {
    window.treeLoaded = true;
    const join = vi.fn(() => Promise.resolve());
    const open = vi.fn();
    window.PairController = { state: { status: 'connected' }, join };
    window.PairUI = { open };
    setHash('#/join/314159');
    fireHash();
    expect(join).not.toHaveBeenCalled();
    expect(open).toHaveBeenCalled();
  });

  it('browse hash restores browse path; bare hash resets to top', () => {
    window.treeLoaded = true;
    window.viewMode = 'tile';
    window.getNodeAt = (p) => ({ name: p });   // 'series' resolves
    const header = vi.fn();
    const render = vi.fn();
    window.updateBrowseHeader = header;
    window.renderView = render;
    // 本番の updateBrowseHeader は BrowseMatchSort.syncLevel を呼び、
    // レベル変化でクエリをクリアする — stub でも同じ配線を再現する。
    const BMS = globalThis.BrowseMatchSort;
    window.currentBrowsePath = 'old-level';
    BMS.setQuery('vol');
    window.updateBrowseHeader = () => {
      header();
      BMS.syncLevel(window.currentBrowsePath);
    };
    try {
      setHash('#/browse/series');
      fireHash();
      // restoreBrowse observable effects: path recorded, header+grid refresh
      expect(window.currentBrowsePath).toBe('series');
      expect(header).toHaveBeenCalled();
      expect(render).toHaveBeenCalled();
      // レベルが変わったのでクエリはクリア済み
      expect(BMS.isActive()).toBe(false);

      // viewer state present + empty hash → resetToTop clears browse path
      viewerState();
      setHash('');
      fireHash();
      expect(window.currentBrowsePath).toBeNull();
      expect(window.currentFolder).toBeNull();
    } finally {
      delete window.getNodeAt;
    }
  });

  it('corrects viewMode from ?v= even on a no-op-looking hash', () => {
    window.treeLoaded = true;
    window.viewMode = 'tile';
    window.currentBrowsePath = 'series';
    setHash('#/browse/series?v=list');
    fireHash();
    expect(window.viewMode).toBe('list');
  });
});

describe('applyUrlState — a link to a folder in a ZIP by its old name', () => {
  // `潮風` in UTF-8, as the server read it before.
  const OLD = encodeURIComponent('µ╜«Θó¿');
  const NEW = encodeURIComponent('潮風');

  beforeEach(() => {
    window.treeLoaded = true;
    window.getNodeAt = (path) => (path === '棚/b.zip/潮風' ? { name: '潮風', children: [] } : null);
  });

  it('opens the page and leaves the new name in the address and the stack', () => {
    window.loadImages = vi.fn();
    const before = history.length;
    setHash(`#/view/${encodeURIComponent('棚')}/b.zip/${OLD}?p=3&s=1`);
    window.urlStackPush(location.pathname + location.hash);
    window.dispatchEvent(new Event('hashchange'));
    const now = `#/view/${encodeURIComponent('棚')}/b.zip/${NEW}?p=3&s=1`;
    expect(location.hash).toBe(now);
    expect(window.urlStack.at(-1)).toContain(now);
    expect(history.length).toBe(before);
    expect(window.loadImages).toHaveBeenCalledTimes(1);
    expect(window.loadImages.mock.calls[0][0]).toBe('棚/b.zip/潮風');
  });

  it('does the same for a level of the tree', () => {
    window.navigateToFolder = vi.fn();
    setHash(`#/browse/${encodeURIComponent('棚')}/b.zip/${OLD}?v=list`);
    window.dispatchEvent(new Event('hashchange'));
    expect(location.hash).toBe(`#/browse/${encodeURIComponent('棚')}/b.zip/${NEW}?v=list`);
  });

  it('leaves a link alone that leads nowhere under any name', () => {
    window.loadImages = vi.fn();
    const gone = `#/view/gone.zip/${OLD}?p=1`;
    setHash(gone);
    window.dispatchEvent(new Event('hashchange'));
    expect(location.hash).toBe(gone);
  });
});

describe('applyUrlState — #/join/<code>?gt=<token> deep link', () => {
  function fireHash() {
    window.dispatchEvent(new Event('hashchange'));
  }
  const TOKEN = 'g'.repeat(32);
  const GH = '#/join/123456?gt=' + TOKEN;
  const flush = () => new Promise((r) => setTimeout(r, 0));

  // No endpoint stubbing — setup.js loads the generated api/endpoints.js,
  // so these tests redeem against the REAL BookqApiEndpoints.guestRedeem
  // constant (a drift between the generator and this URL fails here, not
  // in prod). The capability gate needs BOTH halves of the pair stack:
  // a controller exposing joinGuest+pairActive, and a PairClient module
  // declaring supportsGuest — the stubs mirror the live surface.
  function capablePair(extra) {
    window.PairClient = { supportsGuest: true };
    window.PairController = Object.assign({
      state: { status: 'idle' },
      joinGuest: vi.fn(() => Promise.resolve()),
      join: vi.fn(() => Promise.resolve()),
      pairActive: vi.fn(() => false),
      pairActiveLocal: vi.fn(() => false),
    }, extra);
  }

  beforeEach(() => {
    window.treeLoaded = true;
    window.showErrorToast = vi.fn();
  });

  afterEach(() => {
    delete globalThis.__BOOKQ_GUEST__;
    vi.unstubAllGlobals();
  });

  it('guest shell redeems the token then joinGuest + opens the pair panel', async () => {
    globalThis.__BOOKQ_GUEST__ = 'true';
    const fetchMock = vi.fn(() => Promise.resolve({ ok: true }));
    vi.stubGlobal('fetch', fetchMock);
    const open = vi.fn();
    capablePair();
    const joinGuest = window.PairController.joinGuest;
    window.PairUI = { open };
    setHash(GH);
    fireHash();
    expect(location.hash).toBe('');   // consumed once via replaceState
    await flush();
    expect(fetchMock).toHaveBeenCalledWith(
      '/api/v1/guest/redeem',
      expect.objectContaining({ method: 'POST' }));
    expect(JSON.parse(fetchMock.mock.calls[0][1].body))
      .toEqual({ token: TOKEN });
    expect(joinGuest).toHaveBeenCalledWith(TOKEN);
    expect(open).toHaveBeenCalled();
    vi.unstubAllGlobals();
  });

  it('member composite QR joins by code directly — no grant redeem oracle', async () => {
    const fetchMock = vi.fn(() => Promise.resolve({ ok: false }));
    vi.stubGlobal('fetch', fetchMock);
    capablePair();
    const joinGuest = window.PairController.joinGuest;
    const join = window.PairController.join;
    window.PairUI = { open: vi.fn() };
    setHash(GH);
    fireHash();
    await flush();
    expect(fetchMock).not.toHaveBeenCalled();
    expect(joinGuest).not.toHaveBeenCalled();
    expect(join).toHaveBeenCalledWith('123456');
    expect(window.PairUI.open).toHaveBeenCalled();
    expect(window.showErrorToast).not.toHaveBeenCalled();
    vi.unstubAllGlobals();
  });

  it('guest dead grant → error toast, no code-join fallback', async () => {
    const fetchMock = vi.fn(() => Promise.resolve({ ok: false }));
    vi.stubGlobal('fetch', fetchMock);
    globalThis.__BOOKQ_GUEST__ = 'true';
    capablePair();
    const joinGuest = window.PairController.joinGuest;
    const join = window.PairController.join;
    setHash(GH);
    fireHash();
    await flush();
    expect(joinGuest).not.toHaveBeenCalled();
    expect(join).not.toHaveBeenCalled();
    expect(window.showErrorToast).toHaveBeenCalled();
    delete globalThis.__BOOKQ_GUEST__;
    vi.unstubAllGlobals();
  });

  it('redeem fetch failure → error toast, no join', async () => {
    globalThis.__BOOKQ_GUEST__ = 'true';
    const fetchMock = vi.fn(() => Promise.reject(new Error('net')));
    vi.stubGlobal('fetch', fetchMock);
    capablePair();
    const joinGuest = window.PairController.joinGuest;
    setHash(GH);
    fireHash();
    await flush();
    expect(joinGuest).not.toHaveBeenCalled();
    expect(window.showErrorToast).toHaveBeenCalled();
    vi.unstubAllGlobals();
  });

  it('redeem failure with no navigation restores the invite hash', async () => {
    globalThis.__BOOKQ_GUEST__ = 'true';
    const fetchMock = vi.fn(() => Promise.reject(new Error('net')));
    vi.stubGlobal('fetch', fetchMock);
    capablePair();
    window.urlRestoreGen = 7;
    setHash(GH);
    fireHash();
    await flush();
    // Same urlRestoreGen → the invite still owns the bar; restore it so a
    // manual reload can retry the redeem.
    expect(location.hash).toBe(GH);
    delete window.urlRestoreGen;
    vi.unstubAllGlobals();
  });

  it('redeem failure after navigation does NOT clobber the new view URL', async () => {
    globalThis.__BOOKQ_GUEST__ = 'true';
    let rejectFetch;
    const fetchMock = vi.fn(
      () => new Promise((_, rej) => { rejectFetch = rej; }));
    vi.stubGlobal('fetch', fetchMock);
    capablePair();
    window.urlRestoreGen = 7;
    setHash(GH);
    fireHash();
    expect(location.hash).toBe('');            // invite consumed
    // User opens a work while the redeem is still in flight — loadImages
    // claims a new generation.
    window.urlRestoreGen = 8;
    setHash('#/view/works%2Fw1?p=0');
    rejectFetch(new Error('net'));
    await flush();
    // The stale invite must not overwrite the work's URL.
    expect(location.hash).toBe('#/view/works%2Fw1?p=0');
    expect(window.showErrorToast).toHaveBeenCalled();
    delete window.urlRestoreGen;
    vi.unstubAllGlobals();
  });

  it('guest active session is never torn down — panel opens, NO redeem', async () => {
    globalThis.__BOOKQ_GUEST__ = 'true';
    const fetchMock = vi.fn(() => Promise.resolve({ ok: true }));
    vi.stubGlobal('fetch', fetchMock);
    const open = vi.fn();
    // pairActive() true — covers a bound pair in ANY surface (incl. an
    // 'error' state still holding sessionId), a saved-creds boot rejoin
    // in flight, and a foreign tab heartbeating the pair.
    capablePair({ pairActive: vi.fn(() => true) });
    const joinGuest = window.PairController.joinGuest;
    window.PairUI = { open };
    setHash(GH);
    fireHash();
    await flush();
    // The guard runs BEFORE redeem: clicking another invite must not swap
    // the guest cookie out from under the running pair. The token stays
    // in the URL — after the pair ends a reload can still take it.
    expect(fetchMock).not.toHaveBeenCalled();
    expect(joinGuest).not.toHaveBeenCalled();
    expect(open).toHaveBeenCalled();
    expect(location.hash).toBe(GH);
    vi.unstubAllGlobals();
  });

  it('member composite QR ignores a foreign-tab pair but respects local pairing', async () => {
    capablePair({
      pairActive: vi.fn(() => true),       // foreign tab heartbeat
      pairActiveLocal: vi.fn(() => false), // this tab is free
    });
    const join = window.PairController.join;
    window.PairUI = { open: vi.fn() };
    setHash(GH);
    fireHash();
    expect(join).toHaveBeenCalledWith('123456');
    expect(window.PairUI.open).toHaveBeenCalled();

    join.mockClear();
    window.PairController.pairActiveLocal = vi.fn(() => true);
    setHash(GH);
    fireHash();
    expect(join).not.toHaveBeenCalled();
    expect(location.hash).toBe(GH);   // retryable after the local pair ends
  });

  it('stale shell without joinGuest — no redeem, reload toast, URL kept', async () => {
    const fetchMock = vi.fn(() => Promise.resolve({ ok: true }));
    vi.stubGlobal('fetch', fetchMock);
    window.PairClient = { supportsGuest: true };
    window.PairController = {
      state: { status: 'idle' }, pairActive: vi.fn(() => false),
    };                                                      // no joinGuest
    setHash(GH);
    fireHash();
    await flush();
    expect(fetchMock).not.toHaveBeenCalled();
    expect(window.showErrorToast).toHaveBeenCalled();
    // The invite is NOT consumed — the reload we nudge can retry it.
    expect(location.hash).toBe(GH);
    vi.unstubAllGlobals();
  });

  it('new controller + stale PairClient — no redeem, reload toast, URL kept', async () => {
    const fetchMock = vi.fn(() => Promise.resolve({ ok: true }));
    vi.stubGlobal('fetch', fetchMock);
    // joinGuest/pairActive exist on the controller but the cached old
    // pairClient module can't produce a joinGuest-capable client — the
    // supportsGuest marker is absent, so redeem must not run.
    capablePair();
    window.PairClient = {};
    setHash(GH);
    fireHash();
    await flush();
    expect(fetchMock).not.toHaveBeenCalled();
    expect(window.showErrorToast).toHaveBeenCalled();
    expect(location.hash).toBe(GH);
    vi.unstubAllGlobals();
  });

  it('controller without pairActive (partial skew) — no redeem', async () => {
    const fetchMock = vi.fn(() => Promise.resolve({ ok: true }));
    vi.stubGlobal('fetch', fetchMock);
    window.PairClient = { supportsGuest: true };
    window.PairController = {
      state: { status: 'idle' }, joinGuest: vi.fn(),
    };                                                      // no pairActive
    setHash(GH);
    fireHash();
    await flush();
    expect(fetchMock).not.toHaveBeenCalled();
    expect(window.showErrorToast).toHaveBeenCalled();
    expect(location.hash).toBe(GH);
    vi.unstubAllGlobals();
  });

  it('malformed guest hash falls through — no redeem call', async () => {
    const fetchMock = vi.fn(() => Promise.resolve({ ok: true }));
    vi.stubGlobal('fetch', fetchMock);
    capablePair();
    setHash('#/join/123456?gt=short');
    fireHash();
    await flush();
    expect(fetchMock).not.toHaveBeenCalled();
    vi.unstubAllGlobals();
  });
});

describe('applyUrlState — dead links & guards (UX/risk)', () => {
  function fireHash() {
    window.dispatchEvent(new Event('hashchange'));
  }

  it('dead browse path clears the hash back to canonical root', () => {
    window.treeLoaded = true;
    window.viewMode = 'tile';
    window.getNodeAt = () => null;            // path does not resolve
    window.updateBrowseHeader = vi.fn();
    window.renderView = vi.fn();
    setHash('#/browse/ghost-folder?v=list');
    fireHash();
    // "a dead or empty folder clears the hash" — unconditional, ?v= too
    expect(location.hash).toBe('');
    expect(window.currentBrowsePath).toBeNull();
  });

  it('resetToTop fallback opens the sidebar through the semantic transition API', () => {
    document.body.insertAdjacentHTML(
      'beforeend', '<div id="sidebar"></div><div id="viewer"></div>');
    const events = [];
    const fn = (e) => events.push(e);
    window.addEventListener('bookq:sidebar-transition', fn);
    window.renderView = vi.fn();
    window.updateBrowseHeader = vi.fn();

    window.resetToTop();

    expect(document.getElementById('sidebar').classList.contains('open')).toBe(true);
    expect(events).toHaveLength(1);
    expect(events[0].detail).toMatchObject({
      open: true,
      explicit: false,
      source: 'viewer-teardown',
    });
    window.removeEventListener('bookq:sidebar-transition', fn);
  });

  it('viewer hash loads the DECODED folder via loadImages', () => {
    window.treeLoaded = true;
    window.PairedView = undefined;
    const load = vi.fn();
    window.loadImages = load;
    window.FolderVisibility = { guardPath: () => 'ok', showAll: false };
    setHash('#/view/a%20b%2Fc?p=2');
    fireHash();
    expect(load).toHaveBeenCalledWith('a b/c');
  });

  it('hidden folder guard redirects to top instead of loading', () => {
    window.treeLoaded = true;
    const load = vi.fn();
    const redirect = vi.fn();
    window.loadImages = load;
    window.redirectHiddenToTop = redirect;
    window.FolderVisibility = { guardPath: () => 'hidden', showAll: false };
    setHash('#/view/secret/p=0'.replace('p=0','') + '?p=0');
    setHash('#/view/secret?p=0');
    fireHash();
    expect(redirect).toHaveBeenCalled();
    expect(load).not.toHaveBeenCalled();
  });
});
