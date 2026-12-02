#!/bin/bash
# Sign a Studio-built unsigned archive on the Mac with the previous shipped archive's entitlements, so -exportArchive keeps
# push (aps-environment) and the shared app group. Usage: mac-sign-archive.sh <previous.xcarchive> <new.xcarchive>
set -e
OLD="${1:?previous archive}/Products/Applications/Heeler.app"; NEW="${2:?new archive}/Products/Applications/Heeler.app"
ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)
[ -n "$ID" ] || { echo "no Apple Development identity"; exit 1; }
E=$(mktemp -d)
codesign -d --entitlements - --xml "$OLD" > "$E/Heeler.plist" 2>/dev/null
for n in HeelerNotificationService HeelerWidgets; do codesign -d --entitlements - --xml "$OLD/PlugIns/$n.appex" > "$E/$n.plist" 2>/dev/null; done
for f in "$NEW"/Frameworks/*; do [ -e "$f" ] && codesign -f -s "$ID" --timestamp=none "$f"; done
for n in HeelerNotificationService HeelerWidgets; do
  for f in "$NEW/PlugIns/$n.appex"/Frameworks/*; do [ -e "$f" ] && codesign -f -s "$ID" --timestamp=none "$f"; done
  codesign -f -s "$ID" --timestamp=none --entitlements "$E/$n.plist" "$NEW/PlugIns/$n.appex"
done
codesign -f -s "$ID" --timestamp=none --entitlements "$E/Heeler.plist" "$NEW"
codesign --verify --deep --strict "$NEW" && echo SIGN_OK
rm -rf "$E"
