#!/bin/bash
# Sign a Studio-built unsigned archive on the Mac with the entitlements in the source tree, so -exportArchive keeps every
# capability (push, the shared app group, anything a change adds). Usage: mac-sign-archive.sh <tree> <archive>
# Each bundle signs with Sources/<executable>/<executable>.entitlements plus the keys Xcode adds when it signs:
# application-identifier, com.apple.developer.team-identifier and get-task-allow. A bundle without that file stops the run.
set -e
TREE="${1:?tree}"; APP="${2:?archive}/Products/Applications/Kevin.app"
TEAM=$(sed -n 's/.*DEVELOPMENT_TEAM: *\([A-Z0-9]*\).*/\1/p' "$TREE/project.yml" | head -1)
[ -n "$TEAM" ] || { echo "no DEVELOPMENT_TEAM in project.yml"; exit 1; }
ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)
[ -n "$ID" ] || { echo "no Apple Development identity"; exit 1; }
E=$(mktemp -d); trap 'rm -rf "$E"' EXIT
put() { /usr/libexec/PlistBuddy -c "Delete :$2" "$1" >/dev/null 2>&1 || true; /usr/libexec/PlistBuddy -c "Add :$2 $3 $4" "$1" >/dev/null; }
entitlements() {
  local bundle=$1 exe bid src
  exe=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$bundle/Info.plist")
  bid=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$bundle/Info.plist")
  src="$TREE/Sources/$exe/$exe.entitlements"
  if [ ! -f "$src" ]; then
    case "$exe" in
      Kevin) src="$TREE/Sources/Heeler/Heeler.entitlements" ;;
      KevinWatch) src="$TREE/Sources/HeelerWatch/HeelerWatch.entitlements" ;;
      KevinWatchWidgets) src="$TREE/Sources/HeelerWatchWidgets/HeelerWatchWidgets.entitlements" ;;
    esac
  fi
  [ -f "$src" ] || { echo "MISSING entitlements for $exe: $src" >&2; exit 1; }
  cp "$src" "$E/$exe.plist"
  put "$E/$exe.plist" application-identifier string "$TEAM.$bid"
  put "$E/$exe.plist" com.apple.developer.team-identifier string "$TEAM"
  put "$E/$exe.plist" get-task-allow bool true
  echo "$E/$exe.plist"
}
sign_frameworks() { for f in "$1"/Frameworks/*; do [ -e "$f" ] && codesign -f -s "$ID" --timestamp=none "$f"; done; return 0; }
sign_frameworks "$APP"
for x in "$APP"/PlugIns/*.appex; do
  [ -e "$x" ] || continue
  ent=$(entitlements "$x"); sign_frameworks "$x"
  codesign -f -s "$ID" --timestamp=none --entitlements "$ent" "$x"
done
for w in "$APP"/Watch/*.app; do
  [ -e "$w" ] || continue
  sign_frameworks "$w"
  for wx in "$w"/PlugIns/*.appex; do
    [ -e "$wx" ] || continue
    ent=$(entitlements "$wx"); sign_frameworks "$wx"
    codesign -f -s "$ID" --timestamp=none --entitlements "$ent" "$wx"
  done
  codesign -f -s "$ID" --timestamp=none --entitlements "$(entitlements "$w")" "$w"
done
codesign -f -s "$ID" --timestamp=none --entitlements "$(entitlements "$APP")" "$APP"
codesign --verify --deep --strict "$APP" && echo SIGN_OK
