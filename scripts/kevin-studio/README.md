# Building Kevin on a remote Mac build host

Use these scripts to build and test Kevin on a dedicated build host (`build-host`) instead of the laptop. The build host compiles the app and runs the simulator suite. The Mac runs only the prebuilt live tests and the signing steps.

```
Mac: rsync the tree to the same absolute path on $KEVIN_BUILD_HOST
Build queue: borrow $KEVIN_BUILD_HOST (this drains the simulator queue for the run)
  studio-test.sh        build for testing, then the app suite (25-minute watchdog)
  studio-live-build.sh  HeelerLiveTests bundle; the Mac runs it with test-without-building -xctestrun
  studio-archive.sh     unsigned Release archive; copy it to the Mac
Mac: mac-sign-archive.sh <tree> <new archive>, then xcodebuild -exportArchive
Mac: compare each bundle's entitlements with the previous IPA before you upload
```

The tree must sit at the same absolute path on both machines, because SwiftPM's artifact cache records absolute paths.

## Queue a run

From your cluster tooling checkout, run `cluster/queue-add <name> <job file>` with a job file like this one:

```
BOX="${KEVIN_BUILD_HOST:-build-host}"
DONE_RE='KEVIN-DONE'
bash ~/cluster/cluster-job.sh borrow "$BOX" --both-down -- env KEVIN_TREE=<tree> KEVIN_SIM_ID=<udid> KEVIN_BUILD=<n> bash <tree>/scripts/kevin-studio/studio-test.sh
```

Set `KEVIN_SIM_ID` to the simulator's UDID rather than its name: the build host can have multiple iOS 27.2 runtimes, so the name `iPhone 17` is ambiguous.

## Offline layout check before an upload

From the synced tree inside the build-host borrow, run `python3 scripts/kevin-studio/studio-shots.py` with the same `KEVIN_TREE` and `KEVIN_SIM_ID` as the app suite. The simulator ID selects the installed runtime. The command builds the Debug UI-test scheme once and runs four disposable devices concurrently. For iPhone Duo it powers on the outer display and checks each PNG against 1398 × 2034 pixels in portrait or 2034 × 1398 in landscape. Blank display captures fail the run. Each uses an in-memory demo transport.

Copy the folder printed after `KEVIN-SHOTS` to the Mac and open `index.html`. To choose that folder in advance, set `KEVIN_SHOTS_OUT` to an empty or new directory. The sheet expects 88 PNGs (11 scenes, four devices, both orientations). The Swarms scenes show the room picker, the opened heeler-cmux native hive and its terminal board. A failed test or missing capture exits nonzero. The folder includes one XCTest result and log per device. `SHOTS_EXIT` reports elapsed seconds, and `KEVIN-DONE` signals the end of the job.

The UI tests read the accessibility frames from the real app. Inside each simulator, the Studio runner relays the center points to the app’s UIKit window hit test and collects its PNGs. Each independent app control is checked against the screen, other controls and the system keyboard. Controls inside Apple’s keyboard belong to a separate process. The native-keyboard case taps a letter and checks the Composer draft, and physical center taps also check the switcher selection and the header’s More menu.

## One-time setup on the build host (done 2026-12-01)

1. Run `sudo xcodebuild -runFirstLaunch`. CoreSimulator was older than Xcode 27.2 expects.
2. Run `xcodebuild -downloadPlatform iOS` to install the iOS 27.2 runtime. The 27.0 image stopped loading after step 1.

## Traps

- iOS 27.2 refuses ad hoc signing for device builds. An unsigned archive exported as is loses `aps-environment` and the shared app group, so always run `mac-sign-archive.sh` before export.
- `mac-sign-archive.sh` signs each bundle from its source file, `Sources/<executable>/<executable>.entitlements`, so a capability a change adds reaches the build. A bundle without that file stops the script. A new key in the entitlements comparison is then expected; a missing key is a failure.
- A test wait without a deadline hangs the suite and keeps group A borrowed. The watchdog in `studio-test.sh` stops the run after 25 minutes.
- Run remote `xcodebuild` builds, tests, and archives at `nice -n 20` on the build host so compilation does not perturb other workloads.
- `cmux` `TerminalSizingEngine.counts()` defers handheld participants under `priority` mode unless `terminal.size_counts.set(counts: True)` is also set for `mobile:<participant>` (and cleared on restore).
- On iOS 26+, `UIWindow(windowScene:)` pins `window.bounds` to the scene and ignores direct `window.frame` assignments; window-resize and rotation tests must drive `scene.requestGeometryUpdate`.
