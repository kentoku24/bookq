# Quickstart — 4-Step

```bash
# 1. Simulator.app を開く（端末の boot は step 3 の helper が lease 経由で行う）
open -a Simulator
# 2. dev 環境を立てる（fixture 推奨：実データを汚さない）
./dev.sh up demo --fixture
# 3. Simulator の Safari で開く
./scripts/open-simulator.sh "https://dev-demo.<your-tailnet>.ts.net"
# 4. スクショを取る
xcrun simctl io booted screenshot /tmp/sim.png
```

ヘルパー経由:

```bash
./scripts/open-simulator.sh https://dev-demo.<your-tailnet>.ts.net  # 既定 iPhone 13
./scripts/open-simulator.sh $(./dev.sh url demo)  # URL を dev.sh から取得
SIMULATOR_DEVICE="iPad Pro 13-inch (M4) (16GB)" ./scripts/open-simulator.sh https://dev-demo.<your-tailnet>.ts.net
```

tailscale の無い host（`.env` 無し / `tailscale status` 失敗）では step 2-3 を local mode に置き換える:

```bash
./dev.sh up demo --local --fixture              # http://127.0.0.1:8080 （2つ目は --port N）
./scripts/open-simulator.sh http://127.0.0.1:8080
```

helper は `https://…` と loopback の `http://127.0.0.1|localhost` だけ受け付ける。初回表示の「0 folders」は初回スキャン待ちなので reload する（詳細: `overview.md: Local mode`）。

`--fixture` は `tests/fixtures/uiux_tree.py` が生成する合成ツリー（9フォルダ + `metadata.toml` 3件: `simple_manga` / `series` / `mixed_ar`）を `/tmp/bookq-fixture-<name>/library` にマウントする。`README.md: 開発環境` と整合。

ピンチズーム・ページ送り・エピソード境界の目視 QA には `zoom_episodes/series/ep-1..3` を使う（単色ページは拡大しても差が見えない）。
720x1080 のページに 40px グリッド、巨大な `EP<n>` / `P<i>/<n>`、初頁 `START` / 末頁 `END` バッジ、`L`/`R` ラベル、拡大時のみ読める細字が入っている。

```bash
./scripts/open-simulator.sh "http://127.0.0.1:8080/#/view/zoom_episodes/series/ep-1?p=4"   # ep-1 の最終頁
# 左 45% をタップ → EP2 START に切り替われば境界 OK。ピンチ後は細字 "EP1-P5/5 ..." が読めれば OK。
```

ピンチ後にズームが戻りきらないときは `?r=<n>` を変えた URL で開き直す（hash だけの変更ではページが再読込されず zoom が残る）。

ヘルパーは内部で `xcrun simctl bootstatus "$DEVICE" -b` ポーリング（最大30秒）で起動を待つため、初回 boot でも `sleep 2` 失敗を避けられる。

`simslim` (`brew install mobai-app/tap/simslim`) が入っていれば open 時に不要デーモン ~160個を自動停止する（実測 6.6GB→2.7GB、`web` カテゴリは Safari 検証のため残す。永続 override なので以後の boot も slim）。`SIMSLIM=0` で無効化。helper を経由しない boot では自動適用されないので、helper 経由で開くか `simslim on <udid>` を実行すること。

動画が必要な場合（Chromium の `video-verification` ではなく Simulator ネイティブ）:

```bash
xcrun simctl io booted recordVideo /tmp/sim.mp4  # 停止は Ctrl-C
```

`--fixture` で作られるツリーの詳細は `README.md` の「開発環境（実機・実データでの動作確認）」を参照。

### タップ駆動テスト (エージェントが実指まで叩く)

Simulator GUI 無しで `simctl` + `idb` が完結する (Simulator.app が見つからない環境でも可):

```bash
./scripts/open-simulator.sh check                                  # idb 有無チェック
./scripts/sim-gesture-battery.sh "$URL"                             # タップ/ゆるドリフト/スワイプ 7連
./scripts/open-simulator.sh screenshot /tmp/sim.png                 # counter と HUD を読む
```

- 開く URL には `?perf=1` を付ける (**`#` の前**, 例 `.../?perf=1#/view/...`) — ビューア内蔵 HUD (`app.js`) がタップ→ターン間の計測を表示する
- 座標は**ポイント** (iPhone 13 は 390×844)、Retina ピクスポではない
- コード変更後の再確認は **`./scripts/open-simulator.sh shutdown --udid <UDID>` のあと URL を開き直す**ことで fresh セッションにする (Safari が古い `static/app.js` をキャッシュするため)
- 詳細 (`references/tap-driving.md`): ジェスチャ分類・HUD 判読・idb 罠・dev env の local モード再 up 事故
