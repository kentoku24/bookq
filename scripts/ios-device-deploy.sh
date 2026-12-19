#!/bin/bash
set -euo pipefail
# Usage: ./scripts/ios-device-deploy.sh [--release] [--no-launch] [--udid <udid>] [--prd]
# 実機 (paired iPhone/iPad) へ Bookq.app を build → install → launch するヘルパー。
#   1. デバイス選択: --udid > DEVICE_UDID 環境変数 > .env の DEVICE_UDID
#      > devicectl 自動検出 (paired+booted の実機が1台ならそれ)
#      (.env は dev.sh と同じく worktree/メイン両方を見る)
#   2. xcodebuild で対象デバイス向けに build (DEVELOPMENT_TEAM は pbxproj 記載済み)
#   3. -showBuildSettings で .app の実パスを特定 (DerivedData の hash 非依存)
#   4. devicectl install + launch
# 既定は開発用バリアント BookqDev (dev.bookq.reader.dev / BookqDev.app) —
# 通常版とストレージ/Keychain/進捗が分離され同時インストール可。perf buildは
# さらに dev.bookq.reader.perf / BookqPerf.app を使い、fresh-install が通常の
# 開発版コンテナ（offline download等）を消さないようにする。
# --prd で通常版 (dev.bookq.reader / Bookq.app) をデプロイする。
# Personal Team プロビジョニングは 7 日で期限切れ。初回のみ端末側で
# 設定 → 一般 → VPNとデバイス管理 で開発元の信頼が必要。

