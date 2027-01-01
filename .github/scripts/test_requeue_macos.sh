#!/usr/bin/env bash
#
# test_requeue_macos.sh — regression tests for requeue-macos.sh.
#
# Usage: bash .github/scripts/test_requeue_macos.sh
#
# `gh` is stubbed via PATH: GETs answer from JSON files in $TMP/api (through
# the caller's --jq, as gh does), POSTs are written down in $TMP/posts.

set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/requeue-macos.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT

passed=0
failed=0

# --- stub gh ---------------------------------------------------------------
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
[ "$1" = api ] || { echo "stub gh: unexpected: $*" >&2; exit 2; }
shift
method=GET; filter=.; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    --jq) filter="$2"; shift ;;
    --paginate) ;;
    *) url="$1" ;;
  esac
  shift
done
if [ "$method" = POST ]; then
  case " ${STUB_REFUSED:-} " in *" $url "*) echo "HTTP 403" >&2; exit 1 ;; esac
  echo "$url" >> "$STUB/posts"
  exit 0
fi
case "$url" in
  "repos/o/r/pulls?state=open&per_page=100") f=pulls ;;
  "repos/o/r/actions/workflows/ios.yml/runs?event=pull_request&per_page=100") f=ios ;;
  "repos/o/r/actions/workflows/workflow-smoke.yml/runs?event=pull_request&per_page=100") f=smoke ;;
  repos/o/r/actions/runs/*/jobs"?filter=latest&per_page=100")
    f="jobs-$(echo "$url" | cut -d/ -f6)"
    [ ! -f "$STUB/pushed" ] || mv "$STUB/pushed" "$STUB/api/pulls" ;;
  repos/o/r/actions/runs/*[!0-9]*) echo "stub gh: unexpected url: $url" >&2; exit 2 ;;
  repos/o/r/actions/runs/*) f="run-${url##*/}" ;;
  *) echo "stub gh: unexpected url: $url" >&2; exit 2 ;;
esac
[ -f "$STUB/api/$f" ] || { echo "HTTP 502" >&2; exit 1; }
jq -r "$filter" "$STUB/api/$f"
EOF
# A wait takes no time here, but what $TMP/later holds is the state of run 10 after it.
cat > "$TMP/bin/sleep" <<'EOF'
#!/usr/bin/env bash
[ ! -f "$STUB/later" ] || mv "$STUB/later" "$STUB/api/run-10"
EOF
chmod +x "$TMP/bin/gh" "$TMP/bin/sleep"
export PATH="$TMP/bin:$PATH" STUB="$TMP"
# Never talk to the real GitHub.
[ "$(command -v gh)" = "$TMP/bin/gh" ] || { echo "the stub gh is not in place" >&2; exit 1; }

# --- what the API would say ------------------------------------------------
reset() {
  rm -rf "$TMP/api" "$TMP/posts" "$TMP/pushed" "$TMP/later"
  mkdir "$TMP/api"
  : > "$TMP/posts"
  unset STUB_REFUSED DRY_RUN
  echo '[{"head":{"sha":"aaa"}}]' > "$TMP/api/pulls"
  runs ios
  runs smoke
}

# runs <ios|smoke> [run...] — newest first, as GitHub lists them
runs() {
  local f="$1"; shift
  printf '%s\n' "$@" | jq -s '{workflow_runs: .}' > "$TMP/api/$f"
}

# run <id> [sha] [attempt] [conclusion] [days old] [branch] [repo id]
run() {
  jq -nc --argjson id "$1" --arg sha "${2:-aaa}" --argjson attempt "${3:-1}" --arg conclusion "${4:-failure}" \
    --argjson days "${5:-0}" --arg branch "${6:-topic}" --argjson repo "${7:-1}" \
    '{id: $id, head_sha: $sha, run_attempt: $attempt, head_branch: $branch, head_repository: {id: $repo},
      status: (if $conclusion == "null" then "in_progress" else "completed" end),
      conclusion: (if $conclusion == "null" then null else $conclusion end),
      created_at: (now - $days * 86400 | floor | todateiso8601)}'
}

