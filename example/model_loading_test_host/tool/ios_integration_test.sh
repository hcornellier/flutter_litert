#!/usr/bin/env bash
# Runs one integration test file on the booted iOS simulator $SIMULATOR_UDID:
#
#   bash tool/ios_integration_test.sh integration_test/x_test.dart [flutter test args]
#
# Run it from this app's folder. A launch or connection failure before any
# test ran is tried again on a fresh simulator; a test that fails ends the
# run at once, so a flaky test is never hidden by a second attempt. The xcrun
# stand-in in scripts/ios_simulator_launch holds the launch until flutter's
# log stream is connected, as device-tests-manual.yml explains.
set +e
set -u

test_file=$1
shift
root=$(cd ../.. && pwd)
temp=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
attempt_timeout=${IOS_ATTEMPT_TIMEOUT:-2400}
max=3
poll=5
launch_gate="$root/scripts/ios_simulator_launch"
export IOS_LAUNCH_GATE_LOG="$temp/ios-launch-gate.log"
infra='(unable to start the app|could not build the application|failed to (install|launch|foreground)|error waiting for a debug connection|lost connection to device|no devices found|no supported devices|(^|[^0-9])0 tests? passed)'
failed='([1-9][0-9]* tests? failed|some tests failed|passed, [1-9][0-9]* failed)'
passed='([1-9][0-9]* tests? passed|All tests passed)'
name=$(basename "$test_file")
for attempt in $(seq 1 "$max"); do
  log="$temp/ios-${name%.dart}-attempt-$attempt.log"
  rm -f "$log" "$IOS_LAUNCH_GATE_LOG"
  echo "::group::iOS $name (attempt $attempt/$max)"
  PATH="$launch_gate:$PATH" flutter test --reporter expanded "$test_file" \
    -d "$SIMULATOR_UDID" "$@" > "$log" 2>&1 &
  pid=$!
  verdict=""
  elapsed=0
  while [ "$elapsed" -lt "$attempt_timeout" ]; do
    if grep -qaiE "$infra" "$log"; then verdict="infra"; break; fi
    if grep -qaiE "$failed" "$log"; then verdict="testfail"; break; fi
    if grep -qaE "$passed" "$log"; then verdict="pass"; break; fi
    kill -0 "$pid" 2>/dev/null || { verdict="exited"; break; }
    sleep "$poll"; elapsed=$((elapsed+poll))
  done
  kill -TERM "$pid" 2>/dev/null; sleep 30; kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  cat "$log"
  cat "$IOS_LAUNCH_GATE_LOG" 2>/dev/null
  echo "::endgroup::"
  if grep -qaE "$passed" "$log" && ! grep -qaiE "$infra|$failed" "$log"; then verdict="pass"; fi
  if [ "$verdict" = "pass" ]; then echo "passed on attempt $attempt"; exit 0; fi
  if [ "$verdict" = "testfail" ]; then echo "::error::iOS test failure on attempt $attempt"; exit 1; fi
  echo "::warning::iOS attempt $attempt did not start its tests ($verdict); trying again on a fresh simulator"
  pkill -9 xcodebuild 2>/dev/null || true
  xcrun simctl shutdown "$SIMULATOR_UDID" 2>/dev/null || true
  xcrun simctl erase "$SIMULATOR_UDID" 2>/dev/null || true
  xcrun simctl boot "$SIMULATOR_UDID" 2>/dev/null || true
  xcrun simctl bootstatus "$SIMULATOR_UDID" -b
done
echo "::error::iOS failed after $max attempts"
exit 1
