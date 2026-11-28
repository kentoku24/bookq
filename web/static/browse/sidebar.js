/* bookq browse/sidebar — sidebar state transitions as synchronous facts.
 * Plain global script, loaded before hash/pair modules.
 *
 * The sidebar's visual state and its provenance are one atomic fact: every
 * API-driven mutation is followed synchronously by a CustomEvent named
 * bookq:sidebar-transition whose frozen detail is {open, explicit, source}.
 * Consumers must not reconstruct causality from MutationObserver timing or
 * mutable side-band tokens. `explicit` means a direct user open/close
 * gesture; `source` is the producer's causal label (user, mirror,
 * viewer-restore, viewer-teardown, hidden-redirect, …).
 *
 * Viewer-restoration boot state is not transition provenance, so it is kept
 * as explicit SidebarUI state rather than encoded in another global token.
 * On a #/view/... boot the HTML-initial open sidebar is provisional DOM,
 * not evidence of browsing. The first real semantic transition supersedes
 * that DOM and clears the pending state before transition consumers run;
 * navigation paths that leave the sidebar unchanged call
 * settleViewerRestore() explicitly. The settle event exists only so senders
 * can flush after that non-transition terminal classification.
 */
(function () {
  'use strict';

  var TRANSITION_EVENT = 'bookq:sidebar-transition';
  var SETTLED_EVENT = 'bookq:viewer-restore-settled';
  var _pendingViewerRestore = false;

  try {
    // sidebar.js runs during the initial defer-script evaluation. A viewer
    // hash at that instant is boot restoration input, not a later navigation.
    if (typeof location !== 'undefined' && location.hash &&
        location.hash.indexOf('#/view/') === 0) {
      _pendingViewerRestore = true;
    }
  } catch (e) { /* conservative: no boot gate in non-browser test envs */ }

  function _sidebar() {
    return typeof document === 'undefined' ? null :
      document.getElementById('sidebar');
  }
  function _viewer() {
    return typeof document === 'undefined' ? null :
      document.getElementById('viewer');
  }
  function isOpen() {
    var s = _sidebar();
    return !!(s && s.classList && s.classList.contains('open'));
  }
  function syncA11y() {
    var s = _sidebar();
    if (!s) return;
    var open = isOpen();
    if (open) {
      s.removeAttribute('inert');
      s.removeAttribute('aria-hidden');
    } else {
      s.setAttribute('inert', '');
      s.setAttribute('aria-hidden', 'true');
    }
  }
  function _dispatchSettled() {
    try { window.dispatchEvent(new Event(SETTLED_EVENT)); }
    catch (e) { console.warn(e); }
  }

  function transition(open, opts) {
    opts = opts || {};
    var s = _sidebar();
    if (!s) return null;
    var v = _viewer();
    var next = !!open;
    var wasOpen = s.classList.contains('open');
    if (wasOpen === next) return null;

    if (next) {
      s.classList.add('open');
      if (v) v.classList.add('sidebar-open');
    } else {
      s.classList.remove('open');
      if (v) v.classList.remove('sidebar-open');
    }
    syncA11y();

    var source = typeof opts.source === 'string' && opts.source ?
      opts.source : (opts.explicit ? 'user' : 'programmatic');
    var detail = Object.freeze({
      open: next,
      explicit: !!opts.explicit,
      source: source,
    });
    // The transition itself supersedes the provisional boot DOM. Clear the
    // boot gate before consumers observe the transition so an explicit
    // post-boot open is already send-eligible; the settle event below is
    // the flush signal for consumers that gate on it.
    var settle = _pendingViewerRestore;
    _pendingViewerRestore = false;
    try {
      window.dispatchEvent(new CustomEvent(TRANSITION_EVENT, {detail: detail}));
    } catch (e) { console.warn(e); }
    if (settle) _dispatchSettled();
    return detail;
  }

  function open(opts) { return transition(true, opts); }
  function close(opts) { return transition(false, opts); }

  function beginViewerRestore() {
    _pendingViewerRestore = true;
  }
  function settleViewerRestore() {
    if (!_pendingViewerRestore) return false;
    _pendingViewerRestore = false;
    _dispatchSettled();
    return true;
  }
  function viewerRestorePending() {
    return _pendingViewerRestore;
  }

  window.SidebarUI = {
    apiVersion: 1,
    TRANSITION_EVENT: TRANSITION_EVENT,
    SETTLED_EVENT: SETTLED_EVENT,
    transition: transition,
    open: open,
    close: close,
    isOpen: isOpen,
    syncA11y: syncA11y,
    beginViewerRestore: beginViewerRestore,
    settleViewerRestore: settleViewerRestore,
    viewerRestorePending: viewerRestorePending,
  };
})();
