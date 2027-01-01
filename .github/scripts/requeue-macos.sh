#!/usr/bin/env bash
#
# requeue-macos.sh — put the macOS jobs that never got a runner back in line.
#
# Usage: requeue-macos.sh <owner/repo>      (DRY_RUN=1: only say what it would do)
#
# GitHub looks for a hosted macOS runner for 15 minutes. If it finds none, it
# cancels the job before the first step, and nothing tries again: a required
# check stays red although no test ran. The time limit cannot be configured.
#
# This goes over the open PRs and reruns the failed jobs of a run only if every
# one of them is such a job. A test that failed, or a job that ran into its own
# timeout, had a runner and is left alone.
#
# If GitHub does not answer, or refuses, the sweep goes on with the other runs
# and ends with 1: a green run would hide that nothing is put back in line.

set -euo pipefail

REPO="${1:?usage: requeue-macos.sh <owner/repo>}"
WORKFLOWS=(ios.yml workflow-smoke.yml)
MAX_ATTEMPTS=40 # GitHub refuses to rerun a run more than 50 times
MAX_AGE_DAYS=7

# The newest run of each branch, if it failed. An older one would only keep a
# macOS runner from the commit that counts.
candidates='
  .workflow_runs
  | group_by([.head_repository.id, .head_branch]) | map(max_by(.id)) | sort_by(.id)[]
  | select(.status == "completed" and .conclusion == "failure")
  | select((.created_at | fromdateiso8601) > now - '"$MAX_AGE_DAYS"' * 86400)
  | "\(.id) \(.head_sha) \(.run_attempt)"'

# A gate has a runner of its own and fails because a job it sums up did, so its
# failure says nothing: that job is in the list too. (Where ios-test runs the
# tests itself, its failure leaves the list empty, and the run is left alone.)
# What kind of runner a job waited for does not matter: without changes-ios,
# ios-test is skipped, and a skipped check counts as passed.
verdict='
  [.jobs[]
   | select(.conclusion != "success" and .conclusion != "skipped")
   | select((.conclusion == "failure" and (.name | IN("safari-gate-all", "uv-gate", "pytest-rs", "ios-test"))) | not)]
  | if length > 0 and all(.conclusion == "cancelled" and (.runner_name // "") == "" and (.steps | length) == 0)
    then "lost" else "leave" end'

rc=0
fail() {
  echo "::error::$1"
  rc=1
}

for workflow in "${WORKFLOWS[@]}"; do
  if ! runs="$(gh api "repos/$REPO/actions/workflows/$workflow/runs?event=pull_request&per_page=100" --jq "$candidates")"; then
    fail "$workflow: could not list the runs"
    continue
  fi
  while read -r id sha attempt; do
    [ -n "$id" ] || continue
    if ! answer="$(gh api "repos/$REPO/actions/runs/$id/jobs?filter=latest&per_page=100" --jq "$verdict")"; then
      fail "$workflow: could not read the jobs of run $id"
      continue
    fi
    if [ "$answer" != lost ]; then
      echo "$workflow: run $id failed on a runner, left alone"
      continue
    fi
    # Asked last, and anew for each run: there may have been a push. One that
    # comes later still is safe, a rerun does not cancel the runs in its group.
    if ! heads="$(gh api --paginate "repos/$REPO/pulls?state=open&per_page=100" --jq '.[].head.sha')"; then
      fail "$workflow: could not list the open PRs"
    elif ! grep -qxF "$sha" <<< "$heads"; then
      echo "$workflow: run $id is not the head of an open PR, left alone"
    elif [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
      echo "::warning::$workflow: giving up on run $id, no runner in $attempt attempts"
    elif [ -n "${DRY_RUN:-}" ]; then
      echo "$workflow: run $id got no runner on attempt $attempt, would rerun it"
    elif gh api -X POST "repos/$REPO/actions/runs/$id/rerun-failed-jobs" > /dev/null; then
      echo "$workflow: run $id got no runner on attempt $attempt, back in line"
    # Refused. Two sweeps often meet, and the state of the run may lag behind
    # the other one's request.
    elif sleep 10 && status="$(gh api "repos/$REPO/actions/runs/$id" --jq .status)" && [ "$status" != completed ]; then
      echo "$workflow: run $id is under way again, another sweep or a person was quicker"
    else
      fail "$workflow: GitHub refused to rerun run $id"
    fi
  done <<< "$runs"
done
exit "$rc"
