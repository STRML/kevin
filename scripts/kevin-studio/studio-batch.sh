#!/bin/bash
# studio-batch.sh: the app suite, then the screenshot matrix, in one build-host-1 borrow. Prints KEVIN-DONE once at the end.
cd "${KEVIN_TREE:?}" || { echo KEVIN-NO-TREE; echo KEVIN-DONE; exit 2; }
H=$(cat .kevin-head 2>/dev/null || echo head)
bash scripts/kevin-studio/studio-test.sh | grep -v '^KEVIN-DONE
SIM=$(xcrun simctl list devices available | sed -n 's/^ *Kevin iPhone 17 (\([0-9A-F-]*\)).*/\1/p' | head -1)
OUT="$HOME/build/kevin-shots/$H"; rm -rf "$OUT"; mkdir -p "$OUT"
KEVIN_SIM_ID="$SIM" KEVIN_SHOTS_OUT="$OUT" timeout 1200 python3 scripts/kevin-studio/studio-shots.py 2>&1 | tail -40
echo "SHOTS_DIR $OUT"
echo KEVIN-DONE
 | tee "$HOME/build/kevin-logs/batch-suite.txt"
grep -q "TEST BUILD SUCCEEDED" "$HOME/build/kevin-logs/batch-suite.txt" || { echo "BUILD_FAILED_SKIP shots"; echo KEVIN-DONE; exit 0; }
SIM=$(xcrun simctl list devices available | sed -n 's/^ *Kevin iPhone 17 (\([0-9A-F-]*\)).*/\1/p' | head -1)
OUT="$HOME/build/kevin-shots/$H"; rm -rf "$OUT"; mkdir -p "$OUT"
KEVIN_SIM_ID="$SIM" KEVIN_SHOTS_OUT="$OUT" timeout 1200 python3 scripts/kevin-studio/studio-shots.py 2>&1 | tail -40
echo "SHOTS_DIR $OUT"
echo KEVIN-DONE
