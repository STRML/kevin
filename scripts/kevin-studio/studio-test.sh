#!/bin/bash
# Build Kevin for testing and run the app simulator suite. Prints KEVIN-DONE on any finish.
# Runs on the remote macOS build host (${KEVIN_BUILD_HOST:-build-host} with the iOS simulator runtime). The tree lives at the same absolute path as on the Mac,
# because SwiftPM's artifact cache records absolute paths. Queue it through the cluster queue as a borrow of that build host.
cd "${KEVIN_TREE:?set KEVIN_TREE to the worktree path}" || { echo "KEVIN-NO-TREE"; echo KEVIN-DONE; exit 2; }

kevin_sim() {
  local name="Kevin iPhone 17" rt udid
  udid=$(xcrun simctl list devices available | sed -n "s/^ *$name (\([0-9A-F-]*\)).*/\1/p" | head -1)
  if [ -z "$udid" ]; then
    rt=$(xcrun simctl list runtimes | sed -n 's/.*\(com.apple.CoreSimulator.SimRuntime.iOS-27-2\)$/\1/p' | head -1)
    udid=$(xcrun simctl create "$name" "com.apple.CoreSimulator.SimDeviceType.iPhone-17" "${rt:-com.apple.CoreSimulator.SimRuntime.iOS-27-2}")
  fi
  echo "$udid"
}
KEVIN_SIM_ID=${KEVIN_SIM_ID:-$(kevin_sim)}; echo "SIM $KEVIN_SIM_ID"
cat .kevin-head 2>/dev/null; date
DD="$HOME/build/kevin-dd"; LOG="$HOME/build/kevin-logs"; mkdir -p "$LOG"
S=$(date +%s)
xcodebuild build-for-testing -project Heeler.xcodeproj -scheme Heeler -destination "platform=iOS Simulator,id=$KEVIN_SIM_ID" -derivedDataPath "$DD" -clonedSourcePackagesDirPath .ci/source-packages COMPILER_INDEX_STORE_ENABLE=NO > "$LOG/build.log" 2>&1
B=$?; echo "BUILD_EXIT $B in $(( $(date +%s)-S )) s"
grep -E "\.swift:[0-9]+:[0-9]+: error|BUILD (SUCC|FAIL)" "$LOG/build.log" | sed -E 's#.*/kevin-verify/##' | sort -u | head -30
if [ "$B" = 0 ]; then
  ( exec >/dev/null 2>&1 </dev/null; sleep 2700; pkill -f run-app-simulator-tests.py; pkill -f "xcodebuild test-without-building" ) & WD=$!
  python3 scripts/run-app-simulator-tests.py -project Heeler.xcodeproj -scheme Heeler -destination "platform=iOS Simulator,id=$KEVIN_SIM_ID" -derivedDataPath "$DD" test-without-building ${KEVIN_ONLY:+-only-testing:$KEVIN_ONLY} > "$LOG/test.log" 2>&1
  echo "APP_EXIT $?"; pkill -P $WD 2>/dev/null; kill $WD 2>/dev/null
  grep -E "started\.$" "$LOG/test.log" | sed 's/^[^A-Za-z]*//' | sort > "$LOG/started.txt"; grep -E "(passed|failed) after" "$LOG/test.log" | sed -E 's/^[^A-Za-z]*Test (.*) (passed|failed) after.*/Test \1 started./' | sort > "$LOG/ended.txt"; echo "UNFINISHED:"; comm -23 "$LOG/started.txt" "$LOG/ended.txt" | head -5
  grep -E "Test run with|TEST (EXECUTE )?(SUCC|FAIL)" "$LOG/test.log" | sort -u | head
  grep -E "SCROLLGATE|SHOT-" "$LOG/test.log" | sed 's/^[^A-Z]*//' | sort -u | head -20
  grep -E "recorded an issue" "$LOG/test.log" | sed 's/^[^A-Za-z]*//' | cut -c1-300 | sort -u | head -40
fi
echo KEVIN-DONE