# jobs <run id> [job...]
jobs() {
  local id="$1"; shift
  printf '%s\n' "$@" | jq -s '{jobs: .}' > "$TMP/api/jobs-$id"
}

# job <name> <conclusion> [runner] — a job with a runner has steps
job() {
  jq -nc --arg name "$1" --arg conclusion "$2" --arg runner "${3:-}" \
    '{name: $name, conclusion: $conclusion, runner_name: $runner,
      steps: (if $runner == "" then [] else [{name: "Set up job"}] end)}'
}

CHANGES="$(job changes success hosted-1)"
LOST_IOS="$(job ios-test cancelled)"

# expect <what> <run id>... — the runs that were put back in line, in order.
# With SAYS=<text>, the output must contain it. With RC=<n>, the script must
# end with it instead of 0.
expect() {
  local what="$1" want="" got out rc; shift
  for id in "$@"; do want+="repos/o/r/actions/runs/$id/rerun-failed-jobs"$'\n'; done
  out="$(bash "$DIR/requeue-macos.sh" o/r 2>&1)"; rc=$?
  got="$(cat "$TMP/posts")"$'\n'
  [ -n "$want" ] || want=$'\n'
  if [ "$rc" = "${RC:-0}" ] && [ "$got" = "$want" ] && [[ "$out" == *"${SAYS:-}"* ]]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    printf 'FAIL: %s\n  want: rc=%s %s %s\n  got:  rc=%s %s\n  output: %s\n' "$what" "${RC:-0}" "$want" "${SAYS:-}" "$rc" "$got" "$out"
  fi
}

# --- put back in line --------------------------------------------------------
reset
runs ios "$(run 10)"; jobs 10 "$CHANGES" "$LOST_IOS"
expect "ios-test without a runner" 10

reset
runs smoke "$(run 20)"
jobs 20 "$(job validate skipped)" "$(job 'safari-gate (0)' cancelled)" "$(job 'safari-gate (1)' success hosted-2)" "$(job safari-gate-all failure hosted-3)"
expect "one Safari leg without a runner, and the gate that sums them up" 20

reset
runs ios "$(run 10)"
jobs 10 "$CHANGES" "$(job 'ios-test-leg (unit)' success hosted-1)" "$(job 'ios-test-leg (ui-rest)' cancelled)" "$(job ios-test failure hosted-3)"
expect "one leg of ios-test without a runner, and the gate that sums them up" 10

reset
runs smoke "$(run 20)"
jobs 20 "$(job 'pytest-rs-unit (2)' cancelled)" "$(job pytest-rs failure hosted-3)" "$(job uv-gate failure hosted-4)"
expect "a pytest shard without a runner, and the two gates that sum them up" 20

reset
runs smoke "$(run 20)"
jobs 20 "$(job 'safari-gate (0)' success hosted-1)" "$(job 'safari-gate (1)' success hosted-2)" "$(job safari-gate-all cancelled)"
expect "a gate without a runner" 20

# A job that runs whatever became of the ones it needs is such a gate. One that
# the script does not know would keep its workflow from ever being rerun.
# `done < <(…)`, not a pipe: expect counts in this shell.
gates=0
while read -r workflow gate; do
  gates=$((gates + 1))
  reset
  runs "$workflow" "$(run 30)"; jobs 30 "$(job 'some leg' cancelled)" "$(job "$gate" failure hosted-3)"
  expect "$gate, a gate in the $workflow workflow" 30
done < <(
  for workflow in ios:ios.yml smoke:workflow-smoke.yml; do
    awk -v workflow="${workflow%%:*}" '
      /^  [A-Za-z0-9_-]+:/ { job = $1; sub(/:.*/, "", job) }
      /^    if: .*always\(\)/ { print workflow, job }' "$DIR/../workflows/${workflow#*:}"
  done
)
if [ "$gates" -ge 3 ]; then
  passed=$((passed + 1))
else
  failed=$((failed + 1))
  echo "FAIL: found only $gates gates in the workflows, there are at least uv-gate, pytest-rs and safari-gate-all"
fi

