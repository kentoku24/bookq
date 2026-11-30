import { describe, it, expect, afterEach, vi } from 'vitest';

import '../../static/viewer/pairClient.js';

// The controller composes pairClient + pairSync. Member-drive may be
// advertised only when both sides of that composition understand it.
describe('pairController member-drive composition gate', () => {
  const originalCreateClient = globalThis.PairClient.createClient;

  afterEach(() => {
    globalThis.PairClient.createClient = originalCreateClient;
    delete window.PairController;
    delete window.BOOKQ_BROWSE_SYNC_API;
    delete window.BOOKQ_SIDEBAR_TRANSITION_API;
    window.sessionStorage.removeItem('bookq.readerSync.v1');
  });

  async function advertisedFeatures(marker, opts) {
    vi.resetModules();
    delete window.PairController;
    if (marker === undefined) delete window.BOOKQ_BROWSE_SYNC_API;
    else window.BOOKQ_BROWSE_SYNC_API = marker;
    // The sidebar-transition API ships with app.js in production; tests opt out
    // explicitly to pin the composition failing closed without it.
    if (!(opts && opts.transitionApi === false)) window.BOOKQ_SIDEBAR_TRANSITION_API = 1;
    else delete window.BOOKQ_SIDEBAR_TRANSITION_API;
    const client = {
      create: vi.fn(() => Promise.resolve({})),
      resume: vi.fn(() => Promise.resolve({})),
      subscribe() { return function () {}; },
    };
    const createClient = vi.fn(() => client);
    globalThis.PairClient.createClient = createClient;
    await import('../../static/viewer/pairController.js');
    await window.PairController.create();
    expect(createClient).toHaveBeenCalledTimes(1);
    return createClient.mock.calls[0][0].features;
  }

  it('does not advertise member-drive with a legacy/unversioned pairSync', async () => {
    expect(await advertisedFeatures(undefined)).toEqual(['pair-lifecycle-v1']);
    expect(await advertisedFeatures(1)).toEqual(['pair-lifecycle-v1']);
  });

  it('advertises member-drive when pairSync exposes the transition-aware API', async () => {
    expect(await advertisedFeatures(3)).toEqual(['pair-lifecycle-v1', 'member-drive-v1']);
  });

  it('does not advertise member-drive when the sidebar-transition API is absent', async () => {
    // Partial-SWR hazard: legacy app.js has no sidebar-transition events, so an
    // explicit user close could never emit endBrowse — advertising
    // member-drive would wedge shared browse open server-side.
    expect(await advertisedFeatures(3, {transitionApi: false})).toEqual(['pair-lifecycle-v1']);
  });

  it('does not advertise member-drive when the pairClient generation-forwarding marker is absent', async () => {
    // Partial-SWR hazard: a pre-round-7 pairClient strips browseGeneration
    // in sendUiSync, so tagged frames could never reach the wire — the
    // causal protection would be silently absent while advertised.
    const saved = window.BOOKQ_PAIR_CLIENT_API;
    delete window.BOOKQ_PAIR_CLIENT_API;
    try {
      expect(await advertisedFeatures(3)).toEqual(['pair-lifecycle-v1']);
    } finally {
      window.BOOKQ_PAIR_CLIENT_API = saved;
    }
  });

  it('boot credential resume evaluates the composition after later defer scripts', async () => {
    window.sessionStorage.setItem('bookq.readerSync.v1', JSON.stringify({
      sessionId: 's-boot', memberId: 'm-boot', role: 'leader',
      resumeToken: 'rt-boot',
    }));
    vi.resetModules();
    delete window.PairController;
    delete window.BOOKQ_BROWSE_SYNC_API;
    delete window.BOOKQ_SIDEBAR_TRANSITION_API;
    const client = {
      resume: vi.fn(() => Promise.resolve({})),
      subscribe() { return function () {}; },
    };
    const createClient = vi.fn(() => client);
    globalThis.PairClient.createClient = createClient;

    await import('../../static/viewer/pairController.js');
    // pairSync.js is a later defer sibling in index.html. Its marker must be
    // visible before the controller's boot timer constructs the client.
    window.BOOKQ_BROWSE_SYNC_API = 3;
    window.BOOKQ_SIDEBAR_TRANSITION_API = 1;
    await new Promise((resolve) => setTimeout(resolve, 10));

    expect(createClient).toHaveBeenCalledTimes(1);
    expect(createClient.mock.calls[0][0].features).toEqual(['pair-lifecycle-v1', 'member-drive-v1']);
    expect(client.resume).toHaveBeenCalledTimes(1);
  });
  it('legacy boolean-only clients auto-approve a repeated candidate once', async () => {
    vi.resetModules();
    delete window.PairController;
    window.BOOKQ_BROWSE_SYNC_API = 3;
    window.BOOKQ_SIDEBAR_TRANSITION_API = 1;
    let notify;
    const client = {
      create: vi.fn(() => Promise.resolve({})),
      approve: vi.fn(() => Promise.resolve({approved: true})),
      subscribe(cb) { notify = cb; return function () {}; },
      state: {role: 'leader', joinRequest: true},
    };
    globalThis.PairClient.createClient = vi.fn(() => client);
    await import('../../static/viewer/pairController.js');
    await window.PairController.create();
    notify(client.state);
    notify(client.state);
    expect(client.approve).toHaveBeenCalledTimes(1);
  });

});
