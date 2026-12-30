#!/usr/bin/env bash
# Runs the test suite with the current PHP version against several Laravel versions.
# Usage: test-versions.sh "<laravel> <testbench> <pest> [symfony]" ...
# Every combination runs, also after a failure. Each one gets a clean copy of the last commit.
set -uo pipefail

php="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')"
failed=()
failed_logs=()

# Composer refuses versions with known security holes. Laravel 10 and 11 have some that will not be
# fixed, but the package still supports them. Only these test installs skip that block.
advisory_block() { case "$1" in 10* | 11*) echo 0 ;; *) echo 1 ;; esac; }

run_combination() {
  local testbench="$1" pest="$2" symfony="$3"
  composer require --dev "orchestra/testbench:$testbench" "pestphp/pest:$pest" \
    "pestphp/pest-plugin-laravel:$pest" --no-interaction --no-update || return
  if [ -n "$symfony" ]; then
    composer require "symfony/process:$symfony" --no-interaction --no-update || return
  fi
  composer update --prefer-stable --prefer-dist --no-interaction --no-progress || return
  vendor/bin/pest
}

for combination in "$@"; do
  read -r laravel testbench pest symfony <<< "$combination"
  echo "=== PHP $php, Laravel $laravel ==="
  copy="$(mktemp -d)"
  log="$(mktemp)"
  COMPOSER_POLICY_ADVISORIES_BLOCK="$(advisory_block "$laravel")"
  export COMPOSER_POLICY_ADVISORIES_BLOCK
  if git archive HEAD | tar -x -C "$copy" \
    && (cd "$copy" && run_combination "$testbench" "$pest" "${symfony:-}") 2>&1 | tee "$log"; then
    echo "Passed: PHP $php, Laravel $laravel"
  else
    echo "Failed: PHP $php, Laravel $laravel"
    failed+=("Laravel $laravel")
    failed_logs+=("$log")
  fi
  rm -rf "$copy"
done

# The failure report only holds the last lines of a step, so repeat the end of each failed output.
if [ "${#failed[@]}" -gt 0 ]; then
  for i in "${!failed[@]}"; do
    printf '\n=== Failed: PHP %s, %s ===\n' "$php" "${failed[$i]}"
    tail -c $((5000 / ${#failed[@]})) "${failed_logs[$i]}"
  done
  printf 'Failed with PHP %s: %s\n' "$php" "$(IFS=,; echo "${failed[*]}")"
  exit 1
fi
