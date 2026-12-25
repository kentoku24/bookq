# Devices — iOS テスト端末の標準

端末とランタイムは `scripts/ios_sim.py` だけで決める。ほかのスクリプトと文書はここを参照し、機種名や版を個別に持たない。

| 役割 | 端末 | iOS | 使うとき |
|---|---|---|---|
| `iphone`（既定） | iPhone 18 Pro（402×874pt、1206×2622px） | 27.2 | 常に。CI の UI テストもこれだけ |
| `ipad` | iPad Pro 13-inch (M5) | 27.2 | 見開き・横向き・iPad のレイアウトを変えたとき |
| `duo` | iPhone Duo | 27.3 | 折りたたみ対応を変えたときだけ |

iOS は **27.2 に固定**する。CI のイメージに入っている最新の版で、ローカルも同じ版で確認する。Xcode が 27.3 でも 27.2 の端末で動かす。iPhone Duo だけは、27.2 の通常版ランタイムが対応していないので 27.3 を使う。

次の検証端末: Android 15（1920x1200, SoC Unisoc T620 2.2GHz / GPU Mali-G57）— 実機、Simulator 外。

```bash
./scripts/ios_sim.py check                 # 標準の状態と、標準外の iOS ランタイム
./scripts/ios_sim.py udid ipad             # 標準端末の UDID（無ければ端末を作る。ダウンロードはしない）
SIMULATOR_DEVICE=ipad ./scripts/open-simulator.sh <url>   # iphone / ipad / duo。端末名や UDID も可
xcodebuild test ... -destination "id=$(./scripts/ios_sim.py udid iphone)"
```

iPhone Duo は画面が 2 枚あるので、撮影する画面を指定する（指定しないと `Cannot choose between 2 displays` で失敗し、`open-simulator.sh screenshot` も使えない）:

```bash
xcrun simctl io <UDID> screenshot --display=primary out.png     # 外側 1398×2034px（閉じているとき）
xcrun simctl io <UDID> screenshot --display=primary-1 out.png   # 内側 2007×2853px（開いているとき。閉じていると真っ黒）
```

## ルール

- **ローカルで `xcodebuild -downloadPlatform` や Xcode の Platforms 画面からランタイムを足さない**（1 つ約 8GB）。`ios_sim.py` が「標準ランタイムがありません」と言ったときだけ、ユーザーに確認して取得する。
- 標準外の端末や版での確認が要るときは、先にユーザーに確認する。終わったら下の手順で消す。
- **`prune --apply` もユーザーの確認を取ってから実行する**。ほかのセッションの端末も、停止中ならデータごと消える。
- 自動テスト用に端末を分けたいときは、機種を変えずに名前だけ変える: `./scripts/ios_sim.py udid iphone --name <名前>`。

## iOS の版を上げるとき

Xcode を更新しただけでは上げない。CI のイメージに新しい iOS が入ってから、CI とローカルを同時に上げる。

1. `scripts/ios_sim.py` の `IOS` と `.devin/blueprint.yaml` の版を書き換える。`IOS` が iPhone Duo に対応する版になったら `DUO_IOS` は無くす。
2. `./scripts/ios_sim.py check` を実行し、無いと言われたら、ユーザーに確認して表示されたコマンドで取得する。
3. `./scripts/ios_sim.py prune` の一覧をユーザーに見せ、消してよいか確認する。停止中でも、ほかのセッションが後で使う端末かもしれない。
4. **ほかのセッションも含め、起動中の Simulator が無いとき**に `./scripts/ios_sim.py prune --apply` で消す。端末のデータも消え、元に戻せない。
   消す前に標準端末が揃い、UDID が表示される。消える端末に iPhone Duo があるのに iOS 27.3 が無いときは、何も消さずに止まる。消えた端末を使っていたセッションには、この UDID を伝える。

ランタイムを 1 つ消すと、別のランタイム（watchOS も）で動いている Simulator まですべて止まる。`prune --apply` は、並列 UI テストの Clone も含めて 1 台でも起動していれば何も消さずに終わる。`simctl runtime delete` を直接使うとこの確認が働かないので使わない。

## 複数台が Booted のとき

`openurl booted` はいずれか 1 台に解決される。`--udid` で対象を指定する。

```bash
xcrun simctl list devices booted
./scripts/open-simulator.sh open <url> --udid "$(./scripts/ios_sim.py udid iphone)"
```

ほかのセッションが Simulator を使っている間は、自分の端末だけを止める: `./scripts/open-simulator.sh shutdown --udid <UDID>`。`sim-teardown.sh` は `--udid` を付けても、Clone の削除や `idb_companion` の停止が全体に及ぶ。
