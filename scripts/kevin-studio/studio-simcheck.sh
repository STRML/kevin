#!/bin/bash
# studio-simcheck.sh: before a Kevin test run, make sure this Studio's simulator stack matches its Xcode.
# Heals the two failures seen on 2026-12-01: CoreSimulator older than Xcode (runFirstLaunch) and a missing or
# unloaded iOS runtime for the current SDK (restart CoreSimulatorService, then downloadPlatform iOS).
sdk=$(xcodebuild -showsdks 2>/dev/null | sed -n 's/.*-sdk iphonesimulator\([0-9.]*\).*/\1/p' | head -1)
rt_ok() { xcrun simctl list runtimes 2>/dev/null | grep -q "iOS $sdk"; }
if xcodebuild -list -project /dev/null 2>&1 | grep -q "CoreSimulator is out of date"; then
  echo "SIMCHECK CoreSimulator out of date: runFirstLaunch"; sudo -n xcodebuild -runFirstLaunch >/dev/null 2>&1
fi
if ! rt_ok; then
  echo "SIMCHECK no iOS $sdk runtime listed: restarting CoreSimulatorService"
  killall -9 com.apple.CoreSimulator.CoreSimulatorService 2>/dev/null; sleep 5
fi
if ! rt_ok; then
  echo "SIMCHECK downloading the iOS $sdk runtime"; xcodebuild -downloadPlatform iOS >/dev/null 2>&1
  killall -9 com.apple.CoreSimulator.CoreSimulatorService 2>/dev/null; sleep 5
fi
rt_ok && echo "SIMCHECK OK iOS $sdk" || echo "SIMCHECK FAIL iOS $sdk runtime unavailable"