#!/usr/bin/env bash
# Verifies that an App Store .app or .ipa contains zero CoreLocation linkage,
# zero NSLocation* usage keys, and no `location` entry in UIBackgroundModes
# (App Store Review Guideline 2.5.4).
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <path-to-Kevin.app-or-Kevin.ipa>" >&2
  exit 2
fi

TARGET="$1"
TMPDIR_CLEANUP=""
cleanup() {
  if [[ -n "$TMPDIR_CLEANUP" && -d "$TMPDIR_CLEANUP" ]]; then
    rm -rf "$TMPDIR_CLEANUP"
  fi
}
trap cleanup EXIT

if [[ "$TARGET" == *.ipa ]]; then
  TMPDIR_CLEANUP="$(mktemp -d)"
  unzip -q "$TARGET" -d "$TMPDIR_CLEANUP"
  APP_PATH="$(find "$TMPDIR_CLEANUP/Payload" -maxdepth 1 -name '*.app' | head -n 1)"
else
  APP_PATH="$TARGET"
fi

if [[ -z "${APP_PATH:-}" || ! -d "$APP_PATH" ]]; then
  echo "FAIL: could not locate .app bundle in $TARGET" >&2
  exit 1
fi

PLIST="$APP_PATH/Info.plist"
EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")"
BIN="$APP_PATH/$EXEC_NAME"

# 1. No `location` in UIBackgroundModes
if /usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' "$PLIST" 2>/dev/null | grep -Eq '^\s*location\s*$'; then
  echo "FAIL: Info.plist still declares UIBackgroundModes=location" >&2
  exit 1
fi

# 2. No NSLocation* usage description keys
if plutil -p "$PLIST" | grep -q 'NSLocation'; then
  echo "FAIL: Info.plist still contains NSLocation* keys" >&2
  exit 1
fi

# 3. No CoreLocation.framework linkage or CLLocationManager symbols in the main Mach-O binary
if otool -L "$BIN" | grep -q 'CoreLocation\.framework'; then
  echo "FAIL: $EXEC_NAME still links CoreLocation.framework" >&2
  exit 1
fi
if nm -u "$BIN" 2>/dev/null | grep -Eq 'CLLocationManager|startUpdatingLocation|requestAlwaysAuthorization|allowsBackgroundLocationUpdates'; then
  echo "FAIL: $EXEC_NAME still references CLLocationManager symbols" >&2
  exit 1
fi

echo "PASS: App Store purity check clean for $APP_PATH (no location background mode, no NSLocation keys, no CoreLocation linkage)"
