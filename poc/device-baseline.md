# CP08-J1 実機 baseline (Track U 用、2026-12-11 実測)

## 接続

- wireless debugging: ペアリング済み (永続)。接続: `adb connect 192.168.1.35:33249`
- **注意**: 接続ポートは wireless debugging を再有効化すると変わる。変わった場合はタブレットの
  「ワイヤレス デバッグ」メイン画面の IP:port を確認するか ephemeral レンジをスキャン
- mDNS discovery はこのネットワークでは機能しない (adb mdns services が空)

## ハードウェア/OS 実測値

| 項目 | 値 | 根拠 |
|---|---|---|
| SoC | Unisoc ums9230 (T620) | ro.board.platform=ums9230, ro.hardware=ums9230_6h10 |
| GPU | Mali (EGL hardware = mali、libGLES_mali.so) | ro.hardware.egl=mali |
| **Vulkan** | **1.2.0 公式サポート** (feature android.hardware.vulkan.version=4206592、level=1、deqp level 有) | pm list features |
| 画面 | 1200x1920、**90.0Hz 実測** (dumpsys display fps=90.0) | wm size / dumpsys |
| Android | SDK 35 (Android 15) | ro.build.version.sdk |
| RAM | ~5.9GB | MemTotal 5888396 kB |

## pre-screening §2.1 への回答

Flutter Impeller の最悪ケースは「vendor SDK<32 の MediaTek/Mali が Vulkan を失い OpenGLES に
fallback」するパスだった。CP08-J1 は **vendor SDK 35 + Vulkan 1.2 公式宣言** なので、その
fallback パスには構造的に当たらない — Impeller は Vulkan パスを取るはず。
残るリスクは Unisoc 製 Mali ドライバ個別の品質 (fence/pipeline compile 系) で、
これはまさに Track U の macrobenchmark 実測で判定する論点。

## Track U 計測設計の入力

- baseline 計測対象の現行 Android アプリは 90Hz フル稼働が期待値、janky<1% の Epic #292 ゲートを持つ
- ターゲット: tap turn median 0.4ms・grid fling p99 ~32ms (既知の実測フロア、Epic #292 系)
