#!/bin/bash
# Build an unsigned Release archive of Kevin (iOS 27.2 refuses ad-hoc device signing). Prints KEVIN-DONE.
# Runs on the remote macOS build host (${KEVIN_BUILD_HOST:-build-host} with the iOS simulator runtime). The tree lives at the same absolute path as on the Mac,
# because SwiftPM's artifact cache records absolute paths. Queue it through the cluster queue as a borrow of that build host.
cd "${KEVIN_TREE:?}" || { echo KEVIN-NO-TREE; echo KEVIN-DONE; exit 2; }
N=${KEVIN_BUILD:?set KEVIN_BUILD to the build number}; LOG="$HOME/build/kevin-logs"; mkdir -p "$LOG"; cat .kevin-head 2>/dev/null
S=$(date +%s); rm -rf "$HOME/build/Kevin-$N.xcarchive"
xcodebuild archive -project Heeler.xcodeproj -scheme Heeler -configuration Release -destination 'generic/platform=iOS' -archivePath "$HOME/build/Kevin-$N.xcarchive" -derivedDataPath "$HOME/build/kevin-rel-dd" -clonedSourcePackagesDirPath .ci/source-packages CURRENT_PROJECT_VERSION=$N COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO > "$LOG/archive.log" 2>&1
echo "ARCHIVE_EXIT $? in $(( $(date +%s)-S )) s"; grep -E "error:|ARCHIVE (SUCC|FAIL)" "$LOG/archive.log" | sort -u | cut -c1-300 | head -20
echo KEVIN-DONE
