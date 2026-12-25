# Semantic behavior scope 草案

- **Status:** draft / owner review
- **Date:** 2026-12-13
- **Related:** ADR 0005 / migration roadmap R0/R5

## 0. 原則

semantic behavior は「ユーザーに見える意味結果」だけを一致対象にする。見た目・animation・flick 閾値・tap 領域寸法は platform-local とし、強制一致しない。

分類は次のいずれかにする。

| 分類 | 意味 | 検証 |
|---|---|---|
| server/protocol | wire/data model の意味 | OpenAPI/reader-sync golden/server tests |
| semantic-match | client 実装は別だが data-visible outcome を一致させる | 共通 scenario ID + normative outcome + production path test |
| platform-local | OS/device/form factor に合わせてよい | 各 client の test |
| intentional-difference | 一致させない owner decision | parity matrix に明記 |

`product-behavior` は置き場ではなく、semantic-match の obligation 名として使う。

## 1. 候補 matrix 草案

| behavior | 現状差/論点 | 草案分類 | 理由 |
|---|---|---|---|
| page forward/back で最終的にどの index/chapter に到達するか | ページ送り結果 | semantic-match | data-visible outcome。入力 gesture ではなく結果を揃える |
| chapter boundary を cross するか clamp するか | iOS cross / web/Android clamp の差 | **owner decision** | semantic-match にするか intentional-difference にするか。input policy として明示が必要 |
| reading position save/restore | 復帰位置の意味 | semantic-match | migration invariant と直結。index→media identity を揃える |
| work open/close の状態遷移 | open/close/back stack | semantic-match | ユーザー可視の navigation outcome |
| offline downloaded work が開けるか | offline semantics | semantic-match | download/restore の結果。内部 cache 形式は問わない |
| pair sync state transition | reader sync | server/protocol | semantic behavior ではなく protocol golden で縛る |
| browse/search/filter result | hidden/facet/search | server/protocol | server-resolved tree/search contractで縛る |
| 章跨ぎ時の visual transition/animation | 見た目 | platform-local | 結果だけ一致させ、表現は揃えない |
| flick 閾値/速度/角度 | gesture feel | platform-local | device/OS 差。不具合時だけ個別昇格 |
| tap 領域寸法/位置 | input geometry | platform-local | form factor 依存。semantic outcome は別途揃える |
| double-tap zoom の有無/倍率 | 実装差 | **owner decision** | capability/intentional difference/semantic-match のどれかを決める |
| 画像表示の既定 (`/image` original vs `/view` normalized) | web と native で既定差 | **owner decision** | 画質/帯域/表示速度の product decision。wire URL は server canonical |
| 見開き grouping | solo spread | bounded vector conformance | semantic scenario ではなく既存 vectors で byte/structure 一致 |
| external display 有無 | platform capability | intentional-difference/platform-local | web はブラウザ制約。native は個別 capability |
| background download | platform capability | intentional-difference/platform-local | iOS/Android/web で制約が違う |

## 2. semantic-match scenario の形式

semantic-match に分類した項目は、独立した client ごとの期待値の寄せ集めにしない。1 つの cases file に次を持たせる。

```json
{
  "id": "page-turn-forward-crosses-chapter",
  "initialState": {"work": "fixture/chapter-boundary", "page": 3},
  "input": {"action": "turnForward", "chapterPolicy": "cross"},
  "normativeOutcome": {"kind": "page-position", "chapter": 1, "pageInChapter": 0},
  "productionEntry": {
    "web": "viewer navigation handler",
    "ios": "reader gesture/navigation path",
    "android": "reader gesture/navigation path"
  }
}
```

必須条件:

- scenario ID/input/action/normative semantic outcome/client production entry point/runner/CI command を持つ
- abstract action のみを test harness が解釈する形にしない
- 実際の gesture/navigation path を通す
- byte-match/screenshot一致は要求しない
- platform-local な animation/閾値が変わっても normative outcome が同じなら合格

## 3. Owner decisions needed

1. chapter boundary cross/clamp は semantic-match か intentional-difference か
2. double-tap zoom は capability として揃えるか、intentional-difference/platform-local にするか
3. 既定画像パス (`/image` vs `/view`) を統一するか、client preference/意図的差異にするか
4. 上記以外で semantic-match に昇格すべき既知差異があるか

## 4. 推奨 default

- chapter crossing: semantic-match に寄せ、policy を explicit input にする
- double-tap zoom: まず intentional-difference/platform-local。ユーザー不具合があれば semantic-match へ昇格
- 既定画像パス: semantic-match ではなく product default として統一検討。表示品質/帯域の owner decision
