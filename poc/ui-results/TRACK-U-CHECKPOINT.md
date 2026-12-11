# Track U measurement checkpoint (2026-12-12)

CP08-J1 + tunnel `https://ringtone-defined-explicit-ruby.trycloudflare.com`.

## Fixed/confirmed
- Harness uses explicit `<pkg>/.MainActivity`; package-only launcher intent could not resolve because no CATEGORY_DEFAULT.
- `run-android-bench.sh` direct `am instrument` + robust pull/log capture.
- Baseline and Flutter passed all 3 tests. Raw JSON: `baseline.json`, `flutter.json`.
- CMP cold+swipe pass in `cmp.json`; tapTurn remains a reproducible Macrobenchmark failure: `Observed no renderthread slices in trace`.
- CMP tap investigation: HorizontalPager consumed normal taps. Manual initial-pass detector makes real taps work (`input tap` visibly advances page). Instrumented debug showed `pocTapStart page=0` then `pocTapEnd page=1` in ~267ms during Macrobenchmark, yet the trace still contains no renderthread slices. Increasing measure window to 1000ms did not help. This is now likely a CMP-programmatic-pager-animation/Perfetto interaction, not an input or readiness problem. Debug println must be removed before finalizing.
- CMP reader semantics now use `pocReaderLoading` until page list is nonempty, then `pocReader`.

## Current measured values (ms except noted)
- baseline cold TTID/TTFD p50 489.6/897.4; tap p99 CPU/overrun 14.5/8.3; swipe p99 18.0/14.2.
- Flutter cold TTID/TTFD p50 583.5/583.5; tap p99 5.6/22.7; swipe p99 5.4/24.5.
- CMP cold TTID p50 428.5 (no TTFD); swipe p99 35.4/52.5.
- Memory total PSS KB: baseline 56164, Flutter 142093, CMP 39425. Binary bytes: baseline 23672804, Flutter 15766187, CMP ~2.36MB.

## Harness caution
- Harness tap input was changed from UIAutomator `device.click` to shell `input tap` because CMP did not receive UIAutomator clicks. Baseline/Flutter JSON predate this change, so final comparable numbers ideally need rerun after CMP tap is fixed or the limitation is documented.
- Harness currently sleeps 1000ms after tap.

## iOS blocker
- Both Flutter and CMP Kotlin compilation had progressed, but device builds now conclusively fail in Xcode with `No Accounts: Add a new account in Accounts settings` and no profiles. `-allowProvisioningUpdates` does not help because no Xcode Apple account exists. User must add account in Xcode Settings > Accounts.

## Remaining
1. Remove CMP debug println and decide/fix tapTurn measurement or document as limitation.
2. Commit final harness/CMP/results updates.
3. Write `docs/client-unification/poc-flutter.md` and `poc-cmp.md`; create docs-only PRs.
4. If user adds Xcode account, build+install+smoke iPhone for both.
5. Cleanup `docker rm -f bookq-poc-quick-tunnel` when done.
