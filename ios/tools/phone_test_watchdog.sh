#!/bin/bash
# Runs a phone test command (xcodebuild test-without-building on a connected iPhone) with its output in <log>, and
# ends it when it can make no progress: Xcode waits for ever on a locked phone ("Unlock iPhone L to Continue"),
# holding the Mac's build gate for every other build. Ends the run once that message has stood for a minute, or
# after <limit> seconds in all; exits with the command's own status, or 124 when it was ended.
#   tools/phone_test_watchdog.sh <log> <limit seconds> <command> [args...]
set -uo pipefail
log=${1:?usage: phone_test_watchdog.sh <log> <limit seconds> <command...>}
limit=${2:?usage: phone_test_watchdog.sh <log> <limit seconds> <command...>}
shift 2
"$@" > "$log" 2>&1 &
pid=$!
started=$SECONDS locked_since=
while kill -0 "$pid" 2> /dev/null; do
  sleep 15
  kill -0 "$pid" 2> /dev/null || break  # it ended during the sleep: its own status, never a timeout
  # locked when the newest unlock request comes after the newest sign of progress (a test or a step starting): a
  # phone that locks between a test's launches is caught too
  lock=$(grep -n "Unlock .* to Continue" "$log" | tail -1 | cut -d: -f1)
  progress=$(grep -nE "Test Case .* started|^ +t = " "$log" | tail -1 | cut -d: -f1)
  if [ -n "$lock" ] && [ "$lock" -gt "${progress:-0}" ]; then
    locked_since=${locked_since:-$SECONDS}
    if [ $((SECONDS - locked_since)) -ge 60 ]; then
      echo "the phone is locked: ending the run (unlock it, set Auto-Lock to Never, and run again)" >&2
      kill "$pid"; wait "$pid" 2> /dev/null; exit 124
    fi
  else
    locked_since=
  fi
  if [ $((SECONDS - started)) -ge "$limit" ]; then
    echo "the run took over $limit s: ending it" >&2
    kill "$pid"; wait "$pid" 2> /dev/null; exit 124
  fi
done
wait "$pid"
