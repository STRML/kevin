#!/usr/bin/env python3
"""Run the cmux host loop's Swift tests on macOS, without a Simulator.

Builds a throwaway package that links the cmux transport sources and their tests
beside small stand-ins for the app types they touch. The same test files run in
the app's test bundle; this only shows that the Foundation-only code behaves, not
that it builds into the app. Needs swift.
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = [
    "CmuxWire.swift", "CmuxHostLoop.swift", "CmuxHostLoop+Script.swift", "CmuxHostLoopSession.swift",
    "CmuxProbe.swift", "CmuxTransport.swift",
]
TESTS = [
    "CmuxWireTests.swift", "CmuxWireProbeTests.swift", "CmuxHostLoopTests.swift",
    "CmuxHostLoopSessionTests.swift",
]

PACKAGE = """// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Heeler",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "Heeler"),
        .testTarget(name: "HeelerTests", dependencies: ["Heeler"]),
    ]
)
"""

STAND_INS = """import Foundation

enum TransportError: Error, Equatable {
    case sshUnreachable(detail: String)
    case timedOut
    case malformedResponse(String)
}

struct GitExecResult: Sendable, Equatable {
    let stdout: Data
    let stderr: Data
    let exitStatus: Int32
}

protocol WindowsTerminalExecChannel: Sendable {
    func write(_ data: Data, timeout: Duration) async throws
    func read(maximumBytes: Int, timeout: Duration) async throws -> Data?
    func exitStatus(timeout: Duration) async throws -> Int32
    func close(timeout: Duration) async throws
}

protocol HostServices: Sendable {}
protocol HostHelperHost: Sendable {}
protocol HostHelperConnection: Sendable {
    nonisolated var hostServices: any HostServices { get }
    nonisolated var hostHelperHost: any HostHelperHost { get }
    func close() async throws
}

actor HeelerSSHTransport: HostServices, HostHelperHost {
    nonisolated let routeID: UUID? = nil
    var isConnected: Bool { false }

    func runBoundedScript(
        _ script: Data, feature: String, deadline: Duration, remoteSeconds: Int64,
        timeoutMarkerPrefix: String, timedOut: TransportError
    ) async throws -> GitExecResult {
        throw timedOut
    }

    func openTmuxInventoryLoop(_ script: Data) async throws -> any WindowsTerminalExecChannel {
        throw TransportError.timedOut
    }

    func close() async throws {}
    func abandon() async {}
}
"""


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="cmux-swift-") as directory:
        root = Path(directory)
        sources = root / "Sources/Heeler"
        tests = root / "Tests/HeelerTests"
        sources.mkdir(parents=True)
        tests.mkdir(parents=True)
        (root / "Package.swift").write_text(PACKAGE)
        (sources / "StandIns.swift").write_text(STAND_INS)
        for name in SOURCES:
            (sources / name).symlink_to(ROOT / "Sources/Heeler/Transport/Cmux" / name)
        for name in TESTS:
            (tests / name).symlink_to(ROOT / "Tests/HeelerTests" / name)
        (root / "plugin").symlink_to(ROOT / "plugin")
        cache = root / "modules"
        # --disable-sandbox turns off SwiftPM's own nested sandbox, which cannot start inside another.
        return subprocess.run(
            ["swift", "test", "--disable-sandbox", "--package-path", str(root),
             "--cache-path", str(root / "cache"), "-Xswiftc", "-module-cache-path", "-Xswiftc", str(cache),
             *sys.argv[1:]],
            env={**__import__("os").environ, "CLANG_MODULE_CACHE_PATH": str(cache)},
        ).returncode


if __name__ == "__main__":
    raise SystemExit(main())
