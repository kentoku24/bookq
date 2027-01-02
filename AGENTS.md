# AGENTS.md — ボット運用規約 (bookq)

このリポジトリで動作する AI ボット (opencode) の共通規約。すべての自動化ワークフロー (implement / research) はこれに従うこと。

## 1. ブランチ命名

```
ai/<issue番号>-<slug>
```

例 (issue-track): `ai/42-add-login-endpoint`

- `main` への直接 push は禁止 (`opencode.json` の permission で deny 済み)
- feature branch (`ai/*`) からの push と PR 作成は許可
- issue-track（bot/auto）：`ai/<issue番号>-<slug>`（従来通り。`ai/implement`・`ai/research`・bridge 経由は必須）。
- plan-track（local /start-work）：`ai/<slug>`（番号なし。`.omo/plans/<slug>.md` が spec。番号不明時の捏造は禁止）。
- bot 経路（`ai/implement`・`ai/research`・bridge）では issue-track を使用すること。plan-track の使用は禁止。
- plan-track の slug は `^[0-9]+-` に一致させないこと（`ai/42-foo` との衝突防止）。plan slug は `.omo/plans/<stem>.md` を verbatim 使用し再導出しない。
- 形式: `ai/<N>-<slug> OR ai/<slug>`（issue-track OR plan-track）。

## 2. PR タイトル形式

```
<type>(ai): <要約> (#N)
```

- issue-track では `N` は必ず issue 番号を参照すること (必須)
- `type` は `feat` / `fix` / `docs` / `chore` / `refactor` / `test` など conventional commits 準拠
- 例: `feat(ai): ログインAPIエンドポイント追加 (#42)`
- issue-track（bot/auto）：`<type>(ai): <要約> (#N)`（従来通り。`N` は issue 番号必須、本文は `Closes #N`＋テスト考慮事項。詳細は §4 参照）。
- plan-track（local /start-work）：`<type>(ai): <要約>`（番号なし。本文に `Plan: .omo/plans/<slug>.md` の必須記載＋merge-base SHA 併記＋テスト考慮事項。詳細は §4 参照。`Related #N` は昇格時のみ任意追記。番号不明時の捏造は禁止）。
- 後付け昇格（任意・PR オープン前の未マージ作業のみ）：`gh issue create --title "<plan題>" --body "$(cat .omo/plans/<slug>.md)"` で `#N` を払出し、本文に `Closes #N` 追記可。PR オープン後の `git branch -m` は禁止し、必要なら skill 既存の replacement-PR 方式（fresh branch に cherry-pick、旧 PR は superseded で close）。
- plan-track の PR オープン中は plan ファイルを編集しない（可変ファイル参照の腐敗防止）。

## 3. スラッグ規則

issue タイトルからスラッグを生成する:

1. 小文字化
2. 空白 → ハイフン (`-`)
3. 英数字以外の文字を除去
4. **50 字以内** に切り詰め

例: issue タイトル `Add Login Endpoint!` → `add-login-endpoint`

## 4. implement タスク

