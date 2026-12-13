# PoC 結果: Flutter UI 共有 (Track U) — 最小リーダー実機計測

- **実施**: 2026-12-12 · **PoC ブランチ**: `ai/723-poc-ui` (main 非マージ、`poc/flutter-reader/`)
- **親 issue**: #723 · **入力**: parity matrix (PR #724)、pre-screening (PR #725)、Track L (PR #726)
- **計測機**: CP08-J1 / Android 15 / Unisoc T620 (`ums9230`) / Mali / 1200×1920 / 90Hz
- **候補版**: Flutter 3.47 系 (`pubspec.lock` の SDK constraint `flutter >=3.47.0`, Dart `>=3.14.2`)

## TL;DR

**Flutter は CP08-J1 の黒箱計測で最も良い frame 結果を出した**。tap/swipe とも CPU frame time p99 は 5.4〜5.5ms、positive-overrun 率は tap 0.0% / swipe 0.12% で、少なくともこの最小リーダー負荷では Mali + Impeller リスクは表面化しなかった。一方で total PSS は 142.1MB と 3 実装中最大で、APK は 15.8MB。iPhone 実機 build/smoke は完了し、`bookq-dev.mats.dpdns.org` から Cloudflare Access service token 経由でグリッド表示を確認した。

## 1. PoC 実装範囲

同一 spec の最小リーダーを実装した:

- TEST_MODE サーバ接続、tree/root `poc_series`、leaf volume `vol1`、60 ページ fixture
- タイルグリッドから reader 起動
- RTL の strip pager、30/40/30 tap zone、中央 tap で chrome 切替
- portrait 単ページ / landscape 見開き
- 次 spread の prefetch (`precacheImage`)
- 2 秒後の reading-position PUT

アクセシビリティ marker は `pocGrid` / `pocReader`。`pocReader` は初ページ画像の load 後に出る。

## 2. 計測方法

`android/baselineprofile` の `PocBlackBoxBenchmark` を black-box harness として使い、target APK を入れ替えて同一手順で計測した。compilation mode は `none`。入力は RTL reader の forward 方向に統一し、tap は左 15%、swipe は左から右へ行う。1 iteration ごとに reader を HOT 起動し、cold startup は COLD 起動 10 iterations。

frame 指標は Macrobenchmark/Perfetto の `frameDurationCpuMs` と `frameOverrunMs`。表中の positive-overrun 率は `frameOverrunMs > 0` の割合で、90Hz frame deadline を超えた frame の近似として扱う。

## 3. Android 実機結果

| 指標 | 現行 Android baseline | Flutter PoC | CMP PoC |
|---|---:|---:|---:|
| cold TTID p50 / p99 ms | 480.6 / 516.5 (n=5) | **592.0 / 617.6** (n=10) | 450.1 / 464.3 (n=10, TTFD なし) |
| cold TTFD p50 / p99 ms | 847.6 / 967.4 (n=5) | 592.0 / 617.6 (TTID と同値) | 未出力 |
| tap CPU p50 / p99 ms | 5.39 / 19.49 | **3.81 / 5.49** | 5.59 / 16.83 |
| tap overrun p50 / p99 ms | 2.16 / 18.00 | **-5.02 / -2.54** | 1.19 / 12.67 |
| tap positive-overrun | 88.75% | **0.0%** | 78.70% |
| swipe CPU p50 / p99 ms | 6.83 / 19.78 | **3.08 / 5.36** | 5.18 / 23.01 |
| swipe overrun p50 / p99 ms | 2.07 / 20.56 | **-5.88 / -3.39** | 0.97 / 18.73 |
| swipe positive-overrun | 91.14% | **0.12%** | 76.14% |
| total PSS | 56.2MB | **142.1MB** | 39.4MB |
| APK size | 23.7MB | 15.8MB | 2.36MB |

生データは PoC ブランチの `poc/ui-results/{baseline-final,flutter-final,cmp-final}.json`。memory は reader 到達後に `dumpsys meminfo` を取った一点観測、binary size は arm64 baseline/Flutter APK と CMP release APK のファイルサイズであり、distribution 形式を揃えた最終比較ではない。

## 4. 解釈

### 良い結果

- Mali/Impeller の文献リスクはこの端末・この負荷では出ず、frame 時間は baseline より一貫して短かった。swipe の n=857 は 10 iterations の全 frame 集計で、tail も小さい。
- Flutter は TTID=TTFD を返す。Flutter 側に Android の `reportFullyDrawn` 相当を明示しなかったためであり、少なくとも初期表示までの一意な遅延としては解釈できる。

### 注意

- baseline は shipping app で、PoC より機能・状態・chrome が多い。この表は「同じ黒箱入力に対する最小実装の枠組み性能」と「現行アプリの参考値」であって、同等機能実装後の予測値ではない。
- cold startup は完全比較できない。baseline は `reportFullyDrawn` 済み、Flutter は TTID=TTFD、CMP は TTFD 未出力。ADR では startup 順位付けに使わず、frame/memory/binary-size を主証拠にすべき。
- memory は prefetch 済みページ数とプロセス起動経路の影響を受ける。Flutter の 142MB は大きいが、一点観測であり OOM 傾向の証明ではない。
- CP08-J1 は Vulkan 対応の Android 15 端末。pre-screening で問題になった低 vendor SDK / OpenGLES fallback 環境を代表しない。

## 5. iPhone build/smoke

**完了** (2026-12-12)。`Ken's 17` (iOS 27.2.1) で release build → install → launch → グリッド表示まで確認した。コンテンツは `https://bookq-dev.mats.dpdns.org` から Cloudflare Access の service token header (`CF-Access-Client-Id/Secret`、dart-define 経由) 付きで取得されており、Access 越しの画像到達を含めて動作する。踏んだ罠と対処:

- debug build は iOS 14+ で Flutter tooling/Xcode 以外からの起動がブロックされる interstitial が出る。実機 smoke には **release (or profile) build が必須**。
- Personal Team 証明書は端末側で 設定 → 一般 → VPNとデバイス管理 からの**手動「信頼」が初回必須**。
- install/launch 中に端末が lock されていると devicectl が `RequestDenied (Locked)` で失敗する。操作中は端末を unlock 維持する。
- free developer profile は同時 install 3 アプリ上限。検証後の Flutter PoC は枠確保のため端末から削除済み (再 install はいつでも可能)。

## 6. ADR 0004 への入力

- Flutter は **Android frame 性能では合格**。少なくとも K1 の CP08-J1 実測 kill criterion はクリアした。
- 共有 UI に進む場合の主要懸念は performance ではなく、(a) WebRTC data channel 等 capability plugin の運用、(b) web を置換しない前提での 2 プラットフォーム間共有範囲、(c) メモリ余裕。iOS 実機 smoke はクリア済み。
- 次に必要な検証は、最小 PoC ではなく画像 cache/offline/pairing を含む vertical slice の memory/長時間読書計測。
