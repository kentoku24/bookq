# iOS アプリ (`ios/`)

iPhone と iPad で漫画を読むためのアプリ。なぜこの形なのかは
[設計文書](superpowers/specs/2026-12-23-ios-reading-remake-design.md) に書いてある。ここには、直すときに要ることだけを置く。

iOS 18 以上、Swift 6、外部ライブラリなし。Xcode 27 (iOS 27 SDK) でビルドする。

## 動かす

```bash
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq -destination 'platform=iOS Simulator,name=iPhone 18 Pro' build
xcrun simctl launch <udid> dev.bookq.reader -serverURL http://127.0.0.1:8080
```

- `ios/Bookq/` の下に置いたファイルは自動でビルド対象になる。
- `-serverURL` は Debug ビルドだけで効く (Release では `-perfMonitor` と一緒のときだけ)。
- `-uitestReset` は端末側のデータを空にする。UI テストは**サーバーの読書位置も消す**ので、
  手元のテスト用サーバー以外につながない。
- 実機へは `./scripts/ios-device-deploy.sh`。アプリは同じブランチのサーバーを前提にする。
  `/api/v1/works` を持たない古いサーバーでは棚が出ない。

## 構成

| 場所 | 役割 |
|---|---|
| `Packages/BookqCore` | 画面を持たない規則。本の型 (`Books`)、見開きの組み (`Faces`)、余白と拡大中の読む順 (`Layout`)、現在地と帰り先・読みかけの並び (`Wayfinder`)、パス (`LibraryPath`) |
| `Bookq/Data` | `Account` がサーバー 1 つ・人 1 人ぶんの部品をすべて持つ。切り替えるときは丸ごと作り直す |
| `Bookq/Images` | 原本の取得 (`Originals`・離れている間は `Courier`)、描画 (`Renderer`・`Pictures`)、小さな絵 (`Previews`)、表紙 (`Covers`)、紙の色 (`Tone`) |
| `Bookq/Reader` | めくり (`PagerView`)、1 面 (`FaceView`)、現在地 (`ReadingSession`)、操作 (`ControlsView`)、ページ一覧 (`OverviewController`) |
| `Bookq/Shelf` | 棚と巻の一覧 |
| `Bookq/External` | 外部画面。手元がめくる役になる |

## 崩してはいけないこと

- **現在地は `ReadingSession.way` の 1 か所だけ。** めくると決めた瞬間に SQLite へ書く。着地を待つと、直後に終了したとき 1 ページ戻る。
- **タップは捨てない。** `PagerView.target` は整数で、タップは 1 を足すだけ。動きは加算アニメーションで後から追いつく。
- **面と同じ幅の窓を通して見せる。** ページどうしは 1px で並ぶ。離したり、静止中だけ隠したりすると、横向きの余白に隣が光って見える。
- **取りに行くものは一覧で宣言する。** `Originals.want` / `keep` に緊急度の順で渡し、前の一覧と置き換える。1 枚ずつ頼まない。
  遅い回線では、画面のページ以外の取得を止めて回線を譲る。
- **取得の知らせで棚を作り直さない。** 端末に入った数を数えるのは、巻の一覧を開いている間だけ。
- **パスは `LibraryPath` で比べる。** Swift の `String ==` は NFC と NFD を同じとみなすが、サーバーはバイト列で区別する。
- **見開きは番号の偶奇で決めない。** 余白の偏り・隣との絵のつながり・横長の一枚から巻全体で決める (`Spreads`)。手直しはその手がかりの一つになる。
  この規則は iOS だけのもので、`api/vectors/` の見開き・章の表の対象外。
- **読む場所を勝手に動かさない。** 他の端末のほうが新しいときは札で知らせる。黙って移るのは、開いてからまだ一度もめくっていないときだけ。

## サーバーとのやりとり

`GET /api/v1/works` (棚)、`GET /api/v1/book` (1 冊のページと測った値)、`GET /api/v1/book-previews` (全ページの小さな絵)、
`GET/PUT /api/v1/reader-state` (しおりと組みの手直し)、`GET/PUT /api/v1/reading-positions` (読んだ場所。web・Android と共通)、
`/image/…` (原本)、`/thumb/…` (表紙)、`/api/v1/folder-visibility` (棚から隠す)。
サインインは `GET /auth/login?client=native` を PKCE で通り、`bookq://auth?code=…` で戻って `/api/v1/auth/token` で受け取る。

サインインが切れても、端末にある本は読める。棚に「サインインし直す」が出る。

## 端末に置く本

読みかけの 3 作品のいまの巻と次の巻は、Wi-Fi のあいだに自動で入る。量は設定で決め (既定 4GB)、読んでから長いものから消える。
巻の一覧でダウンロードした巻は消えない。

アプリを離れても、OS が許すあいだ (約 30 秒) は自分で取り続け、残りを OS に引き継ぐ (`Courier`)。
離れたあとに始めた転送は OS の都合で後回しにされうるので、自分で取れるうちに取る。
引き継いだ分が終わるか、途中でサインインの期限が切れて断られると、起こされたときに期限を延ばして続きを渡す。

サーバーがまだ測り終えていない巻は、寸法と組の手がかりがそろうまで本の情報を取り直す。
そろう前に圏外になったときは、端末にあるファイルから寸法を読む (`ReadingSession.measure`)。

## テスト

壊れると台無しになる所だけを守る。

| 場所 | 守るもの |
|---|---|
| `swift test --package-path ios/Packages/BookqCore` | 見開きの組み、余白、拡大中の読む順、現在地と帰り先、パス、サーバーの例の復号 |
| `BookqTests` | 読んだ場所・しおりの保存と勝ち負け、縦に長い絵の読み進み、読んでいる巻のページ数が変わったとき、短い巻が続く作品で近くの小さな絵がそろっていること。`LibraryTests` は[乱れた蔵書](../tests/README.md#乱れた蔵書)の全作品を読み通す |
| `BookqUITests` | めくりの数、巻の境目、見開き、縦に長い絵、開けない巻と別版、終了後の再開、扱いにくい名前の本、別の端末の続き、圏外、棚から隠す |

```bash
uv run --with pillow python .github/scripts/ios-ui-library.py /tmp/dl   # テスト用の本を描く
uv run --with pillow python -m tests.fixtures.messy_library /tmp/messy  # 乱れた蔵書
# それぞれを LIBRARY_DIR にした BOOKQ_TEST_MODE=true の viewer-rs を 2 つ起動してから
bash .github/scripts/ios-ui-test.sh http://127.0.0.1:8080 http://127.0.0.1:8081
```

`Fingers` は XCUITest が待たずに指を動かすための小さな道具で、連打と 2 本指に使う。`Line` は途中で切れる回線の役をする。

## 速さを測る

`-perfMonitor` で起動すると左上に数字が出る (Release でも動く)。

- **めくり**: 入力から、行き先のページが鮮明な最初のコマまで。
- **開く**: 本を選んでから、最初のページが鮮明になるまで。
- **コマ落ち**: 動いているあいだに、想定の 1.5 倍より間が空いたコマの数。

同じ操作で測るには `TEST_RUNNER_BOOKQ_PERF_WORK=<題名>` を付けて `BookqUITests/PerfUITests` を走らせる。
シミュレータの値は同じ Mac・同じ端末・同じ操作で並べたときだけ意味がある。120Hz の手触りは実機でしか分からない。