reset
runs ios "$(run 10)"; jobs 10 "$LOST_IOS"
runs smoke "$(run 20)"; jobs 20 "$(job 'safari-gate (0)' cancelled)" "$(job safari-gate-all failure hosted-3)"
expect "both workflows of a PR" 10 20

reset
runs ios "$(run 10 aaa 39 failure 6)"; jobs 10 "$LOST_IOS"
expect "after many attempts and some days" 10

reset
echo '[{"head":{"sha":"aaa"}},{"head":{"sha":"bbb"}},{"head":{"sha":"ccc"}},{"head":{"sha":"ddd"}}]' > "$TMP/api/pulls"
runs ios "$(run 14 ddd 1 success 0 four)" "$(run 13 ccc 1 failure 0 three)" "$(run 12 bbb 1 failure 0 two)" \
  "$(run 11 aaa 1 failure 0 one)" "$(run 10 old 1 failure 0 closed)"
jobs 10 "$LOST_IOS"; jobs 11 "$(job ios-test failure hosted-1)"; jobs 12 "$LOST_IOS"; jobs 13 "$LOST_IOS"
expect "every PR gets its turn, whatever became of the others" 12 13

reset
echo '[{"head":{"sha":"aaa"}},{"head":{"sha":"bbb"}}]' > "$TMP/api/pulls"
runs ios "$(run 11 bbb 1 failure 0 topic 2)" "$(run 10)"; jobs 10 "$LOST_IOS"; jobs 11 "$LOST_IOS"
expect "branches of the same name in two repositories" 10 11

# --- left alone ----------------------------------------------------------------
reset
expect "nothing has run"

reset
runs ios "$(run 10)"; jobs 10 "$CHANGES" "$(job ios-test failure hosted-1)"
expect "a test that failed"

reset
runs smoke "$(run 20)"
jobs 20 "$(job 'safari-gate (0)' cancelled)" "$(job 'safari-gate (1)' failure hosted-2)" "$(job safari-gate-all failure hosted-3)"
expect "a test that failed beside a leg without a runner"

reset
runs ios "$(run 10)"
jobs 10 "$CHANGES" "$(job 'ios-test-leg (unit)' failure hosted-1)" "$(job 'ios-test-leg (ui-rest)' cancelled)" "$(job ios-test failure hosted-3)"
expect "an iOS test that failed beside a leg without a runner"

reset
runs smoke "$(run 20)"
jobs 20 "$(job pytest-rs-browser failure hosted-1)" "$(job pytest-rs failure hosted-3)" "$(job uv-gate failure hosted-4)" \
  "$(job 'safari-gate (0)' cancelled)" "$(job safari-gate-all failure hosted-5)"
expect "a pytest lane that failed beside a Safari leg without a runner"

reset
runs smoke "$(run 20)"
jobs 20 "$(job validate failure hosted-1)" "$(job 'safari-gate (0)' cancelled)" "$(job safari-gate-all failure hosted-5)"
expect "a job that no gate sums up failed beside a Safari leg without a runner"

reset
runs ios "$(run 10)"; jobs 10 "$CHANGES" "$(job ios-test cancelled hosted-1)"
expect "a job that ran into its own timeout"

reset
runs ios "$(run 10)"; jobs 10 "$CHANGES" "$(job ios-test failure)"
expect "a job that GitHub refused to start"

reset
runs ios "$(run 10)"; jobs 10 "$(job changes-ios cancelled)" "$(job ios-test skipped)"
expect "no runner for the job that decides whether the tests run" 10

reset
runs ios "$(run 10)"; jobs 10 "$CHANGES" "$(job ios-test cancelled hosted-1 | jq -c '.steps = []')"
expect "a job cancelled between its runner and its first step"

reset
runs ios "$(run 10)"; jobs 10 "$CHANGES" "$(job ios-test cancelled hosted-1 | jq -c '.runner_name = null')"
expect "a job with steps but without the name of its runner"

reset
runs smoke "$(run 20)"
jobs 20 "$(job 'safari-gate (0)' success hosted-1)" "$(job 'safari-gate (1)' success hosted-2)" "$(job safari-gate-all failure hosted-3)"
expect "a gate that failed by itself"

