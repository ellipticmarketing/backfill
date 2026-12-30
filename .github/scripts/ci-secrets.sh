#!/usr/bin/env bash
# Scans every commit since the last scanned one. Prints where a secret is, never the secret.
set -euo pipefail

# Start after the last scanned commit. If that is unknown (first run, or the older runs could not be
# read), start after SCAN_START, a fixed commit whose history was checked when this was set up. If
# neither is part of this history any more, scan all of it. No commit is ever left out by its age.
range=HEAD
for base in "${LAST_SCANNED:-}" "${SCAN_START:-}"; do
  if [ -n "$base" ] && git merge-base --is-ancestor "$base" HEAD 2> /dev/null; then
    range="$base..HEAD"
    break
  fi
done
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
