#!/usr/bin/env bash
# Scans every commit since the last scanned one. Prints where a secret is, never the secret.
set -euo pipefail

base="${LAST_SCANNED:-}"
if [ -n "$base" ] && git cat-file -e "$base^{commit}" 2> /dev/null; then
  range="$base..HEAD"
else
  # First run, or the history was rewritten. Older history is not scanned.
  range='--since=14.days HEAD'
fi
echo "Scanning commits: $range"

# The file holds the found values, so that ci-report.sh can remove them from the report.
findings="$RUNNER_TEMP/gitleaks.json"
status=0
"$RUNNER_TEMP/gitleaks" git --no-banner --log-level warn --exit-code 9 --log-opts="$range" \
  --report-format json --report-path "$findings" . || status=$?

if [ "$status" -eq 9 ]; then
  echo 'Secrets found. Replace each one at its provider and remove it from the code:'
  jq -r '.[] | "- \(.RuleID) in \(.File), line \(.StartLine), commit \(.Commit)"' "$findings"
elif [ "$status" -ne 0 ]; then
  echo "The secret scan did not finish (gitleaks exit code $status)."
fi
# Only a finished scan counts. ci-check.sh has the same commits scanned again after any other end.
case "$status" in 0 | 9) echo 'finished=true' >> "${GITHUB_OUTPUT:-/dev/null}" ;; esac
exit "$status"