reset
runs ios "$(run 10 old)"; jobs 10 "$LOST_IOS"
expect "a commit that is no longer the head of an open PR"

# A rerun of the old run would cancel the new one: they share a concurrency group.
reset
runs ios "$(run 11 aaa 1 null)" "$(run 10)"; jobs 10 "$LOST_IOS"
expect "a newer run of the same commit is under way"

reset
runs ios "$(run 11 bbb 1 null)" "$(run 10)"; jobs 10 "$LOST_IOS"
expect "a newer commit is under way, though the list of PRs does not have it yet"

reset
runs ios "$(run 10)"; jobs 10 "$LOST_IOS"
echo '[{"head":{"sha":"bbb"}}]' > "$TMP/pushed"
expect "a push in the middle of the sweep"

reset
runs ios "$(run 10 aaa 2 null)"; jobs 10 "$LOST_IOS"
expect "it is back in line already"

reset
runs ios "$(run 10 aaa 1 cancelled)"; jobs 10 "$LOST_IOS"
expect "a run that somebody cancelled"

reset
runs ios "$(run 10 aaa 40)"; jobs 10 "$LOST_IOS"
SAYS="::warning::ios.yml: giving up on run 10" expect "attempts are used up"

reset
runs ios "$(run 10 aaa 1 failure 8)"; jobs 10 "$LOST_IOS"
expect "a run from last week"

reset
runs ios "$(run 10)"; jobs 10 "$LOST_IOS"
export DRY_RUN=1
expect "a dry run"

# --- GitHub is unwell -----------------------------------------------------------
# The sweep goes on to the other runs, and is red at the end: with nobody to
# put the jobs back in line, a green run would hide that.
reset
runs ios "$(run 10)"; jobs 10 "$LOST_IOS"; echo '{"status":"completed"}' > "$TMP/api/run-10"
runs smoke "$(run 20)"; jobs 20 "$(job 'safari-gate (0)' cancelled)"
export STUB_REFUSED=repos/o/r/actions/runs/10/rerun-failed-jobs
RC=1 SAYS="::error::ios.yml: GitHub refused to rerun run 10" expect "one refusal does not keep the other from its turn" 20

reset
runs ios "$(run 10)"; jobs 10 "$LOST_IOS"; echo '{"status":"queued"}' > "$TMP/api/run-10"
export STUB_REFUSED=repos/o/r/actions/runs/10/rerun-failed-jobs
SAYS="ios.yml: run 10 is under way again" expect "another sweep was quicker"

reset
runs ios "$(run 10)"; jobs 10 "$LOST_IOS"
echo '{"status":"completed"}' > "$TMP/api/run-10"; echo '{"status":"in_progress"}' > "$TMP/later"
export STUB_REFUSED=repos/o/r/actions/runs/10/rerun-failed-jobs
SAYS="ios.yml: run 10 is under way again" expect "another sweep was quicker, and GitHub is slow to say so"

reset
runs ios "$(run 10)"; jobs 10 "$LOST_IOS" # and no answer about run 10 after the refusal
export STUB_REFUSED=repos/o/r/actions/runs/10/rerun-failed-jobs
RC=1 SAYS="::error::ios.yml: GitHub refused to rerun run 10" expect "a refusal without a reason"

reset
runs ios "$(run 11 aaa 1 failure 0 other)" "$(run 10)"; jobs 11 "$LOST_IOS" # and no answer about the jobs of 10
runs smoke "$(run 20)"; jobs 20 "$(job 'safari-gate (0)' cancelled)"
RC=1 SAYS="::error::ios.yml: could not read the jobs of run 10" expect "nothing is rerun blindly" 11 20

reset
rm "$TMP/api/ios"
runs smoke "$(run 20)"; jobs 20 "$(job 'safari-gate (0)' cancelled)"
RC=1 SAYS="::error::ios.yml: could not list the runs" expect "one workflow without a list of runs" 20

reset
runs ios "$(run 10)"; jobs 10 "$LOST_IOS"
rm "$TMP/api/pulls"
RC=1 SAYS="::error::ios.yml: could not list the open PRs" expect "no list of open PRs"

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]
