#!/usr/bin/env python3
"""Run Kevin's offline layout matrix inside the remote build job."""
import concurrent.futures
import html
import json
import os
from pathlib import Path
import shutil
import shlex
import signal
import subprocess
import sys
import time
import uuid

SCENES = ("agents", "queue", "terminal-down", "terminal-native", "terminal-keys", "switcher",
          "chat-heads-up", "chat-question", "swarms-picker", "swarms-hive", "swarms-board", "swarms", "settings-keys")
DUO_OUTER = "iphone-duo-outer"
DEVICES = {"iphone-17": "iPhone-17", "iphone-17-pro-max": "iPhone-17-Pro-Max",
           DUO_OUTER: "iPhone-Duo", "ipad": "iPad-A16"}
ORIENTATIONS = ("portrait", "landscape")
APP = "com.samuelreed.kevin"
RUNNER = APP + ".layout-tests.xctrunner"


def command(*args, timeout=20):
    try:
        return subprocess.check_output(args, text=True, timeout=timeout, stderr=subprocess.STDOUT).strip()
    except subprocess.CalledProcessError as error:
        raise RuntimeError(f"{shlex.join(args)} exited {error.returncode}: {(error.output or '').strip()}") from error


def sim(*args, timeout=20):
    return command("xcrun", "simctl", *args, timeout=timeout)


def atomic_copy(source, destination):
    temporary = destination.with_suffix(".partial")
    shutil.copyfile(source, temporary)
    temporary.replace(destination)


class LayoutRelay:
    """Forward layout requests/replies for one simulator and collect its completed PNGs."""

    def __init__(self, device, label, dest):
        self.device = device
        self.label = label
        self.dest = dest
        self.copied = set()
        self.invalid = {}
        self.documents = {}
        self.stamps = {}
        self.retry_at = 0
        self.timeouts = {}

    def locate(self, bundle, deadline):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"{self.label}: deadline locating {bundle}")
        try:
            container = sim("get_app_container", self.device, bundle, "data", timeout=min(30, remaining))
        except subprocess.TimeoutExpired as error:
            attempt = self.timeouts.get(bundle, 0) + 1
            self.timeouts[bundle] = attempt
            reason = f"{self.label}: {shlex.join(error.cmd)} timed out after {error.timeout:g}s (attempt {attempt}/3)"
            if attempt >= 3:
                raise RuntimeError(reason) from error
            print(f"SHOTS_RETRY {reason}", flush=True)
            return None
        except RuntimeError:
            return None  # XCTest may still be installing this bundle.
        documents = Path(container) / "Documents"
        return documents if documents.is_dir() else None

    def step(self, deadline):
        if len(self.documents) != 2:
            if time.monotonic() < self.retry_at:
                return
            self.retry_at = time.monotonic() + 0.5
            missing = [bundle for bundle in (RUNNER, APP) if bundle not in self.documents]
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(missing)) as lookups:
                futures = {bundle: lookups.submit(self.locate, bundle, deadline) for bundle in missing}
                for bundle, future in futures.items():
                    if documents := future.result():
                        self.documents[bundle] = documents
            if len(self.documents) != 2:
                return
            (self.documents[RUNNER] / "layout-relay-ready").touch()
        for path in self.documents[RUNNER].glob("layout--*--*.*"):
            if path.suffix not in (".png", ".txt") or path.name in self.copied:
                continue
            _, scene, orientation = path.stem.split("--")
            if scene not in SCENES or orientation not in ORIENTATIONS:
                raise ValueError(f"unknown layout attachment: {path.name}")
            if path.suffix == ".png":
                try:
                    validate_png(path, orientation, self.label)
                except ValueError as error:
                    self.invalid[path.name] = str(error)
                    continue  # Keep forwarding scene requests and collecting the other captures.
                self.invalid.pop(path.name, None)
            atomic_copy(path, self.dest / f"{scene}-{self.label}-{orientation}{path.suffix}")
            self.copied.add(path.name)
        for name, source, dest in (("layout-request.json", RUNNER, APP), ("layout-response.json", APP, RUNNER)):
            path = self.documents[source] / name
            try:
                stat = path.stat()
            except FileNotFoundError:
                continue
            stamp = (stat.st_ino, stat.st_mtime_ns)
            if self.stamps.get(name) != stamp:
                atomic_copy(path, self.documents[dest] / name)
                self.stamps[name] = stamp


def run_logged(args, logfile, deadline, relay=None):
    with logfile.open("w") as stream:
        process = subprocess.Popen(args, stdout=stream, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            while process.poll() is None:
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"deadline reached, see {logfile}")
                if relay:
                    relay.step(deadline)
                time.sleep(0.1)
            if relay:
                relay.step(deadline)
            return process.returncode
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=3)


