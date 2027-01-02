# iOS Simulator での確認

> **Source of truth: `.claude/skills/ios-simulator/SKILL.md`**
> 本ファイルは人間向けの薄い入口。エージェントはスキル経由で実行すること。詳細は `references/` を参照。

## 前提

- bookq は PWA。`simctl install` は不要。Safari で開く操作は `./scripts/open-simulator.sh <dev-url>` が lease 経由で行う。
- Simulator は host ネットワークを共有。host が Tailnet 参加済みなら `https://dev-*.ts.net` に到達できる。
- booted Simulator は ~160 の背景デーモンで GB 級メモリを消費する。`brew install mobai-app/tap/simslim` を入れておくと `open-simulator.sh` が open 時に自動 slim 化（実測 ~4x 削減、`web` カテゴリは Safari 検証用に残す。`SIMSLIM=0` で無効化）。使い終わったら `./scripts/sim-teardown.sh` で解放 + CPU 残留監査まで行う（shutdown だけでは診断プロセスや Clone デバイスが残り得る）。

## 起動から確認まで

```bash
# 1. Simulator.app を開く（端末の boot は step 3 の helper が lease 経由で行う）
open -a Simulator
# 2. dev 環境を立てる（fixture 推奨）
./dev.sh up demo --fixture
# 3. Safari で開く
./scripts/open-simulator.sh "https://dev-demo.<your-tailnet>.ts.net"
# 4. スクショ
xcrun simctl io booted screenshot /tmp/sim.png
```

Tailscale の無い Mac（`.env` 無し）では step 2-3 をローカルモードに置き換える。Simulator は host network を共有するので `127.0.0.1` に届く。

```bash
./dev.sh up demo --local --fixture              # http://127.0.0.1:8080（2つ目は --port N）
./scripts/open-simulator.sh http://127.0.0.1:8080
```

初回表示が「0 folders」なら初回スキャン待ちなので reload する。詳細は `references/overview.md: Local mode`。

ヘルパー: `./scripts/open-simulator.sh https://dev-demo.<your-tailnet>.ts.net`（`SIMULATOR_DEVICE` で変更可。`https://` と loopback `http://` のみ受け付ける）  
別デバイス例: `SIMULATOR_DEVICE="iPad Pro 13-inch (M4) (16GB)" ./scripts/open-simulator.sh <url>`  
次の検証端末: Android 15 1920x1200 Unisoc T620 2.2GHz / Mali-G57（実機）

詳細: `references/quickstart.md`, `references/devices.md`, `references/troubleshooting.md`, `references/tier-strategy.md`  
運用の棲み分け: `references/tier-strategy.md` / `tests/README.md` stub

## タップ駆動テスト (エージェント)

Simulator GUI 無しで `simctl`/`idb` が完結。エージェントが実タッチ級の操作を打てる:

```bash
./scripts/open-simulator.sh check                       # idb 有無
./scripts/sim-gesture-battery.sh "$URL"                 # タップ/ゆるドリフト/スワイプ 7連 → スクショ
./scripts/open-simulator.sh tap 78 500                  # 単発タップ (座標はポイント)
```

URL は `?perf=1#` の形 (`#` の前) — ビューア内蔵 HUD がタップ→ターン間の計測を見せる。詳細は `.claude/skills/ios-simulator/references/tap-driving.md`。

## 容量 — 起動するたびに壁紙のスナップショットが増える

`~/Library/Developer/CoreSimulator/Devices` が膨らむ主因は、端末の数でもアプリのデータでもなく、
iOS の壁紙機能（PosterBoard）が起動のたびに残すスナップショットである。

- 置き場: `<UDID>/data/Library/Application Support/PRBPosterExtensionDataStore/<版>/Extensions/*/*/*/versions/*/`
  の `scratch/SnapshotCache.cachedb` と `RuntimeSnapshot*`
- iOS 27.2 のシミュレータは、起動の約 25〜45 秒後に全壁紙を描き直して保存する。キャッシュの鍵に入る
  `HardwareIdentifier` が起動ごとに変わるので前の世代は二度と使われず、消されもしない