INVOCATION_CWD=$PWD
REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
# BOOKQ_APP_PATH_FILE is consumed by the perf runners. Resolve caller-relative
# paths before entering ios/; otherwise the app path lands under ios/<out>.
if [ -n "${BOOKQ_APP_PATH_FILE:-}" ]; then
  case "$BOOKQ_APP_PATH_FILE" in
    /*) ;;
    *) BOOKQ_APP_PATH_FILE="$INVOCATION_CWD/$BOOKQ_APP_PATH_FILE" ;;
  esac
  export BOOKQ_APP_PATH_FILE
fi
cd "$REPO_ROOT/ios"

# .env 解決 — dev.sh と同じ規約。worktree には .env が無いので
# リポジトリルートとメインチェックアウトの両方を見る。
main_checkout() {
    local common
    common="$(git -C "$REPO_ROOT" rev-parse --git-common-dir)"
    case "$common" in
        /*) ;;
        *) common="$REPO_ROOT/$common" ;;
    esac
    ( cd "$common/.." && pwd )
}
dotenv_value() {
    local key="$1" f v
    for f in "$REPO_ROOT/.env" "$(main_checkout)/.env"; do
        [ -f "$f" ] || continue
        v="$(grep -E "^${key}=.+" "$f" 2>/dev/null | tail -1 | cut -d= -f2- \
            | sed -e 's/\r$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/")"
        [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    done
    return 1
}

CONFIG=Debug
LAUNCH=1
PRD=""
UDID="${DEVICE_UDID:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --release)   CONFIG=Release; shift ;;
    --no-launch) LAUNCH=0; shift ;;
    --prd)       PRD=1; shift ;;
    --dev)       PRD=""; shift ;;   # 既定と同じ — 明示用に残す
    --udid)      UDID=$2; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--release] [--no-launch] [--udid <udid>] [--prd]" >&2
      echo "  --release    Release 構成で build (default: Debug)" >&2
      echo "  --no-launch  install まで (起動しない)" >&2
      echo "  --udid <u>   対象デバイスを明示 (DEVICE_UDID でも可)" >&2
      echo "  --prd        Bookq (dev.bookq.reader) として install (default: BookqDev)" >&2
      exit 0 ;;
    *) echo "Usage: $0 [--release] [--no-launch] [--udid <udid>] [--prd]" >&2; exit 2 ;;
  esac
done

# == 0. --prd は origin/main の内容からのみ ==
# basic rule: prd app (dev.bookq.reader) は main/origin/main からのみ deploy。
# dev app (既定) は任意ブランチ/worktree から可。
# 緊急回避は BOOKQ_PRD_SKIP_MAIN_CHECK=1。
if [ -n "$PRD" ] && [ -z "${BOOKQ_PRD_SKIP_MAIN_CHECK:-}" ]; then
  head_sha="$(git rev-parse HEAD)"
  main_sha="$(git rev-parse origin/main 2>/dev/null || true)"
  if [ -z "$main_sha" ] || [ "$head_sha" != "$main_sha" ]; then
    echo "error: --prd は origin/main と一致するツリーからのみ deploy できます" >&2
    echo "  HEAD=$head_sha origin/main=${main_sha:-<unresolved>}" >&2
    echo "  main checkout で 'git fetch origin && git merge --ff-only origin/main' してから再実行" >&2
    echo "  緊急回避: BOOKQ_PRD_SKIP_MAIN_CHECK=1" >&2
    exit 1
  fi
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "error: --prd は tracked ファイルに未コミット変更がある状態では deploy できません" >&2
    echo "  'git status' で差分を確認し commit/stash してから再実行" >&2
    exit 1
  fi
fi

BUNDLE_ID=dev.bookq.reader.dev
PRODUCT_NAME=BookqDev
# The throwaway perf matrix needs a narrow local-network ATS exception on
# physical devices, but that exception must not become part of the normal app.
# It also gets its own bundle identifier because every measured cell starts
# from a fresh install; deleting dev.bookq.reader.dev would destroy offline
# downloads and other user data in the ordinary development app.
if [ "${BOOKQ_PERF_INFOPLIST:-0}" = "1" ]; then
  BUNDLE_ID=dev.bookq.reader.perf
  PRODUCT_NAME=BookqPerf
fi
OVERRIDES=(PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" PRODUCT_NAME="$PRODUCT_NAME")
if [ "${BOOKQ_PERF_INFOPLIST:-0}" = "1" ]; then
  OVERRIDES+=(INFOPLIST_FILE=Bookq/Info-Perf.plist)
  if [ "${BOOKQ_PERF_COMPILE:-0}" = "1" ]; then
    # Authoritative perf measurements use Release optimization but still need
    # the launch-arg harness and TEST_MODE token injection. BOOKQ_PERF gates
    # only those hooks; ordinary Release builds do not define it.
    OVERRIDES+=(SWIFT_ACTIVE_COMPILATION_CONDITIONS=BOOKQ_PERF)
  fi
  # Reader spread mode and tile aspect depend on orientation. The perf matrix
  # fixes the device to portrait single-page mode so renderer comparisons do
  # not depend on how the phone happened to be held. Landscape/spread remains
  # a production UX concern outside this first measurement slice.
  OVERRIDES+=(INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone=UIInterfaceOrientationPortrait)
  OVERRIDES+=(INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad=UIInterfaceOrientationPortrait)
fi
if [ -n "$PRD" ]; then
  # Release invariant: BOOKQ_PERF enables unsigned TEST_MODE token injection
  # and the measurement harness. It must never reach a production build, even
  # by accident of environment inheritance — fail closed rather than rely on
  # override ordering alone.
  if [ "${BOOKQ_PERF_COMPILE:-0}" = "1" ] || [ "${BOOKQ_PERF_INFOPLIST:-0}" = "1" ]; then
    echo "refusing: BOOKQ_PERF_* must never be combined with a production (--prd) deploy" >&2
    exit 2
  fi
  BUNDLE_ID=dev.bookq.reader
  OVERRIDES=()
fi
VARIANT=dev; [ -n "$PRD" ] && VARIANT=prd

# == 1. デバイス選択 ==
# 優先順位: --udid > DEVICE_UDID 環境変数 > .env の DEVICE_UDID > 自動検出
if [ -z "$UDID" ]; then
  UDID="$(dotenv_value DEVICE_UDID || true)"
fi
if [ -z "$UDID" ]; then
  JSON=/tmp/bookq-devices.$$.json
  trap 'rm -f "$JSON"' EXIT
  xcrun devicectl list devices --json-output "$JSON" >/dev/null
  # physical = deviceProperties.provider が CoreSimulator でない
  # (sim は com.apple.CoreSimulator.SimulatorCoreDevicePlugin を持つ)。
  # paired + booted で devicectl がオンデマンド tunnel を張れる状態。
  CANDS=()
  while IFS= read -r line; do
    CANDS+=("$line")
  done < <(python3 - "$JSON" <<'PY'
import json, sys
for dev in json.load(open(sys.argv[1]))["result"]["devices"]:
    dp = dev.get("deviceProperties", {})
    cp = dev.get("connectionProperties", {})
    if "CoreSimulator" in (dp.get("provider") or ""):
        continue
    if cp.get("pairingState") != "paired" or dp.get("bootState") != "booted":
        continue
    print(f"{dev['identifier']}\t{dp.get('name', '?')}")
PY
)
  if [ ${#CANDS[@]} -eq 0 ]; then
    echo "error: 利用可能な実機がありません — 接続/ペアリング/デベロッパモード/ロック解除を確認" >&2
    exit 1
  elif [ ${#CANDS[@]} -gt 1 ]; then
    echo "error: 実機が複数あります — --udid で指定してください:" >&2
    printf '  %s\n' "${CANDS[@]}" >&2
    exit 1
  fi
  UDID=${CANDS[0]%%$'\t'*}
  echo "== device: ${CANDS[0]#*$'\t'} ($UDID)"
fi

# == 2. build ==
echo "== build ($CONFIG/$VARIANT → id=$UDID)"
XCB_DERIVED=()
if [ -n "${BOOKQ_DERIVED_DATA:-}" ]; then
  XCB_DERIVED=(-derivedDataPath "$BOOKQ_DERIVED_DATA")
fi
xcodebuild -project Bookq.xcodeproj -scheme Bookq \
  -destination "id=$UDID" -configuration "$CONFIG" \
  ${XCB_DERIVED[@]+"${XCB_DERIVED[@]}"} \
  -allowProvisioningUpdates "${OVERRIDES[@]+"${OVERRIDES[@]}"}" build | tail -3

# == 3. .app 特定 (showBuildSettings で確実に — DerivedData hash を grep しない) ==
BUILD_DIR=$(xcodebuild -project Bookq.xcodeproj -scheme Bookq \
  -destination "id=$UDID" -configuration "$CONFIG" -showBuildSettings \
  ${XCB_DERIVED[@]+"${XCB_DERIVED[@]}"} \
  "${OVERRIDES[@]+"${OVERRIDES[@]}"}" \
  | awk -F' = ' '/^ +TARGET_BUILD_DIR/ {print $2; exit}')
PRODUCT=$(xcodebuild -project Bookq.xcodeproj -scheme Bookq \
  -destination "id=$UDID" -configuration "$CONFIG" -showBuildSettings \
  ${XCB_DERIVED[@]+"${XCB_DERIVED[@]}"} \
  "${OVERRIDES[@]+"${OVERRIDES[@]}"}" \
  | awk -F' = ' '/^ +FULL_PRODUCT_NAME/ {print $2; exit}')
APP="$BUILD_DIR/$PRODUCT"
[ -d "$APP" ] || { echo "error: $APP が見つかりません" >&2; exit 1; }
echo "== app: $APP"
# Verify the exact artifact before install, not merely before the later
# uninstall/reinstall measurement loop. A wrong PRODUCT_BUNDLE_IDENTIFIER
# override must never replace the ordinary development app binary.
ACTUAL_BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Info.plist" 2>/dev/null || true)
if [ "$ACTUAL_BUNDLE_ID" != "$BUNDLE_ID" ]; then
  echo "error: built bundle identifier mismatch: expected $BUNDLE_ID, got ${ACTUAL_BUNDLE_ID:-<unreadable>}" >&2
  exit 1
fi
if [ -n "${BOOKQ_APP_PATH_FILE:-}" ]; then
  printf '%s' "$APP" > "$BOOKQ_APP_PATH_FILE"
fi

# == 4. install ==
echo "== install → $UDID"
xcrun devicectl device install app --device "$UDID" "$APP"

# == 5. launch ==
if [ "$LAUNCH" = 1 ]; then
  echo "== launch $BUNDLE_ID"
  # ロック中は process launch が error 10002 (Locked) で失敗する。
  # install は済んでいるので原因を案内して終了コードだけ立てる。
  if ! xcrun devicectl device process launch --device "$UDID" "$BUNDLE_ID"; then
    echo "warn: install は成功しましたが起動できません (端末のロック解除、または初回は 設定 → 一般 → VPNとデバイス管理 で開発元を信頼 → 再実行 or アイコンをタップ)" >&2
    exit 1
  fi
fi
echo "✅ deploy 完了 ($CONFIG → $UDID)"
