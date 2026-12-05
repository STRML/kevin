#!/bin/bash
# Capture curated dark-mode README screenshots on Build Host 3 into docs/screenshots/.
# Runs scripts/kevin-studio/studio-shots.py (HeelerLayoutUITests + DemoScreenshotMode)
# unless KEVIN_SHOTS_DIR points to an existing studio-shots output directory.
#
# Do NOT run on a laptop without Xcode/CoreSimulator; queue on Build Host 3 or pass
# KEVIN_SHOTS_DIR=<path> / --check.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_TREE="$(cd "$SCRIPT_DIR/../.." && pwd)"
TREE="${KEVIN_TREE:-$DEFAULT_TREE}"
OUT_DIR="${KEVIN_README_SHOTS_OUT:-$TREE/docs/screenshots}"
SHOTS_DIR="${KEVIN_SHOTS_DIR:-}"
DUO_INNER_PNG="${KEVIN_DUO_INNER_PNG:-}"

usage() {
  cat <<'EOF'
Usage: capture-readme-screenshots.sh [--check] [--help]

Environment variables:
  KEVIN_TREE              Worktree root (default: repo root of this script)
  KEVIN_SIM_ID            Simulator UDID on Build Host 3 (required unless KEVIN_SHOTS_DIR or --check)
  KEVIN_SHOTS_DIR         Reuse an existing studio-shots.py output folder instead of rebuilding
  KEVIN_DUO_INNER_PNG     Optional unfolded Duo inner PNG (--display=primary-1) to install as duo-inner-wide.png
  KEVIN_README_SHOTS_OUT  Destination directory (default: <KEVIN_TREE>/docs/screenshots)

Options:
  --check                 Validate PNGs already in docs/screenshots/ without booting simulators
  --help                  Show this message
EOF
}

CHECK_ONLY=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      CHECK_ONLY=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

validate_pngs() {
  python3 - "$1" <<'PY'
import struct
import sys
import zlib
from pathlib import Path

root = Path(sys.argv[1])
if not root.is_dir():
    print(f"Missing screenshot directory: {root}", file=sys.stderr)
    sys.exit(1)

pngs = sorted(root.glob("*.png"))
if not pngs:
    print(f"No PNG files found in {root}", file=sys.stderr)
    sys.exit(1)

def parse_png(path: Path):
    data = path.read_bytes()
    if len(data) < 33 or data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path.name}: invalid PNG signature")
    pos = 8
    width = height = bit_depth = color_type = None
    idat_chunks = []
    while pos + 8 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos:pos + 8])
        pos += 8
        if pos + length + 4 > len(data):
            raise ValueError(f"{path.name}: truncated chunk {ctype!r}")
        payload = data[pos:pos + length]
        pos += length + 4  # skip CRC
        if ctype == b"IHDR":
            width, height, bit_depth, color_type, _, _, _ = struct.unpack(">IIBBBBB", payload)
        elif ctype == b"IDAT":
            idat_chunks.append(payload)
        elif ctype == b"IEND":
            break
    if not width or not height:
        raise ValueError(f"{path.name}: missing IHDR dimensions")
    raw = zlib.decompress(b"".join(idat_chunks))
    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(color_type, 4)
    stride = 1 + ((width * channels * bit_depth + 7) // 8)
    # Check a sparse sample of pixel bytes across scanlines to reject solid-black captures.
    non_zero = False
    step_y = max(1, height // 32)
    for y in range(0, height, step_y):
        row_start = y * stride + 1
        row_end = min(len(raw), row_start + stride - 1)
        row = raw[row_start:row_end]
        if any(b > 8 for b in row[::max(1, len(row) // 64)]):
            non_zero = True
            break
    if not non_zero:
        raise ValueError(f"{path.name}: appears blank or solid black ({width}x{height})")
    return width, height

for png in pngs:
    w, h = parse_png(png)
    print(f"OK {png.name}: {w}x{h} ({png.stat().st_size // 1024} KiB)")
PY
}

if [ "$CHECK_ONLY" -eq 1 ]; then
  validate_pngs "$OUT_DIR"
  exit 0
fi

cd "$TREE"

if [ -z "$SHOTS_DIR" ]; then
  if ! command -v xcrun >/dev/null 2>&1; then
    echo "xcrun is not available; run on Build Host 3 or pass KEVIN_SHOTS_DIR." >&2
    exit 2
  fi
  if [ -z "${KEVIN_SIM_ID:-}" ]; then
    echo "KEVIN_SIM_ID is required when running studio-shots.py (see scripts/kevin-studio/README.md)." >&2
    exit 2
  fi
  SHOTS_DIR="$HOME/build/kevin-shots/readme-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$(dirname "$SHOTS_DIR")"
  KEVIN_TREE="$TREE" KEVIN_SIM_ID="$KEVIN_SIM_ID" KEVIN_SHOTS_OUT="$SHOTS_DIR" \
    timeout 1200 python3 "$TREE/scripts/kevin-studio/studio-shots.py"
fi

if [ ! -d "$SHOTS_DIR" ]; then
  echo "Shot directory does not exist: $SHOTS_DIR" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"

# Map Build Host 3 layout-matrix captures to README image slots.
copy_shot() {
  local src_name="$1"
  local dst_name="$2"
  local src="$SHOTS_DIR/$src_name"
  local dst="$OUT_DIR/$dst_name"
  if [ ! -f "$src" ]; then
    echo "Missing expected capture: $src" >&2
    exit 1
  fi
  cp -f "$src" "$dst"
}

copy_shot "agents-iphone-duo-outer-portrait.png" "duo-cover-agents.png"
copy_shot "queue-iphone-duo-outer-portrait.png" "duo-cover-queue.png"
copy_shot "chat-question-iphone-duo-outer-portrait.png" "duo-cover-chat.png"
copy_shot "swarms-picker-iphone-duo-outer-portrait.png" "swarms-rooms.png"
copy_shot "terminal-keys-iphone-duo-outer-portrait.png" "duo-cover-terminal-keys.png"
copy_shot "chat-heads-up-ipad-landscape.png" "wide-split-chat.png"
copy_shot "chat-question-ipad-landscape.png" "wide-split-chat-question.png"
copy_shot "terminal-keys-ipad-landscape.png" "wide-split-terminal.png"

if [ -n "$DUO_INNER_PNG" ]; then
  if [ ! -f "$DUO_INNER_PNG" ]; then
    echo "KEVIN_DUO_INNER_PNG not found: $DUO_INNER_PNG" >&2
    exit 1
  fi
  cp -f "$DUO_INNER_PNG" "$OUT_DIR/duo-inner-wide.png"
else
  echo "Note: duo-inner-wide.png skipped (pass KEVIN_DUO_INNER_PNG from an unfolded Duo --display=primary-1 capture to include it)."
fi

validate_pngs "$OUT_DIR"
echo "README screenshots written to $OUT_DIR"
