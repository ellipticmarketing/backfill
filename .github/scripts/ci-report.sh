#!/usr/bin/env bash
# Sends one signed POST about a failed run. Fails if the report was not delivered.
set -euo pipefail

if [ -z "${WEBHOOK_URL:-}" ] || [ -z "${WEBHOOK_SECRET:-}" ]; then
  echo '::error::T3_CI_WEBHOOK_URL or T3_CI_WEBHOOK_SECRET is missing. Nobody was told about this failure.'
  exit 1
fi

work="$(mktemp -d)"
run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"

# Names of the failed steps. GitHub may need a few seconds to list the last one.
echo '[]' > "$work/steps.json"
for _ in 1 2 3; do
  if gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT/jobs?per_page=100" 2> /dev/null \
    | jq '[.jobs[].steps[]? | select(.conclusion == "failure" or .conclusion == "timed_out") | .name]' > "$work/found.json" \
    && jq -e 'length > 0' "$work/found.json" > /dev/null; then
    mv "$work/found.json" "$work/steps.json"
    break
  fi
  sleep "${RETRY_SLEEP:-3}"
done

# Commits since the last pass. Without a known pass, only the newest commit.
if [ -n "${LAST_PASSED:-}" ] && git cat-file -e "$LAST_PASSED^{commit}" 2> /dev/null; then
  range=("$LAST_PASSED..HEAD")
else
  LAST_PASSED=''
  range=(-1 HEAD)
fi
git log --max-count=30 --format='%H%x1f%an%x1f%s' "${range[@]}" > "$work/commits.txt"

# Output of the failed steps, an equal share for each, always the last lines.
shopt -s nullglob
logs=("$RUNNER_TEMP"/ci-logs/*.log)
share=$((6000 / (${#logs[@]} > 0 ? ${#logs[@]} : 1)))
: > "$work/logs.jsonl"
for log in "${logs[@]}"; do
  # Remove colour codes, overwritten progress lines, empty lines and control characters.
  tail -c 100000 "$log" | iconv -c -f utf-8 -t utf-8 \
    | LC_ALL=C sed -E 's/\x1b\[[0-9;?]*[ -\/]*[@-~]//g; s/\x1b\][^\x07\x1b]*(\x07|\x1b\\)//g; s/\r$//; s/.*\r//; s/[ \t]+$//; /^$/d' \
    | LC_ALL=C tr -d '\000-\010\013-\037\177' | jq -Rsc 'rtrimstr("\n")' >> "$work/logs.jsonl" || true
done

# Values that must not leave the runner: secrets of this job, the webhook's own address and secret,
# and secrets that gitleaks found.
printf '%s' "${HIDE_VALUES:-}" > "$work/hide.txt"
# The findings file is missing if the scan did not run, and incomplete if the scan was stopped.
jq -es 'length == 1 and (.[0] | type == "array")' "$RUNNER_TEMP/gitleaks.json" > /dev/null 2>&1 \
  || echo '[]' > "$RUNNER_TEMP/gitleaks.json"

export WEBHOOK_URL WEBHOOK_SECRET
export GITHUB_REPOSITORY GITHUB_REF_NAME GITHUB_SHA GITHUB_RUN_ID GITHUB_RUN_ATTEMPT LAST_PASSED run_url
jq -n --argjson share "$share" \
  --slurpfile steps "$work/steps.json" --slurpfile logs "$work/logs.jsonl" \
  --slurpfile found "$RUNNER_TEMP/gitleaks.json" \
  --rawfile hide "$work/hide.txt" --rawfile commits "$work/commits.txt" '
  # Secret values: whole, per line, and per word without the keys of a JSON value.
  ([$found[0][]?.Secret | strings | ., splits("\\s*\n\\s*")]
    + [env.WEBHOOK_URL, env.WEBHOOK_SECRET | splits("\\s*\n\\s*")]
    + [$hide | splits("\\s*\n\\s*")]
    + [$hide | gsub("\"[^\"]*\"\\s*:"; " ") | splits("\\s*\n\\s*"), splits("[\\s\"{},]+")]
    | map(select(length >= 6)) | unique | sort_by(-length)) as $values
  | def clean: reduce $values[] as $value (.; split($value) | join("***"));
  {
    id: "\(env.GITHUB_REPOSITORY):\(env.GITHUB_RUN_ID):\(env.GITHUB_RUN_ATTEMPT)",
    repo: env.GITHUB_REPOSITORY,
    branch: env.GITHUB_REF_NAME,
    sha: env.GITHUB_SHA,
    run_url: env.run_url,
    failed_steps: $steps[0],
    summary: (
      [$logs[] | clean
        | if test("Exit code [0-9]+\\.$") then . else . + "\n(Stopped before it ended, probably by its time limit.)" end
        | if length > $share then .[-$share:] else . end]
      | if length == 0 then "No output was kept. Open the run." else join("\n--- next failed step ---\n") end),
    last_passed_sha: (env.LAST_PASSED | if . == "" then null else . end),
    commits: [$commits | split("\n")[] | select(. != "") | split("\u001f")
      | {sha: .[0], author: (.[1] | clean | .[:100]), subject: (.[2] | clean | .[:200])}]
  }' > "$work/body.json"

signature="$(openssl dgst -sha256 -hmac "$WEBHOOK_SECRET" -r < "$work/body.json" | cut -d' ' -f1)"

for attempt in 1 2 3 4; do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -X POST \
    -H 'Content-Type: application/json' -H "x-signature-256: sha256=$signature" \
    --data-binary "@$work/body.json" "$WEBHOOK_URL")" || true
  case "$code" in 2??) echo "Failure reported (HTTP $code)."; exit 0 ;; esac
  echo "Attempt $attempt failed (HTTP ${code:-000})."
  [ "$attempt" -eq 4 ] || sleep $((attempt * ${RETRY_SLEEP:-10}))
done
echo '::error::The failure report could not be delivered. The next scheduled start tests this commit again.'
exit 1
