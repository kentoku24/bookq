#!/usr/bin/env bash
# マージ済み worktree の安全掃除。既定は dry-run (候補一覧のみ)。
#
#   ./scripts/cleanup-worktrees.sh          # 候補一覧
#   ./scripts/cleanup-worktrees.sh --apply  # 実際に削除
#
# 削除条件 (全て満たすもののみ):
#   - detached HEAD でない (review 用スナップショットは手動判断)
#   - main ブランチの worktree でない
#   - 実行中の worktree でない
#   - dirty でない (git status --porcelain が空)
#   - origin/main の ancestor (マージ済み) かつ ahead=0
#
# dev 環境 (`./dev.sh down`) とは連動しない。
# worktree 名と環境名が一致するとは限らないため、環境は名指しで down すること。
set -euo pipefail

APPLY=false
if [ $# -gt 1 ]; then
  echo "usage: $0 [--apply]" >&2
  exit 1
fi
if [ "${1:-}" = "--apply" ]; then
  APPLY=true
elif [ -n "${1:-}" ]; then
  echo "usage: $0 [--apply]" >&2
  exit 1
fi

START_TOP="$(git rev-parse --show-toplevel)"
cd "$START_TOP"

git fetch origin main -q

# mac_lease の active/waiting 記録にある worktree も使用中とみなす。
# 待っている計測は build/test プロセスをまだ持たないため、cwd 走査だけでは
# 「未使用」と誤判定されて target や worktree を回収されることがある (#797)。
mac_lease_uses_worktree() {
  local wt="$1" script="$2"
  [ -f "$script" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$script" "$wt" <<'PY'
import json, os, subprocess, sys

script, wanted = sys.argv[1], os.path.realpath(sys.argv[2])
try:
    cp = subprocess.run([sys.executable, script, "status", "--json"],
                        text=True, stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL, timeout=5)
    data = json.loads(cp.stdout) if cp.returncode == 0 else None
except Exception:
    data = None
if data is None:
    # A cleanup path must fail safe: an unreadable lease registry is not proof
    # that the worktree is unused.
    sys.exit(0)

def inside(path):
    if not path:
        return False
    try:
        real = os.path.realpath(path)
    except OSError:
        return False
    return real == wanted or real.startswith(wanted + os.sep)

entries = []
for key in ("active", "waiting", "queue"):
    entries.extend(data.get(key) or [])
used = any(inside(entry.get("worktree")) or inside(entry.get("cwd"))
           for entry in entries if isinstance(entry, dict))
sys.exit(0 if used else 1)
PY
}

# 実行中プロセス (cargo/pytest/verify.py/simctl 等) の cwd が worktree 配下
# なら「使用中」— マージ済みでも検証・ビルド中の worktree は消さない。
# test-preflight.sh の worktree_in_use と同じパターン。判定ツールが無い
# 環境では「使用中」に倒す (削除スクリプトなので安全側)。
worktree_in_use() {
  local wt="$1" pid cwd
  if mac_lease_uses_worktree "$wt" "$START_TOP/scripts/mac_lease.py"; then
    return 0
  fi
  command -v lsof >/dev/null 2>&1 || return 0
  command -v pgrep >/dev/null 2>&1 || return 0
  while read -r pid; do
    [ -n "$pid" ] || continue
    cwd="$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
    case "$cwd" in
      "$wt" | "$wt"/*) return 0 ;;
    esac
  done < <(pgrep -f 'cargo (build|test|run)|rustc|viewer-rs|pytest|xcodebuild|mac_lease\.py|gradlew|ios-ui-test|verify\.py|reader-sync|seq_probe|ws_probe|simctl' 2>/dev/null)
  return 1
}

REMOVED=0
CANDIDATES=0

while IFS= read -r wt; do
  [ -n "$wt" ] || continue
  # 実行中の worktree は触らない
  if [ "$wt" = "$START_TOP" ]; then
    continue
  fi
  # detached HEAD は手動判断 (review 用スナップショット等)
  branch="$(git -C "$wt" symbolic-ref --short HEAD 2>/dev/null || true)"
  if [ -z "$branch" ]; then
    echo "SKIP (detached): $wt"
    continue
  fi
  if [ "$branch" = "main" ]; then
    continue
  fi
  # dirty は触らない
  if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
    echo "SKIP (dirty): $wt ($branch)"
    continue
  fi
  # マージ済み (ancestor) かつ独自コミットなし
  if ! git merge-base --is-ancestor "$branch" origin/main 2>/dev/null; then
    continue
  fi
  ahead="$(git rev-list --count "origin/main..$branch" 2>/dev/null || echo 1)"
  if [ "$ahead" != "0" ]; then
    echo "SKIP (ahead=$ahead): $wt ($branch)"
    continue
  fi
  # 実行中プロセスの cwd が worktree 配下なら消さない (#596)
  if worktree_in_use "$wt"; then
    echo "SKIP (in use): $wt ($branch)"
    continue
  fi
  CANDIDATES=$((CANDIDATES + 1))
  if [ "$APPLY" = true ]; then
    git worktree remove "$wt"
    echo "REMOVED: $wt ($branch)"
    REMOVED=$((REMOVED + 1))
  else
    echo "CANDIDATE: $wt ($branch)"
  fi
done < <(git worktree list --porcelain | awk '/^worktree /{print substr($0, 10)}')

git worktree prune

if [ "$APPLY" = true ]; then
  echo "done: removed $REMOVED worktree(s)"
else
  echo "done: $CANDIDATES candidate(s) (dry-run; add --apply to remove)"
fi