def validate_png(path, orientation, device):
    with path.open("rb") as stream:
        header = stream.read(24)
    if len(header) != 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise ValueError(f"invalid screenshot: {path.name}")
    width = int.from_bytes(header[16:20], "big")
    height = int.from_bytes(header[20:24], "big")
    if not (width and height) or (width < height) != (orientation == "portrait"):
        raise ValueError(f"wrong orientation: {path.name} {width}x{height}")
    if device == DUO_OUTER:
        expected = (1398, 2034) if orientation == "portrait" else (2034, 1398)
        if (width, height) != expected:
            raise ValueError(f"{path.name}: expected Duo outer {expected[0]}x{expected[1]}, got {width}x{height}")


def index(dest, failures):
    rows = ['<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">',
            '<title>Kevin layout matrix</title><style>body{font:16px system-ui;margin:2rem;color-scheme:dark;background:#191919;color:#fafafa}',
            'section{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:.8rem}figure{margin:0}',
            'img{max-width:100%;height:300px;object-fit:contain}figcaption{margin-top:4px}pre{white-space:pre-wrap}</style>',
            '<h1>Kevin layout matrix</h1>']
    missing = []
    for scene in SCENES:
        rows.append(f"<h2>{scene}</h2><section>")
        for device in DEVICES:
            for orientation in ORIENTATIONS:
                name = f"{scene}-{device}-{orientation}.png"
                if (dest / name).is_file():
                    preview = f'<a href="{name}"><img loading="lazy" alt="{name}" src="{name}"></a>'
                else:
                    missing.append(name)
                    preview = "<strong>Missing capture</strong>"
                report = Path(name).with_suffix(".txt").name
                details = ""
                if (dest / report).is_file():
                    count = len((dest / report).read_text().splitlines())
                    details = f' · <a href="{report}">{count} layout issues</a>'
                    failures.append(f"{scene}/{device}/{orientation}: {count} layout issues, see {report}")
                rows.append(f"<figure>{preview}<figcaption>{device} · {orientation}{details}</figcaption></figure>")
        rows.append("</section>")
    if missing:
        failures.append(f"Missing {len(missing)} captures: " + ", ".join(missing))
    status = "<pre>" + html.escape("\n".join(failures)) + "</pre>" if failures else "<p>All checks passed.</p>"
    rows.insert(5, status)
    (dest / "index.html").write_text("\n".join(rows))


def exercise(label, device, testplan, dest, deadline):
    def device_command(*args, timeout):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"{label}: no time left for {' '.join(args)}")
        return sim(args[0], device, *args[1:], timeout=min(timeout, remaining))

    for attempt in range(2):
        stem = label if attempt == 0 else label + "-retry"
        log = dest / "logs" / f"{stem}.log"
        result = log.with_suffix(".xcresult")
        # Powering off the inner panel gives SpringBoard a 0x0 LCD-1 mode.
        # Keep the native panel configuration. XCTest checks the app window and
        # the relay checks the PNG dimensions before accepting an outer shot.
        device_command("ui", "appearance", "dark", timeout=20)
        appearance = device_command("ui", "appearance", timeout=10)
        if appearance != "dark":
            raise RuntimeError(f"{label}: expected dark appearance, got {appearance!r}")
        print(f"SHOTS_APPEARANCE {label} {appearance}", flush=True)
        relay = LayoutRelay(device, label, dest)
        status = run_logged(["xcodebuild", "test-without-building", "-xctestrun", str(testplan),
                             "-destination", f"platform=iOS Simulator,id={device}", "-parallel-testing-enabled", "NO",
                             "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
                             "-resultBundlePath", str(result)], log, deadline, relay)
        output = log.read_text(errors="replace")
        launch_failed = (f"Simulator device failed to launch {RUNNER}" in output
                         and ("Host is down" in output or "system shell probably crashed" in output))
        if status and label == DUO_OUTER and attempt == 0 and launch_failed and "Test Suite 'All tests' started" not in output:
            print(f"SHOTS_RETRY {label}: runner launch failed because the system shell went down; rebooting once ({log})", flush=True)
            device_command("shutdown", timeout=30)
            device_command("bootstatus", "-b", timeout=100)
            continue
        issues = list(relay.invalid.values())
        if status:
            issues.extend(line.strip() for line in output.splitlines()
                          if "error:" in line or "Simulator device failed to launch" in line)
        if issues or status:
            raise RuntimeError(f"{label}: xcodebuild exit {status}, {log}\n" + "\n".join(issues))
        return


