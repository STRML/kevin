#!/bin/bash
# Build the HeelerLiveTests bundle for the Mac to run with test-without-building. Prints KEVIN-DONE.
# Runs on the remote macOS build host (${KEVIN_BUILD_HOST:-build-host} with the iOS simulator runtime). The tree lives at the same absolute path as on the Mac,
# because SwiftPM's artifact cache records absolute paths. Queue it through the cluster queue as a borrow of that build host.
cd "${KEVIN_TREE:?}" || { echo KEVIN-NO-TREE; echo KEVIN-DONE; exit 2; }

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
LOG="$HOME/build/kevin-logs"; mkdir -p "$LOG"; S=$(date +%s)
xcodebuild build-for-testing -project Heeler.xcodeproj -scheme HeelerLiveTests -destination "platform=iOS Simulator,id=$KEVIN_SIM_ID" ARCHS=arm64 -derivedDataPath "$HOME/build/kevin-live-dd" -clonedSourcePackagesDirPath .ci/source-packages GCC_GENERATE_DEBUGGING_SYMBOLS=NO COMPILER_INDEX_STORE_ENABLE=NO > "$LOG/livebuild.log" 2>&1
echo "LIVEBUILD_EXIT $? in $(( $(date +%s)-S )) s"; grep -E "\.swift:[0-9]+:[0-9]+: error|BUILD (SUCC|FAIL)" "$LOG/livebuild.log" | sort -u | head
echo KEVIN-DONE
