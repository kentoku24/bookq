import { describe, it, expect, beforeEach, afterEach } from 'vitest';

const TRANSITION = 'bookq:sidebar-transition';
const SETTLED = 'bookq:viewer-restore-settled';

function mount(open = true) {
  document.body.innerHTML =
    `<aside id="sidebar" class="${open ? 'open' : ''}"></aside>` +
    '<div id="viewer"></div>';
}

function capture(type) {
  const events = [];
  const fn = (e) => events.push(e);
  window.addEventListener(type, fn);
  return {
    events,
    stop() { window.removeEventListener(type, fn); },
  };
}

describe('SidebarUI semantic transitions', () => {
  const stoppers = [];

  function cap(type) {
    const c = capture(type);
    stoppers.push(c.stop);
    return c;
  }

  beforeEach(() => {
    mount(true);
    if (window.SidebarUI) window.SidebarUI.settleViewerRestore();
  });

  afterEach(() => {
    while (stoppers.length) stoppers.pop()();
    if (window.SidebarUI) window.SidebarUI.settleViewerRestore();
  });

  it('mutates close state and emits its provenance in one synchronous event', () => {
    const api = window.SidebarUI;
    expect(api).toBeTruthy();
    const transitions = cap(TRANSITION);

    api.close({explicit: true, source: 'user'});

    expect(document.getElementById('sidebar').classList.contains('open')).toBe(false);
    expect(document.getElementById('viewer').classList.contains('sidebar-open')).toBe(false);
    expect(document.getElementById('sidebar').hasAttribute('inert')).toBe(true);
    expect(transitions.events).toHaveLength(1);
    expect(transitions.events[0].detail).toMatchObject({
      open: false,
      explicit: true,
      source: 'user',
    });
  });

  it('mutates open state and emits its provenance in one synchronous event', () => {
    const api = window.SidebarUI;
    expect(api).toBeTruthy();
    api.close({explicit: false, source: 'test'});
    const transitions = cap(TRANSITION);

    api.open({explicit: true, source: 'user-toggle'});

    expect(document.getElementById('sidebar').classList.contains('open')).toBe(true);
    expect(document.getElementById('viewer').classList.contains('sidebar-open')).toBe(true);
    expect(document.getElementById('sidebar').hasAttribute('inert')).toBe(false);
    expect(transitions.events).toHaveLength(1);
    expect(transitions.events[0].detail).toMatchObject({
      open: true,
      explicit: true,
      source: 'user-toggle',
    });
  });

  it('does not invent a semantic transition for a no-op mutation request', () => {
    const api = window.SidebarUI;
    expect(api).toBeTruthy();
    api.close({explicit: false, source: 'test'});
    const transitions = cap(TRANSITION);

    api.close({explicit: true, source: 'user'});

    expect(transitions.events).toHaveLength(0);
  });

  it('clears boot restoration before consumers observe the first semantic transition', () => {
    const api = window.SidebarUI;
    expect(api).toBeTruthy();
    const transitions = cap(TRANSITION);
    const settled = cap(SETTLED);
    let pendingDuringTransition = null;
    const probe = () => { pendingDuringTransition = api.viewerRestorePending(); };
    window.addEventListener(TRANSITION, probe);
    stoppers.push(() => window.removeEventListener(TRANSITION, probe));

    api.beginViewerRestore();
    expect(api.viewerRestorePending()).toBe(true);
    api.close({explicit: false, source: 'viewer-restore'});

    expect(pendingDuringTransition).toBe(false);
    expect(api.viewerRestorePending()).toBe(false);
    expect(transitions.events).toHaveLength(1);
    expect(settled.events).toHaveLength(1);
  });

  it('settles boot restoration explicitly without a sidebar transition, exactly once', () => {
    const api = window.SidebarUI;
    expect(api).toBeTruthy();
    const transitions = cap(TRANSITION);
    const settled = cap(SETTLED);

    api.beginViewerRestore();
    expect(api.settleViewerRestore()).toBe(true);
    expect(api.settleViewerRestore()).toBe(false);

    expect(api.viewerRestorePending()).toBe(false);
    expect(transitions.events).toHaveLength(0);
    expect(settled.events).toHaveLength(1);
  });
});
