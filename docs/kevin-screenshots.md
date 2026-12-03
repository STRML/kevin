# Kevin screenshot capture

Dark-mode screenshots for `README.md` live under `docs/screenshots/` and are captured on Build Host 3 from `HeelerLayoutUITests` (`DemoScreenshotMode`), plus an optional unfolded iPhone Duo inner-panel capture. Do not run `xcodebuild` or `simctl` on a laptop worktree.

## Curated shots

| File | Source scene (`studio-shots.py`) | Device & posture | What it shows |
| --- | --- | --- | --- |
| `docs/screenshots/duo-cover-agents.png` | `agents-iphone-duo-outer-portrait.png` | iPhone Duo cover (`1398x2034`, `466x678` pt) | Compact 3-line Agents list sorted by recency |
| `docs/screenshots/duo-cover-chat.png` | `chat-question-iphone-duo-outer-portrait.png` | iPhone Duo cover (`1398x2034`) | Native Chat timeline, question card, and composer |
| `docs/screenshots/duo-cover-swarms-hive.png` | `swarms-hive-iphone-duo-outer-portrait.png` | iPhone Duo cover (`1398x2034`) | Swarms native hexagon hive view |
| `docs/screenshots/duo-cover-swarms-board.png` | `swarms-iphone-duo-outer-portrait.png` | iPhone Duo cover (`1398x2034`) | Swarms live Board terminal and board quick keys |
| `docs/screenshots/duo-cover-terminal-keys.png` | `terminal-keys-iphone-duo-outer-portrait.png` | iPhone Duo cover (`1398x2034`) | Agent Terminal with tools keyboard and switcher |
| `docs/screenshots/wide-split-agents.png` | `agents-ipad-landscape.png` | iPad landscape | Split-view Agent Console + Chat/Terminal |
| `docs/screenshots/duo-inner-wide.png` | Manual `--display=primary-1` or device shot | iPhone Duo unfolded (`2853x2007`) | Inner display split-view layout |

## Capture on Build Host 3

1. Sync the worktree to the same absolute path on Build Host 3 (`scripts/kevin-studio/README.md`).
2. Run the automated capture and extraction inside the Build Host 3 borrow:

```sh
KEVIN_TREE=/path/to/Heeler KEVIN_SIM_ID=<build-host-3-sim-udid> \
  bash scripts/kevin-studio/capture-readme-screenshots.sh
```

If `studio-batch.sh` or `studio-shots.py` already ran for the commit, pass `KEVIN_SHOTS_DIR` to copy and validate without rebuilding:

```sh
KEVIN_SHOTS_DIR="$HOME/build/kevin-shots/<head>" \
  bash scripts/kevin-studio/capture-readme-screenshots.sh
```

`studio-shots.py` forces dark appearance (`xcrun simctl ui <udid> appearance dark`), asserts Duo cover captures are `1398x2034` portrait, and rejects blank PNGs.

## Unfolded Duo inner display (`duo-inner-wide.png`)

Headless simulators render the inner panel black until a Device Hub window attaches and switches posture (`docs/agents/store-screenshots.md`):

1. Open Device Hub (**File > New Window**) for the booted `iPhone-Duo` simulator and toggle the unfolded posture in its bottom toolbar.
2. Capture the inner panel:

```sh
xcrun simctl io "$DUO_UDID" screenshot --display=primary-1 /tmp/duo-inner-wide.png
```

3. Install and validate it:

```sh
KEVIN_SHOTS_DIR="$HOME/build/kevin-shots/<head>" KEVIN_DUO_INNER_PNG=/tmp/duo-inner-wide.png \
  bash scripts/kevin-studio/capture-readme-screenshots.sh
```

## Live `cmux` + `agy` + `swarm` device checklist

`DemoScreenshotMode` exercises local fixtures without SSH. When capturing live Mac sessions from a physical iPhone Duo for release notes or the README:

- Connect to a Mac running `cmux` and Host Helper `0.5.24+` (or `0.5.25` with `kevind`) with `agy`, Claude Code, Codex, and `omp` panes active across at least two workspaces.
- Capture **Agents** on the Duo cover (`466x678` pt) showing **Needs attention**, **Working**, git diff totals, and recency timestamps.
- Capture **Chat** on an `agy` or Claude Code pane with inline code, tool calls, and the bottom-anchored switcher above the keyboard.
- Capture **Swarms** showing a live room in both **Hive** and **Board** modes with the swarm quick-key bar.
- Capture **Terminal** with a `https://` link in viewport and the quick-key strip visible.
- Capture the unfolded Duo inner display in landscape with the split Agents sidebar beside Chat or Terminal.

Verify the exported PNGs after committing or copying them back:

```sh
bash scripts/kevin-studio/capture-readme-screenshots.sh --check
```
