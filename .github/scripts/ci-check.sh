#!/usr/bin/env bash
# Decides whether the newest commit still needs a test run.
# Outputs: run (true/false), last_passed (commit or empty), last_scanned (commit or empty).
# If anything here fails, the step has no "run" output and the workflow runs the tests.
set -euo pipefail

# These are step names in the workflow. Change them in both places.
SETUP_STEP='Mark setup as finished'
SCAN_STEP='Mark secret scan as finished'
PASSED_STEP='Mark commit as passed'
REPORT_STEP='Report failure'

# A run whose setup or secret scan did not finish, or whose failure report did not reach the
# webhook, is repeated until there are this many such runs for the commit.
MAX_TRIES=3

# How many times a complete run finishes a setup: more than 1 with a matrix, or with several setups
# in one job. A matrix job that never started has no steps, so the number has to be known here.
SETUPS="${SETUPS:-1}"

workflow="${GITHUB_WORKFLOW_REF%%@*}"
runs_url="repos/$GITHUB_REPOSITORY/actions/workflows/${workflow##*/}/runs"

# Lists finished runs of this workflow on this branch, as "<run id> <commit> <conclusion> <event>": the
# newest commit first and, per commit, the oldest run first, because later runs mostly skipped.
# Only success and failure can count: a cancelled or timed-out run tested nothing.
list_runs() {
  gh api --paginate -X GET "$runs_url" -f branch="$GITHUB_REF_NAME" -f status=completed -f per_page=100 "$@" \
    --jq '.workflow_runs[] | select(.conclusion == "success" or .conclusion == "failure") | "\(.id) \(.head_sha) \(.conclusion) \(.event)"' \
    | awk '!($2 in runs) { order[++n] = $2 } { runs[$2] = $0 "\n" runs[$2] }
        END { for (i = 1; i <= n; i++) printf "%s", runs[order[i]] }'
}

# A finished scan counts only with a delivered report, so that a found secret is never lost.
# Prints "<verdict> <secret scan counts>" for one run, from the results of its steps:
# passed, failed (tested and reported), incomplete (reported, but not fully tested),
# unreported, or none (skipped or never started).
read_run() {
  gh api "repos/$GITHUB_REPOSITORY/actions/runs/$1/jobs?per_page=100" | jq -r \
    --argjson setups "$SETUPS" --arg setup "$SETUP_STEP" --arg scan "$SCAN_STEP" --arg passed "$PASSED_STEP" --arg report "$REPORT_STEP" '
    [.jobs[].steps[]?] as $steps
    | def results($name): [$steps[] | select(.name == $name) | .conclusion];
    def succeeded($name): results($name) | length > 0 and all(. == "success");
    (if succeeded($passed) then "passed"
     elif succeeded($report) then (if succeeded($setup) and (results($setup) | length >= $setups) and succeeded($scan) then "failed" else "incomplete" end)
     elif results($report) | index("failure") then "unreported"
     else "none" end)
    + " " + (if succeeded($scan) and (succeeded($passed) or succeeded($report)) then "yes" else "no" end)'
}

run=true
last_passed=''
last_scanned=''

# 1. Was this commit tested before? Read its runs from the newest to the oldest.
if [ "${FORCE:-}" = true ]; then
  echo 'Forced run.'
else
  tries=0
  lookups=0
  same_commit="$(list_runs -f head_sha="$GITHUB_SHA" | tac)"
  while read -r id _ conclusion _; do
    [ -n "$id" ] || continue
    if [ "$conclusion" = success ]; then
      # A successful run is proof by itself: it passed, or it skipped because an earlier run had
      # tested the commit. This needs no step results, which GitHub deletes after some months.
      result=succeeded
    else
      # Runs that never started also end in failure. Reading many of them takes too long, and an
      # unread run could hold an unreported failure: test again instead of looking further.
      lookups=$((lookups + 1))
      [ "$lookups" -le 20 ] || break
      result="$(read_run "$id")"
    fi
    case "$result" in
      none*) continue ;;
      incomplete* | unreported*)
        tries=$((tries + 1))
        [ "$tries" -ge "$MAX_TRIES" ] || continue
        run=false
        echo "Commit $GITHUB_SHA had $tries runs that could not finish or report. Not trying again." ;;
      *)
        # Tested. A newer run that did not finish or report still has to be repeated.
        [ "$tries" -eq 0 ] || break
        run=false
        echo "Commit $GITHUB_SHA was already tested (run $id: $result). Nothing to do." ;;
    esac
    break
  done <<< "$same_commit"
fi

# 2. For a real run, find the last passed commit and the last commit that the secret scan covered.
# 70 lookups at most (about a minute): enough to look past a month of runs that never started.
if [ "$run" = true ]; then
  recent="$(list_runs)"
  lookups=0
  done_sha=''
  previous_sha=''
  while read -r id sha _ event; do
    # After a commit was tested, only a manual run can have tested it again.
    [ -n "$id" ] || continue
    [ "$sha" != "$done_sha" ] || [ "$event" = workflow_dispatch ] || continue
    [ "$sha" = "$previous_sha" ] || tries=0
    previous_sha="$sha"
    lookups=$((lookups + 1))
    [ "$lookups" -le 70 ] || break
    # A run that cannot be read proves nothing. Older proof only means more commits to scan.
    result="$(read_run "$id")" || { echo "Could not read run $id."; continue; }
    read -r verdict scanned <<< "$result"
    [ -n "$last_scanned" ] || [ "$scanned" != yes ] || last_scanned="$sha"
    case "$verdict" in
      passed) last_passed="$sha"; break ;;
      failed) done_sha="$sha" ;;
      incomplete | unreported)
        # A manual run that did not finish or report makes the next starts test the commit again.
        if [ "$sha" = "$done_sha" ]; then done_sha=''; tries=0; fi
        tries=$((tries + 1))
        [ "$tries" -lt "$MAX_TRIES" ] || done_sha="$sha" ;;
    esac
  done <<< "$recent"
  echo "Testing $GITHUB_SHA. Last passed: ${last_passed:-unknown}. Last scanned: ${last_scanned:-unknown}."
fi

{
  echo "run=$run"
  echo "last_passed=$last_passed"
  echo "last_scanned=$last_scanned"
} >> "$GITHUB_OUTPUT"