def device_runtime(model, anchor, installed):
    """Duo ships a separate build at the same iOS version as the anchor."""
    target = "com.apple.CoreSimulator.SimDeviceType." + model
    version = next(r["version"] for r in installed if r["identifier"] == anchor)
    compatible = [r["identifier"] for r in installed
                  if r["isAvailable"] and r["version"] == version
                  and any(t["identifier"] == target for t in r.get("supportedDeviceTypes", []))]
    if anchor in compatible:
        return anchor
    if len(compatible) == 1:
        return compatible[0]
    raise ValueError(f"{model} needs one compatible iOS {version} runtime, found {compatible}")


def main():
    tree = Path(os.environ["KEVIN_TREE"]).resolve()
    os.chdir(tree)
    anchor = os.environ["KEVIN_SIM_ID"]
    started = time.monotonic()
    deadline = started + 310
    root = Path.home() / "build"
    default = root / "kevin-logs" / ("layout-" + time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6])
    dest = Path(os.environ.get("KEVIN_SHOTS_OUT", default)).resolve()
    dest.mkdir(parents=True, exist_ok=True)
    if any(dest.iterdir()):
        raise ValueError(f"output must be fresh or empty: {dest}")
    (dest / "logs").mkdir()
    print(f"KEVIN-SHOTS {dest}", flush=True)
    owned = {}
    failures = []
    try:
        runtimes = json.loads(sim("list", "devices", "available", "-j"))["devices"]
        runtime = next((r for r, devices in runtimes.items() if any(d["udid"].lower() == anchor.lower()
                       for d in devices)), None)
        if not runtime:
            raise ValueError(f"KEVIN_SIM_ID={anchor!r} is unavailable. Devices: " + ", ".join(
                f"{d['name']} ({d['udid']})" for devices in runtimes.values() for d in devices))
        installed = json.loads(sim("list", "runtimes", "-j"))["runtimes"]
        for label, model in DEVICES.items():
            try:
                selected = device_runtime(model, runtime, installed)
                print(f"SHOTS_DEVICE {label} {selected}", flush=True)
                device = sim("create", f"Kevin layout {label} {uuid.uuid4().hex[:6]}",
                             "com.apple.CoreSimulator.SimDeviceType." + model, selected)
                owned[label] = str(uuid.UUID(device)).upper()
            except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
                failures.append(f"{label}: simulator setup failed: {error}")
        if not owned:
            raise RuntimeError("No layout simulators could be created")
        dd = root / "kevin-dd"
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            boots = {label: pool.submit(sim, "bootstatus", device, "-b", timeout=100)
                     for label, device in owned.items()}
            built = run_logged(["xcodebuild", "build-for-testing", "-project", "Heeler.xcodeproj",
                                "-scheme", "HeelerLayoutUITests", "-destination", f"platform=iOS Simulator,id={anchor}",
                                "-derivedDataPath", str(dd), "-clonedSourcePackagesDirPath", ".ci/source-packages",
                                "-disableAutomaticPackageResolution", "-skipPackageUpdates", "ARCHS=arm64",
                                "COMPILER_INDEX_STORE_ENABLE=NO"], dest / "logs/build.log", deadline)
            if built:
                raise RuntimeError(f"build-for-testing exited {built}, see logs/build.log")
            booted = {}
            for label, job in boots.items():
                try:
                    job.result()
                    booted[label] = owned[label]
                except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                    failures.append(f"{label}: simulator boot failed: {error}")
            sdk = command("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version")
            plans = list((dd / "Build/Products").glob(f"HeelerLayoutUITests_*iphonesimulator{sdk}-arm64.xctestrun"))
            if len(plans) != 1:
                raise ValueError(f"expected one UI test plan for simulator SDK {sdk}, found {plans}")
            plan = plans[0]
            jobs = [pool.submit(exercise, label, device, plan, dest, deadline) for label, device in booted.items()]
            for job in jobs:
                try:
                    job.result()
                except Exception as error:
                    failures.append(str(error))
    except Exception as error:
        failures.append(str(error))
    finally:
        for device in owned.values():
            try:
                sim("delete", device, timeout=15)
            except (RuntimeError, subprocess.SubprocessError, OSError) as error:
                failures.append(f"could not release {device}: {error}")
        index(dest, failures)
    for issue in failures:
        print(f"SHOTS_FAILURE {issue}", flush=True)
    print(f"SHOTS_EXIT {int(bool(failures))} in {time.monotonic()-started:.1f} s")
    return int(bool(failures))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:
        print(f"SHOTS_FAILURE {type(error).__name__}: {error}", flush=True)
        print("SHOTS_EXIT 1", flush=True)
        sys.exit(1)
    finally:
        print("KEVIN-DONE", flush=True)
