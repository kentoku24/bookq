# Unity iOS reader PoC — 最終比較レポート

**ステータス: 測定実行中 — この文書は measurement 完了後に確定する。**
採用判断に関わる全数値は physical-device matrix (iPhone 13 mini, cold/warm/hot × 5 runs)
の strict-validated artifacts に由来する。simulator artifact は sanity 証跡であり
採用判断には使わない。

## 結論

(measurement 完了後に記入)

## 測定基盤と validity の根拠

### デバイス・環境

- iPhone 13 mini (iPhone14,4), iOS 27.2.1, 固定 60Hz — hardware max frame rate を
  deadline denominator に使う (pre-measurement errata: 120Hz 固定の pre-registered deadline
  は 60Hz ハードウェアでは全フレームを miss 扱いにした。ProMotion 120Hz の挙動は
  この matrix からは外挿できない)
- fixture v2 (manifest-digest c3d0d55d): 実ライブラリ分布 (166,080 画像の aggregate 統計、
  名前なし) から生成 — 実ページ中央値 1125×1600、format mix jpeg 60/webp 29/avif 10%。
  v1 の固定 2000×3000 は正規化を有利に歪めていたため distribution-driven に凍結
- 245 renditions 事前 warm、123 fixture roots。server は Mac loopback、TCP forwarder
  経由で LAN 公開、artifact collector は LAN bind

### 4-arm interleaving

`swiftui-stock` / `unity-parity` / `swiftui-optimized` / `unity-optimized` を
run/scenario 内で rotate — thermal/server drift を特定 renderer に割り当てない。
interleaving が無ければ drift は全て renderer 差に帰属する。

### strict validation (fail-closed)

全 measured artifact は内容ベースで検証: input cadence、frame tail coverage、
diskEntriesAtStart>0 + disk hit (warm optimized)、viewport/browse-geometry の cross-arm
一致、Release/physical-device compile-time fact。invalid artifact は集計から除外され、
1件でもあれば matrix は authoritative と見なされず abort する。
seed artifact は cache populate の証拠 (image-bound 存在・boot 成功) を個別に fail-closed
検証 — seed が失敗した warm cell は measured artifact 単体では検出できない
cold-in-warm-clothing になるため。

### cache-state 制御

in-app clearing: 両 client は warm measured run (正 index) 以外の起動時に自ら
image disk cache を削除する。cold measured / warm seed / hot は全て cold-equivalent
start。これは per-cell fresh install の代替である — 実機検証で iOS の Local Network
権限が uninstall と共にリセットされることを確認し、権限が必要なままの per-cell
reinstall は人手なしには運用不可能だった。install-over-the-top は権限を保持する
(無操作で2回検証)。HTTP 層の混入は両 client が cache 非依存 (urlCache=nil、
fixture は cache header なし) であるため存在しない。

### 物理デバイス固有の障害と対策 (本 PoC の運用知見)

実機 matrix は simulator では決して露出しない障害群を持つ。本 matrix は以下を
全て解消した上で実行された:

1. **Unity player-level cleartext ブロック**: UnityWebRequest は NSURLSession/ATS
   より前の段階で cleartext HTTP を拒否する (loopback は exempt — simulator が
   動いた理由)。`PlayerSettings.insecureHttpOption` (= AlwaysAllowed) で解除。
   post-hoc な plist 編集では解除できないことを実機で検証。
2. **iOS Local Network 権限**: LAN unicast は one-time prompt の許可までブロック。
   unicast HTTP は prompt を確実に発火させないことがあり、broadcast datagram を
   trigger として boot 時に送信し確実に発火させた。権限は uninstall で消失し
   install-over-the-top では保持される (共に実機検証)。
3. **auto-lock**: no-foreground gap (build phase, install) をアプリ側の idle timer
   無効化はカバーできない。自動ロック「なし」の設定が運用前提であり、launch は
   Locked rejection を検出すると bounded window で retry する。
4. **devicectl tunnel**: 長時間運転では tunnel が死ぬことがある。resume logic により
   cell 単位で deterministic に再開可能。

## 結果

(measurement 完了後に記入 — matrix summary.md の数値を転記)

## gate 評価

(measurement 完了後に記入)

## 制限事項

- 60Hz 端末のため 120Hz ProMotion での挙動は外挿不可
- iPhone 13 mini 単一デバイス。thermal envelope や GPU 世代の違いは未測定
- (measurement 完了後に追記)

## 参照

- design: `docs/superpowers/specs/2026-12-15-unity-ios-reader-poc-design.md`
- harness: `poc/perf-harness/`
- simulator smoke (harness 検証証跡): `docs/reports/2026-12-18-unity-poc-simulator-smoke/`