- 増え方（2027-01-02 実測）: 1 起動あたり iPad Pro 13-inch (M5) は約 550 MB、iPhone 18 Pro は約 150 MB。
  iPad は 8 日間で 165 世代・65.8 GiB、iPhone は 11 日間で 42 世代・5.5 GiB になっていた。iPad のある壁紙では、
  771 個の保存のうち中身の違う画像は 4 種類だけだった
- 起動したままなら増えない。iPhone は 4 日半起動し続けた間、1 世代も増えていない
- `xcodebuild test` は停止中の端末を自分で起動して止め、`ios-ui-test.sh` は毎回 shutdown → boot する。
  そのため、テストを 1 回流すごとに 1 世代増える

対策は `scripts/sim_snapshots.py` が持つ。停止中の端末から上の 2 種類だけを消す（次の起動で必ず
作り直される。壁紙の設定・アプリ・アプリのデータ・Keychain には触らない）。起動中の端末と、
状態を読めない端末には触らない。呼ぶのは次の 3 か所で、人が掃除する必要はない。

| 呼ぶ場所 | 対象 |
| --- | --- |
| `mac_lease.py run` の開始時と終了時 | lease した端末。テスト・計測・`open-simulator.sh` はすべてここを通る |
| `sim-teardown.sh` | lease されていない停止中の端末（Xcode など、lease を通さずに起動した分） |
| `test-preflight.sh` と `mac_lease.py` の空き不足時 | 同上 |

GitHub Actions では lease が素通しになるため消さない（runner は使い捨て）。

効果（2027-01-02、iPad Pro 13-inch (M5)）: 溜まっていた 66.3 GiB の回収に 53 秒かかり、ディスクの空きは
28.4 → 94.9 GiB になった。そのあと lease 経由で起動と停止を 3 回繰り返すと、毎回 1 世代できて、lease の
終わりに 0 へ戻った（端末全体は 9221 → 9235 → 9238 MB。残る増分はシステムログなど）。壁紙とホーム画面、
入っているアプリは変わらない。確かめ直すときは、次を繰り返して `du` の値が増え続けないことを見る。

```bash
python3 scripts/mac_lease.py run --device <UDID> -- bash -c 'xcrun simctl boot <UDID>; xcrun simctl bootstatus <UDID> -b; sleep 65; xcrun simctl shutdown <UDID>'; du -sm ~/Library/Developer/CoreSimulator/Devices/<UDID>
```

```bash
python3 scripts/sim_snapshots.py           # 一覧だけ
python3 scripts/sim_snapshots.py --apply   # 手で消すとき
```

端末の中でほかに大きいのは次のもの。自動では消さない。

| もの | 実測（iPad / iPhone） | 増え方 |
| --- | --- | --- |
| `Library/Caches/com.apple.coresymbolicationd/data` | 3.4 / 1.1 GiB | 1 つのファイル。iPad では端末より 6 日新しく、一度作り直されている。起動だけでは増えない。上限があるかは未確認 |
| `private/var/MobileAsset` | 2.5 / 2.9 GiB | iOS が取り込む素材。1 起動で新しく書かれたのは 6 MB |
| `var/db/diagnostics` | 2.0 / 1.1 GiB | システムログ。1 起動で新しく書かれたのは 16 MB |

ランタイム本体は `/System/Library/AssetsV2` にあり（iOS 16 GB、watchOS 7.2 GB）、テストの回数では増えない。

## 手動 QA（GitHub Actions では実行しない）

GHA の macOS ランナーは tailnet に参加していないため dev-XX に到達できない。手元で次を実行する。

    python3 scripts/mac_lease.py run --device "iPhone 15" -- xcrun simctl boot "iPhone 15"
    BOOKQ_TEST_MODE=true BROWSER=webkit uv run --with pytest --with playwright --with-requirements requirements-dev.txt pytest -k "not offline" -q

No TS_AUTHKEY auto — GHA runners not tailnet-authenticated without TS_AUTHKEY, so macos must be manual.
