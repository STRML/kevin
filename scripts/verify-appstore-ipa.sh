#!/usr/bin/env bash
# Verifies that an App Store .app or .ipa contains zero CoreLocation linkage,
# zero NSLocation* usage keys, and no `location` entry in UIBackgroundModes
# across the main app, embedded extensions, Watch app, and Watch extensions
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

check_bundle() {
  local bundle="$1"
  local plist="$bundle/Info.plist"
  if [[ ! -f "$plist" ]]; then
    echo "FAIL: missing Info.plist in $bundle" >&2
    exit 1
  fi
  local exec_name
  exec_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")"
  local bin="$bundle/$exec_name"
  if [[ ! -f "$bin" ]]; then
    echo "FAIL: missing executable $exec_name in $bundle" >&2
    exit 1
  fi

  # 1. No `location` in UIBackgroundModes
  if /usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' "$plist" 2>/dev/null | grep -Eq '^\s*location\s*$'; then
    echo "FAIL: $bundle/Info.plist still declares UIBackgroundModes=location" >&2
    exit 1
  fi

  # 2. No NSLocation* usage description keys
  if plutil -p "$plist" | grep -q 'NSLocation'; then
    echo "FAIL: $bundle/Info.plist still contains NSLocation* keys" >&2
    exit 1
  fi

  # 3. No CoreLocation.framework linkage or CLLocationManager symbols in the Mach-O binary
  if otool -L "$bin" | grep -q 'CoreLocation\.framework'; then
    echo "FAIL: $bundle ($exec_name) still links CoreLocation.framework" >&2
    exit 1
  fi
  if nm -u "$bin" 2>/dev/null | grep -Eq 'CLLocationManager|startUpdatingLocation|requestAlwaysAuthorization|allowsBackgroundLocationUpdates'; then
    echo "FAIL: $bundle ($exec_name) still references CLLocationManager symbols" >&2
    exit 1
  fi
}

shopt -s nullglob
BUNDLES=("$APP_PATH")
for ext in "$APP_PATH"/PlugIns/*.appex; do
  [[ -d "$ext" ]] && BUNDLES+=("$ext")
done
for watch_app in "$APP_PATH"/Watch/*.app; do
  [[ -d "$watch_app" ]] || continue
  BUNDLES+=("$watch_app")
  for watch_ext in "$watch_app"/PlugIns/*.appex; do
    [[ -d "$watch_ext" ]] && BUNDLES+=("$watch_ext")
  done
done

for bundle in "${BUNDLES[@]}"; do
  check_bundle "$bundle"
done

echo "PASS: App Store purity check clean for $APP_PATH (${#BUNDLES[@]} bundle(s): no location background mode, no NSLocation keys, no CoreLocation linkage)"
