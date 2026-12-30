#!/usr/bin/env bash
# Decides whether the newest commit still needs a test run.
# Outputs: run (true/false), last_passed (commit or empty), last_scanned (commit or empty).
# If anything here fails, the step has no "run" output and the workflow runs the tests.
set -euo pipefail

# These are step names in the workflow. Change them in both places.
PASSED_STEP='Mark commit as passed'
REPORT_STEP='Report failure'
SCAN_STEP='Scan new commits for secrets'

workflow="${GITHUB_WORKFLOW_REF%%@*}"
runs_url="repos/$GITHUB_REPOSITORY/actions/workflows/${workflow##*/}/runs"

# Lists finished runs of this workflow on this branch, as "<run id> <commit> <conclusion>": the
# newest commit first and, per commit, the oldest run first, because later runs of a tested commit only skipped.
# Only success and failure can count: a cancelled or timed-out run tested nothing.
list_runs() {
  gh api --paginate -X GET "$runs_url" -f branch="$GITHUB_REF_NAME" -f status=completed -f per_page=100 "$@" \
    --jq '.workflow_runs[] | select(.conclusion == "success" or .conclusion == "failure") | "\(.id) \(.head_sha) \(.conclusion)"' \
    | awk '!($2 in runs) { order[++n] = $2 } { runs[$2] = $0 "\n" runs[$2] }
        END { for (i = 1; i <= n; i++) printf "%s", runs[order[i]] }'
}

# Prints "<verdict> <scanned>" for one run, from the results of its steps.
# A run that skipped, or that never started, has none of these steps finished: verdict "none".
read_run() {
  gh api "repos/$GITHUB_REPOSITORY/actions/runs/$1/jobs?per_page=100" | jq -r \
    --arg passed "$PASSED_STEP" --arg report "$REPORT_STEP" --arg scan "$SCAN_STEP" '
    [.jobs[].steps[]?] as $steps
    | def result($name): [$steps[] | select(.name == $name) | .conclusion][0];
    (if result($passed) == "success" then "passed"
     elif result($report) == "success" then "failed"
     elif result($report) == "failure" then "unreported"
     else "none" end)
    + " " + (result($scan) | if . == "success" or . == "failure" then "yes" else "no" end)'
}

run=true
last_passed=''
last_scanned=''

# 1. Was this commit tested before?
if [ "${FORCE:-}" = true ]; then
  echo 'Forced run.'
else
  unreported=0
  same_commit="$(list_runs -f head_sha="$GITHUB_SHA")"
  # A successful run is proof by itself: it passed, or it skipped because an earlier run had tested
  # the commit. This needs no step results, which GitHub deletes after some months.
  skip_proof="$(awk '$3 == "success" { print $1; exit }' <<< "$same_commit")"
  if [ -n "$skip_proof" ]; then
    run=false
    echo "Commit $GITHUB_SHA was already tested (run $skip_proof succeeded). Nothing to do."
  fi
  while [ "$run" = true ] && read -r id _; do
    [ -n "$id" ] || continue
    result="$(read_run "$id")"
    case "$result" in
      passed* | failed*) run=false ;;
      # The report did not reach the webhook. Try again, but not forever.
      unreported*) unreported=$((unreported + 1)); [ "$unreported" -lt 3 ] || run=false ;;
    esac
    if [ "$run" = false ]; then
      echo "Commit $GITHUB_SHA was already tested in run $id ($result). Nothing to do."
      break
    fi
  done <<< "$same_commit"
fi

# 2. For a real run, find the last passed commit and the last commit that the secret scan covered.
# 70 lookups at most (about a minute): enough to look past a month of runs that never started.
if [ "$run" = true ]; then
  recent="$(list_runs)"
  lookups=0
  tested_sha=''
  while read -r id sha _; do
    [ -n "$id" ] && [ "$sha" != "$tested_sha" ] || continue
    lookups=$((lookups + 1))
    [ "$lookups" -le 70 ] || break
    read -r verdict scanned <<< "$(read_run "$id")"
    [ "$verdict" = passed ] || [ "$verdict" = failed ] || continue
    tested_sha="$sha"
    [ -n "$last_scanned" ] || [ "$scanned" = no ] || last_scanned="$sha"
    if [ "$verdict" = passed ]; then
      last_passed="$sha"
      break
    fi
  done <<< "$recent"
  echo "Testing $GITHUB_SHA. Last passed: ${last_passed:-unknown}. Last scanned: ${last_scanned:-unknown}."
fi

{
  echo "run=$run"
  echo "last_passed=$last_passed"
  echo "last_scanned=$last_scanned"
} >> "$GITHUB_OUTPUT"
