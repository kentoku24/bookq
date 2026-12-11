# Track U measurement checkpoint (2026-12-12)

Device CP08-J1, quick tunnel `https://ringtone-defined-explicit-ruby.trycloudflare.com`.

## Completed
- Harness blocker fixed: `PocBlackBoxBenchmark` now uses explicit component `<targetPackage>/.MainActivity`; MAIN+LAUNCHER package resolution failed on CP08-J1 because the activities do not declare CATEGORY_DEFAULT.
- `run-android-bench.sh` rewritten for direct `am instrument`, robust log capture and device JSON pull.
- Baseline `dev.bookq.reader`: OK 3/3, results in `baseline.json`.
- Flutter `dev.bookq.pocflutter`: OK 3/3, results in `flutter.json`.
- CMP `dev.bookq.poccmp`: coldStartup and swipeTurn measured in `cmp.json`; tapTurn still fails before metrics with `Observed no renderthread slices in trace` even though a manual `adb shell input tap 180 960` visibly advances from 1/60 to 2/60. `App.kt` now uses an initial-pass manual tap detector because HorizontalPager consumes normal tap gestures; this fixed real tap behavior but not Macrobenchmark frame capture.

## Measured headline values
- baseline cold TTID/TTFD p50: 489.6/897.4 ms; tap p99 CPU/overrun 14.5/8.3 ms; swipe p99 18.0/14.2 ms.
- Flutter cold TTID/TTFD p50: 583.5/583.5 ms; tap p99 CPU/overrun 5.6/22.7 ms; swipe p99 5.4/24.5 ms.
- CMP cold TTID p50: 432.8 ms (no TTFD); swipe p99 CPU/overrun 35.2/51.7 ms.

## Not yet done
- CMP tapTurn measurement/fix.
- Memory measurements and final binary-size table.
- iPhone build/smoke for Flutter and CMP.
- docs/client-unification/poc-flutter.md and poc-cmp.md plus docs-only PRs.
- cleanup `docker rm -f bookq-poc-quick-tunnel` when all done.