- 小さなインクリメンタルコミットを積む (巨大な単発コミット禁止)
- コミットメッセージは conventional commits 形式
- PR 本文には**テストに関する考慮事項**を必ず記載する (実施したテスト、影響範囲、確認方法)
- live 実データ回帰 (`BOOKQ_LIVE_ROOT=... ./scripts/live-regress.sh`) の実施有無も PR 本文に記載する。live のフォルダ名はコード・ログ・レポートに出さない (tests/live/README.md の漏洩防止ルール遵守)
- テスト実行は §7「テスト」記載の `uv run --with ...` コマンドのみを使うこと。bare `python`/`pytest` は依存不足 (playwright/pytest/PIL 等) で失敗する (#635)

## 5. research タスク

- 調査結果の**要約コメントを issue に投稿**する
- 詳細レポートは `docs/reports/YYYY-MM-DD-<slug>.md` に保存する
  - 例: `docs/reports/2026-08-24-llm-provider-comparison.md`

## 6. 権限まわりの注意

- `.env` の読み取りは opencode の permission システムによりデフォルトで deny される
- `main` 保護・破壊的操作 (`rm -rf`, force push, POST リクエスト等) の deny ルールは `opencode.json` を参照

## 7. bookq 固有の注意

### Python 実装の削除済み (#410 Phase 3b: #503)

- **本番バックエンドは viewer-rs (Rust) のみ** (#409)。Python `viewer` / `py-rollback` profile、`app/`、`Dockerfile`、`requirements.txt` は #503 で source tree から削除済み — rollback は git history からの再 build。修正は `rust/` 側に行う。以下に残る `app/` パス言及は Rust 側の port 元を示す歴史参照（例: `rust/viewer-rs/src/folders.rs` の `Ports app/routes.py` コメント）。

### フォルダツリー / scanner

- `rust/viewer-rs/src/tree.rs` `scan_tree` (ex-`app/scanner.py:92`) — 単一子フォルダの flatten: 画像がなく子が 1 つだけのフォルダは親にホイストされ `name` のみが `parent/child` に書き換わる。`thumb`/`thumbs` は書き換え不要 — フォルダ相対のためフロントが `/image/<_fullPath>/<thumb>` として解決する (`web/static/thumbs/resolveCover.js:11-16`, `_fullPath` は `web/static/app.js:1308` で構築)。prefix を付与しないこと。
- 変更時は `web/templates/index.html` のサムネ参照と整合させること。`thumbs` (2+ サブフォルダに thumb がある時のみ) による multi-thumb グリッド分岐がある。

### URL ハッシュ状態 / Viewer

- `web/static/browse/hash.js` `applyUrlState` (490L, 単一 `hashchange` リスナ) — ビューア状態は URL ハッシュ `#/view/<folder>?p=<page>`、ブラウズ階層は `#/browse/<path>` で管理。`web/static/app.js` (3252L composition root IIFE) は `window.parseViewerHash / window.applyUrlState` へ委譲し `window.urlRestoring` / `window.urlRestoreGen` でミラー共有。`hashchange` のみをリッスンし `popstate` と二重登録しないこと。`urlRestoring` / `urlRestoreGen` トークンで競合する非同期 load をガードする。
- `web/templates/index.html` — ~230行 shell (`{% if not user %}` でログイン/ビューア分岐)。inline snippet は `__BOOKQ_TEST_MODE__`・thumb_perf probe・stale-shell watchdog (最後尾)。watchdog は inline 必須 — navigate は NetworkFirst で常に最新、`/static/*` は SWR で旧 precache を返し得るため、swappable な asset 内では自身の staleness を検出できない。不整合検出時は `bookq-shell-*` 内の `.js` エントリのみ削除 (`/`・offline.html・画像は残す — オフライン起動を壊さない) → SW update 促進 → sessionStorage ガード付きで不整合連続中はタブ毎に最大1回 reload (健全ロードでガードは解除)。test mode と `navigator.onLine===false` では修復しない。JS は外部分割: `web/static/app.js` 3252L composition root + ~20 modules (`offline-core.js`, `thumbs/resolveCover.js`, `browse/sidebar.js`, `browse/hash.js`, `browse/render.js`, `browse/scroll.js`, `search/facets.js`, `offline/storeAdapter.js`, `thumbs/prefetch.js`, `viewer/spread.js`, `viewer/navigation.js`, `viewer/gesture.js`, `viewer/zoom.js`, `viewer/overview.js`, `viewer/pairUI.js`, `viewer/pairModel.js`, `viewer/pairedView.js`, `viewer/pairTransport.js`, `viewer/pairClient.js`, `viewer/pairController.js`, `browse/pairSync.js` + vendor `qrcode.min.js`/`jsQR.min.js` + 未認証側 `login.js`; `index.html` の defer 順; CSS は `style.css` 内包)。ビルドステップなし。編集後は再起動不要 (viewer-rs が `BOOKQ_WEB_DIR` を直接 serve し、template 変更を即時反映)。

### API spec / codegen

- `api/` または `scripts/api/` 配下を変更したら `./scripts/api/codegen.sh` を実行し、生成物 (`api/dist/*.json`、`web/static/api/api-types.d.ts`) を同じコミットに含めること。生成物の手編集は禁止 — `api-spec-lint` の codegen-drift ジョブが stale な生成物を検出して PR を落とす (#636)。codegen.sh は `npx` (openapi-typescript) と `uv run` (pyyaml) を使う — CI では両方 agent フェーズ前に用意済み。契約の正本規約は `api/README.md`。

### Rust フォーマット (#704)

- Rust コードは rustfmt-clean が前提 — `.github/workflows/rust.yml` の `fmt` ジョブが `cargo fmt --all -- --check` を強制する。`rust/**` を変更するコミット前に `cd rust && cargo fmt --all` を通すこと。
- rustfmt.toml は置かず default style のまま。toolchain は CI・ローカルとも floating `stable` channel — 大きめの format 適用前には `rustup update stable` で rustfmt 版差による drift を避ける。
- 大規模 format コミットの blame ノイズは `.git-blame-ignore-revs` で吸収する (`git config blame.ignoreRevsFile .git-blame-ignore-revs`)。

### テスト

```bash
uv run --with pytest --with playwright --with-requirements requirements-dev.txt pytest tests/ -q
```

- `BOOKQ_TEST_MODE=true` が必須 — viewer-rs が起動時に読み、OAuth をバイパスして mock user を返す。
- `LIBRARY_DIR` を一時ディレクトリに向ける (`tests/conftest.py` が合成ツリーを生成)。
- `--with-requirements requirements-dev.txt` の付与を省略しないこと (pillow/httpx 等の fixture 依存が入る)。
- pytest 起動時に `scripts/test-preflight.sh` が conftest `pytest_sessionstart` から自動実行される。repo があるボリュームの空きが `BOOKQ_MIN_FREE_GB` (既定 25GiB, `disk-guard --check` と同一) を下回ると、安全な残骸 (stale/マージ済み他worktreeの `rust/target`・`ios/build`・android ビルド出力、`.worktrees/` の孤児dir、uv cache、古い `pytest-*` tmp、`ms-playwright` 旧バージョン、停止中かつ未使用の Simulator の壁紙スナップショット) を回収してから再チェックし、それでも不足なら容疑者リスト付きで abort する。`BOOKQ_WARN_FREE_GB` (既定 40GiB) 未満は警告のみ。`--dry-run` で対象列挙、`--clean` で任意タイミングの回収、緊急回避は `BOOKQ_SKIP_PREFLIGHT=1`。CI (`CI` env) ではスキップ — 残留物が世代を跨がない ephemeral runner では閾値未満が正常のため。削除は「stale (> `BOOKQ_STALE_DAYS` 既定7日) or マージ済み」かつ「使用中プロセスの cwd が無い」ものに限定され、自分の worktree は対象外。
- `rust/target` は外付け SSD の**共有** target dir (`BOOKQ_SHARED_TARGET_DIR` で指定、マシン固有パスを repo に持ち込まないため既定値なし) への symlink — worktree ごと ~1.5GB が内蔵SSDを埋めないよう全 worktree で依存成果物を共有する。symlink は `scripts/ensure-cargo-target.sh` が作り、`dev.sh up` と `rs_spawn` の build 前に自動で呼ばれる (gitignore 済みで untracked)。共有先が `/Volumes/` 実マウント外なら従来通り内蔵 `rust/target` を使う。共有のため `cargo clean` は他 worktree のキャッシュも消す点に注意。rs_spawn は毎回 `cargo build` したうえで `deps/viewer_rs-<hash>` の実体パスで spawn する (共有 dir の `debug/viewer-rs` は他 worktree のビルドに上書きされ得るため)。per-checkout 隔離に戻したい場合は `BOOKQ_TARGET_DIR` / `CARGO_TARGET_DIR_BASE` / `CARGO_TARGET_DIR` を `/Volumes/` 配下に設定する — 値は「ルート」で checkout 名のサブdirが付く (#542)。
- 隠しルート機能は viewer-rs (`rust/viewer-rs/src/` visibility/state) + `web/static/browse/visibility.js` (root = 先頭パスセグメント、書庫も対象)。**ライブラリ全体で共有** — 全行が `GLOBAL_USER_KEY` (`"*"`) 配下に保存される。owner HMAC は stale タブ対策として per-user のまま。hide/unhide を書くテストは専用 tmp `BOOKQ_STATE_DIR` を使うこと (conftest が sandbox 済み、共有 server fixture は使わない)。
- **mutation testing はローカル専用** (全量で数時間のため CI 非搭載)。Rust は `scripts/mutation/rust.sh` (cargo-mutants、TMPDIR symlink 必須 — 詳細 `docs/mutation-testing.md`)、JS コア層は `scripts/mutation/js.sh test|mutate` (vitest + StrykerJS、`web/tests/unit/` が `web/static/` の IIFE を直接ロード)。日常は `--in-diff` / ファイルスコープで絞る。

### デプロイ / ネットワーク

- viewer-rs はホストポートを公開しない。到達経路は tailscale サイドカーの `tailscale serve` (HTTPS :443 → viewer-rs:8080)。一般公開は opt-in の cloudflared (compose profile `public`、`CLOUDFLARE_TUNNEL_TOKEN` 設定で `rebuild.sh prd deploy` が有効化) が第 2 の経路になる (#349)。`TS_FUNNEL=1` の Tailscale Funnel (#353) も存在するが、公式の変更不可な帯域上限 (実測 ~数十KB/s/接続) で画像配信には使えない — 公開には使わないこと。`viewer-rs` が `bookq_default` ネットワーク外だと 502 になる。
- 開発環境は `./dev.sh up` で管理 (10スロットプール、project `bookq-dev-pool-XX` 形式。真実は docker label `com.bookq.name` / `com.bookq.pool_slot` のみ)。本番 `docker compose up` を worktree で直接叩かないこと。
- ユーザー設定 (隠しルート等) と読書位置は `user-state` volume の `/var/lib/bookq` (`folder-visibility.sqlite3`、スキーマ v3) に永続化される。隠しルートはユーザー別ではなくライブラリ共有 (グローバル)、読書位置は認証ユーザー別。キャッシュではないのでキャッシュ掃除経路で消さないこと。
- ユーザーと admin は同じ DB の `users` (v3、`role=admin|member`)。**env のメール allowlist は廃止済み**。admin は `viewer-rs users add|remove|list|check` (HTTP 書込みなし、`docker exec` で実行、再起動不要) でのみ変更し、member は CLI に加えて `/admin` の UI から追加・無効化・再有効化できる (admin 行は UI から変更不可)。fresh DB は users が空なので、ログイン前に `users add <email> --role admin` で最初の admin を登録する。`/admin` は admin 以外 404・未認証は 303 `/`。dev は `BOOKQ_TEST_MODE=true` で mock user が常に認証済みになるため、dev に admin を付けると URL 到達者全員が `/admin` に入れる — 検証後は `users add test@example.com --role member` に戻す。詳細は `docs/deployment.md`「ユーザーと admin の管理」。

### iOS Simulator / エージェントによる実機確認

- **Source of truth: `.claude/skills/ios-simulator/SKILL.md`**。エージェントはスキル経由で実行。詳細は `references/` を参照。薄い人間向け要約は `docs/ios-simulator.md`。
- 既定 `iPhone 13`（`SIMULATOR_DEVICE` で変更可）、次は Android 15 1920x1200 Unisoc T620 2.2GHz / Mali-G57。`./scripts/open-simulator.sh <dev-url>` で開く。`simslim` (`brew install mobai-app/tap/simslim`) 導入時は open 時に自動 slim されメモリが ~4x 削減される（`SIMSLIM=0` で無効化）。
- **検証終了時は必ず `./scripts/sim-teardown.sh` を実行して CPU 監査に合格させること**（sim shutdown + Clone 削除 + 残留 diagnose/idb 整理を一括。`--dev-env <name>` で検証用 dev 環境の down まで）。`simctl shutdown` だけでは孤児化した診断・runtime プロセスが残りホスト CPU を食い潰すことがある。xcodebuild test を使った検証は終了まで poll してから片付けること。詳細: `.claude/skills/ios-simulator/references/teardown.md`。
- **ネイティブアプリの実機デプロイは `./scripts/ios-device-deploy.sh`**（paired iPhone へ build → install → launch を一括。`--udid`/`--release`/`--no-launch`/`DEVICE_UDID`/`--prd`/`--dev`）。**prd app (`--prd`, dev.bookq.reader) は main/origin/main からのみ、その他ブランチは dev app (既定) に deploy**（スクリプトが `HEAD == origin/main` を強制）。詳細は `.claude/skills/ios-device-deploy/SKILL.md`。`DEVELOPMENT_TEAM` は pbxproj 記載済みで override 不要。
- **iOS の単体+UI テストは `.github/workflows/ios.yml` が `xcode-27` イメージ（iOS 27 SDK 搭載 runner、2026-10-15 GA・ベース OS は macOS 27。GitHub は Xcode メジャー軸のイメージ体系に移行済みで macos-27 は計画されていない）で実行**（`BookqTests` + `BookqUITests`、TEST_MODE 合成サーバー + シミュレータ）。ローカル再現は `.github/scripts/ios-ui-test.sh`（サーバー起動は各自）。`CODE_SIGNING_ALLOWED=NO` は禁止 — 署名なしアプリは Keychain 書き込みが失敗し AuthManagerTests が落ちる。詳細は `docs/ios-app.md` テスト節。
- **UI テスト実行前の環境衛生チェック（必須・自動化済み）**: `xcodebuild test` / UI テストを回す前に `scripts/ui-test-preflight.sh` を実行する（`.github/scripts/ios-ui-test.sh` 経由なら自動で走る）。stale なテストサーバーの kill・reading-positions 残存の警告・メモリ/SSD の確認と安全なクリーンまで自動で行い、未解決の問題があれば exit 1。WARN が出た項目のみ手動対処が必要。背景: 2026-11-16 に Python 時代の孤立 uvicorn が :8080 を占有し、stale な読書位置 state で `ReaderUITests` が連続失敗した実例あり — 同種の stale サーバーは preflight が自動で除去する。
- **Mac 共有リソースの lease（#797・必須）**: Simulator を使う実行、`xcodebuild` の build/test、性能計測は worktree 横断の `scripts/mac_lease.py` に直列化される。`.github/scripts/ios-ui-test.sh`・`scripts/ios-perf-turns.sh`・`scripts/open-simulator.sh`・`scripts/sim-gesture-battery.sh`・`scripts/reader-sync/verify.py` は内部で自動的に入るため通常通り呼んでよい。直接コマンドを使う場合は `python3 scripts/mac_lease.py run --device <UDID-or-name> -- <command>`、性能計測は `--measure` を付ける。待ち行列と所有者は `python3 scripts/mac_lease.py status`、DerivedData の掃除対象は `python3 scripts/mac_lease.py gc`（実行は `--apply`）。Claude Code hook が direct な `xcodebuild` build/test と状態変更 `simctl` を止める。`ios-ui-test.sh` は GitHub Actions だけ専用 Simulator の初回作成を行い、手元の Mac では無い端末を作らずに既存端末と用意方法を示して終わる。lease 内での create/clone は禁止のまま。
- **ローカルビルドで内蔵SSDを埋めない**。`~/Library/Developer/Xcode/DerivedData` は外付け `/Volumes/Sabrent2T/XcodeData/DerivedData` への symlink で、`ios-ui-test.sh` は worktree ごとに別の DD を使う。ビルドしたセッションは終了時に自分の worktree の `rust/target`（0.3–1.7GB/worktree）と `ios/build` を削除すること。ビルド前後に `~/.local/bin/disk-guard --check`（内蔵の空きが 25GiB 未満なら失敗）を通す。

### Android (`android/`)

- Kotlin + Compose (M3) ネイティブクライアント。minSdk 35、modules `:core` (純 Kotlin) / `:data` (OkHttp+Keystore) / `:app`。詳細は `docs/android-app.md`。
- 必須 env: `JAVA_HOME=$(brew --prefix openjdk@21)` `ANDROID_HOME=$HOME/Library/Android/sdk`。`android/local.properties` に `sdk.dir`。
- テスト+ビルド: `cd android && ./gradlew :core:test :data:testDebugUnitTest :app:testDebugUnitTest :app:lintDebug :app:assembleDebug`。
- UI テスト: `./gradlew :app:connectedDebugAndroidTest`（実機 or CI エミュレータ API 35。`bookqServerUrl` instrumentation arg、既定 `http://127.0.0.1:8080` を `adb reverse` でホストへ転送。素のエミュレータからは `http://10.0.2.2:8080`）。`:data` の androidTest（KeystoreTokenStoreTest、self-instrumenting でサーバー不要）は `./gradlew :data:connectedDebugAndroidTest` — CI の `ui` ジョブでも `am instrument` で実行される。
- 実機検証は CP08-J1: `./dev.sh up <name>` → `./gradlew :app:installDebug` → `adb shell am start -n dev.bookq.reader.debug/dev.bookq.reader.MainActivity --es serverURL $(./dev.sh url <name>)`。端末に Tailscale アプリ必須。
- **エミュレータ標準フローは `.claude/skills/android-emulator/SKILL.md`**。AVD (`bookq_tab`) は ~9GB・Gradle/Kotlin daemon は 2〜4GB を常駐させるため、検証終了時・テスト合間に必ず `adb -s <serial> emu kill` / `./gradlew --stop` で止めること。自分が起動したプロセスだけを止め、他セッションの環境を殺さない (停止前に `adb devices` / `docker ps` / `ps` で所有確認)。
- 依存バージョンは `gradle/libs.versions.toml`（公開 7 日以上の stable、floating 禁止）。

### 自動化ワークフロー (improvement-scan)

- `.github/workflows/improvement-scan.yml` が週次でボトルネック調査→改善 Issue 起票を行う（`discovery` ラベル、タイトル `[discovery] <area>:` 接頭辞）。詳細は `docs/discovery-scan.md`。
- 起票 Issue には `ai/*` ラベルが**付いていない** — 人間がトリアージして初めて bot パイプラインに乗る。bot 側から `ai/implement` / `ai/research` を自発的に付与しないこと。
- 実行ログは `[meta] improvement-scan 実行ログ` Issue に積まれる。

### opencode-auto の git 認証

- `implement-direct` の git push は GitHub App installation token 優先（`GH_APP_CLIENT_ID`/`GH_APP_PRIVATE_KEY` secrets 設定時のみ mint、未設定は GITHUB_TOKEN フォールバック）。App token がないと `.github/workflows/` 変更を含む push は構造的に拒否される (#657)。セットアップ・ロールバックは `docs/github-app-token.md`。

## 8. 並行作業の隔離

- 書き込みを伴う作業は単発でも必ず別 worktree (`ai/<N>-<slug> OR ai/<slug>` ごとに1つ、`.worktrees/` 内)。1 issue/plan = 1 worktree を維持する (2026-10-05 以降、単発作業の除外なし)。
- メインのチェックアウト (リポジトリ直下) は常時 `main` に固定し、直接編集・commit しない (`prd.sh` による本番操作専用)。
- 作業開始時チェックリスト: `git worktree list` で既存確認 → なければ `git worktree add .worktrees/<name> -b ai/<N>-<slug> origin/main` (plan-track は `-b ai/<slug>`) → その worktree に移動して作業。`origin/main` から切り、ローカル HEAD から切らないこと。
- 1 worktree = 1 dev 環境名。worktree 作成時に `./dev.sh up <name>` でスロット占有を宣言し、マージ時に `./dev.sh down <name>` + `git worktree remove` で解放する (10スロットプールのため同時10以下を仮定)。
- 読み取り専用 (調査・レビュー) のみ同居可。`web/static/app.js` の同時編集は直列化すること。
- CI (opencode-auto) の使い捨て checkout では `.worktrees/` を作らず checkout 直下で直接作業すること — 機械ステップはこの checkout の git 状態のみを評価するため、worktree 内のコミットは「成果なし」と誤判定される (#635)。
- 残置掃除は `./scripts/cleanup-worktrees.sh` (既定 dry-run、`--apply` で削除)。マージ済み・clean のみ対象、detached/dirty/dev 環境は手動。
