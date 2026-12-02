#!/bin/bash
# kcheck-remote.sh <short>: runs on a Studio under compile-check.sh. Under the box's kcheck lock it moves the inbox for
# <short> into the shared check tree (checksum copy, so unchanged files keep their timestamps) and compiles it through
# Latch as batch work beside the live server. Prints KCHECK-EXIT and the compiler errors.
short=${1:?short sha}
K=~/build/kcheck; T=$K/tree; L=$K/$short.log
S=$(date +%s)
build() {
  rsync -rlc --delete --exclude .ci "$K/in-$short/" "$T/" && rm -rf "$K/in-$short" && cd "$T" || return 5
  ~/.local/bin/latch schedule --mode batch --cpu 8 --memory-mib 24576 --name "kcheck-$short" --timeout 1800 -- \
    /usr/bin/nice -n 10 xcodebuild build-for-testing -project Heeler.xcodeproj -scheme Heeler \
    -destination 'generic/platform=iOS Simulator' -jobs 8 -derivedDataPath "$K/dd" \
    -clonedSourcePackagesDirPath ~/build/kevin-spm ARCHS=arm64 ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO
}
if [ "${KCHECK_LOCKED:-}" = 1 ]; then build > "$L" 2>&1; exit $?; fi
KCHECK_LOCKED=1 /usr/bin/lockf -k "$K/lock" /bin/bash "$0" "$short"
rc=$?
echo "KCHECK-EXIT $rc in $(( $(date +%s)-S )) s"
grep -E "\.swift:[0-9]+:[0-9]+: error|error: |BUILD (SUCC|FAIL)|TEST BUILD (SUCC|FAIL)" "$L" | sed -E "s#.*/kcheck/tree/##" | sort -u | head -30
