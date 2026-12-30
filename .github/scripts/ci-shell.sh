#!/usr/bin/env bash
# Default shell of the job. Runs a step like "shell: bash" does, and keeps a copy of the output
# of a step that fails or is stopped, so that ci-report.sh can send it.
mkdir -p "$RUNNER_TEMP/ci-logs"
log="$RUNNER_TEMP/ci-logs/$(date +%s%N).log"
exec 3> >(tee -i "$log")
tee_pid=$!

# At a time limit GitHub signals only this process. The step runs in its own process group (set -m)
# and gets the signal from here. Otherwise its remaining commands would keep running after the stop.
stopped=''
set -m
bash --noprofile --norc -eo pipefail "$1" >&3 2>&1 3>&- &
step=$!
trap 'stopped=yes; kill -INT -- "-$step" 2> /dev/null' INT
trap 'stopped=yes; kill -TERM -- "-$step" 2> /dev/null' TERM
exec 3>&-

# A signal ends "wait" early, so wait until the step is really gone.
while :; do
  wait "$step"
  status=$?
  kill -0 "$step" 2> /dev/null || break
done

# Let tee finish, but do not wait for a server that the step left running in the background.
for _ in {1..20}; do
  kill -0 "$tee_pid" 2> /dev/null || break
  sleep 0.1
done

# The log of a stopped step gets no exit code line. ci-report.sh then says that it was stopped.
if [ -n "$stopped" ]; then
  exit "$status"
elif [ "$status" -eq 0 ]; then
  rm -f "$log"
else
  printf '\nExit code %s.\n' "$status" >> "$log"
fi
exit "$status"
