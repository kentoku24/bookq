# PoC 結果: Compose Multiplatform UI 共有 (Track U) — 最小リーダー実機計測

- **実施**: 2026-12-12 · **PoC ブランチ**: `ai/723-poc-ui` (main 非マージ、`poc/cmp-reader/`)
- **親 issue**: #723 · **入力**: parity matrix (PR #724)、pre-screening (PR #725)、Track L (PR #726)
- **計測機**: CP08-J1 / Android 15 / Unisoc T620 (`ums9230`) / Mali / 1200×1920 / 90Hz
- **候補版**: Kotlin 2.5.0、Compose Multiplatform 1.13.0、Coil 3.6.3、Ktor 3.1.0

## TL;DR

CMP は `HorizontalPager(reverseLayout = true)` で **programmatic page turn が視覚的にアニメーションせず、Macrobenchmark に renderthread slice が出ない**実装上の罠を踏んだ。shipping Android と同じく `CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Rtl)` + 通常方向 pager に変えると tap/swipe 双方を計測可能になった。修正後の frame 性能は Flutter より悪く、positive-overrun 率は tap 78.7% / swipe 76.1%。memory と APK size は最も小さい。iPhone build/smoke は完了しグリッド表示を確認したが、画像長時間読書の memory pressure は未検証のまま残る。CMP UI 共有は「不可能」ではないが、少なくとも Android pager 性能と iOS 画像メモリの両方に追加工学が必要な候補という結果になった。

## 1. PoC 実装範囲

Flutter と同一 spec: TEST_MODE サーバ、タイルグリッド、RTL strip pager、30/40/30 tap zone、見開き、prefetch、reading-position PUT。shared Compose UI は `shared/src/commonMain`、Android app は `androidApp`、iOS shell は `iosApp`。

## 2. reverseLayout 問題と修正

当初は RTL を `HorizontalPager(reverseLayout = true)` で実装した。実入力タップは届き、pager state も `page 0 → 1` に遷移したが、screen recording では中間 frame が描かれず、Macrobenchmark は `Observed no renderthread slices in trace` で失敗した。`animateScrollToPage`、手動 `scroll`/`dispatchRawDelta`、即時 `scrollToPage` のいずれでも同じだった。

shipping Android の実装に合わせ、`LocalLayoutDirection provides LayoutDirection.Rtl` で pager 方向を作り `reverseLayout` は使わない形に変更したところ、同じ harness で tap/swipe/cold の 3 tests が全て PASS した。これは計測 artifact だけでなく、CMP 1.13 の `reverseLayout` pager を programmatic scroll した場合の実表示リスクとして扱うべき発見である。

## 3. Android 実機結果

| 指標 | 現行 Android baseline | Flutter PoC | CMP PoC |
|---|---:|---:|---:|
| cold TTID p50 / p99 ms | 480.6 / 516.5 (n=5) | 592.0 / 617.6 (n=10) | **450.1 / 464.3** (n=10, TTFD なし) |
| cold TTFD p50 / p99 ms | 847.6 / 967.4 (n=5) | 592.0 / 617.6 (TTID と同値) | 未出力 |
| tap CPU p50 / p99 ms | 5.39 / 19.49 | **3.81 / 5.49** | 5.59 / 16.83 |
| tap overrun p50 / p99 ms | 2.16 / 18.00 | **-5.02 / -2.54** | 1.19 / 12.67 |
| tap positive-overrun | 88.75% | **0.0%** | 78.70% |
| swipe CPU p50 / p99 ms | 6.83 / 19.78 | **3.08 / 5.36** | 5.18 / 23.01 |
| swipe overrun p50 / p99 ms | 2.07 / 20.56 | **-5.88 / -3.39** | 0.97 / 18.73 |
| swipe positive-overrun | 91.14% | **0.12%** | 76.14% |
| total PSS | 56.2MB | 142.1MB | **39.4MB** |
| APK size | 23.7MB | 15.8MB | **2.36MB** |

方法と caveat は `poc-flutter.md` §2-4 と同じ。特に cold startup は TTFD の定義が 3 実装で揃っていないため順位付けに使わない。

## 4. 解釈

- RTL 修正後でも CMP の frame overrun は Flutter より明確に悪い。baseline に近い分布だが、baseline は shipping の複雑な実装なので「CMP が native Android 並」とは言えない。
- CMP の memory と APK は小さい。ただし Android のみの結果であり、Track U で問題だった **CMP iOS/Skiko の画像 decode・cache・memory pressure 連携**は iOS smoke (起動+グリッド表示) だけでは検証できていない。pre-screening の主要懸念は解消していない。
- `reverseLayout` の問題は回避可能だが、framework 固有の pager 挙動を shipping implementation に合わせて回避する必要があった。UI 共有で platform 差を吸収するはずの層で、platform 側の知識を必要とした点は運用コストの証拠である。

## 5. iPhone build/smoke

**完了** (2026-12-12)。`Ken's 17` (iOS 27.2.1) で release build → install → launch → グリッド表示まで確認した。コンテンツは `https://bookq-dev.mats.dpdns.org` から Cloudflare Access の service token (Info.plist 注入、`Main_ios.kt` 経由) 付きで取得されている。踏んだ罠と対処:

- Personal Team の新規 bundle ID の provisioning profile は **Xcode の Apple account session が生きている必要**があり、GUI で sign-in 直後の `xcodebuild -allowProvisioningUpdates` で初めて作成された。Xcode 27 は Mac lock 中の署名処理で session を喪失し得るため、sign-in 後は lock せず即 build すること。
- free developer profile は**同時 install 3 アプリ上限** (`dev.bookq.reader` / `dev.bookq.reader.dev` / PoC で競合)。Flutter PoC を削除して枠を空けて install した。
- install/launch 中の端末 lock は devicectl を `RequestDenied (Locked)` で失敗させる。

## 6. ADR 0004 への入力

- Track L の KMP logic 共有が実用ラインであることと、Track U の CMP UI 共有は分けて評価すべき。**logic 共有の成功は UI 共有の性能・運用性を意味しない**。
- CMP UI 共有は Android で動くが、Flutter に frame 性能で明確に劣り、iOS 画像メモリの最大リスクを未検証のまま残す。現時点で CMP 全面 UI 移行を選ぶ根拠は弱い。
- 次に必要な検証は画像長時間読書での memory pressure (iOS smoke は起動確認のみ)、外部ディスプレイ/webrtc-dc の expect/actual 工数。
