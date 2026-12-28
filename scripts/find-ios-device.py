#!/usr/bin/env python3
"""Print the best available physical iPhone or iPad UDID reported by devicectl."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path


def device_hardware(device: dict) -> dict:
    hardware = device.get("properties", {}).get("hardware")
    if hardware is None:
        hardware = device.get("hardwareProperties", {})
    return hardware or {}


def device_connection(device: dict) -> dict:
    conn = device.get("properties", {}).get("connection")
    if conn is None:
        conn = device.get("connectionProperties", {})
    return conn or {}


def device_rank(device: dict) -> tuple[int, int, str]:
    """Prefer active/reachable devices over unavailable ones, wired over Wi-Fi, then most recently seen."""
    conn = device_connection(device)
    tunnel = conn.get("tunnelState") or ""
    transport = conn.get("transportType") or ""
    if tunnel == "connected":
        state_rank = 3
    elif tunnel != "unavailable" and transport:
        state_rank = 2
    elif tunnel != "unavailable":
        state_rank = 1
    else:
        state_rank = 0
    transport_rank = 2 if transport == "wired" else (1 if transport == "localNetwork" else 0)
    last_seen = conn.get("lastConnectionDate") or ""
    return (state_rank, transport_rank, last_seen)


def pick_device(devices: list[dict], device_type: str) -> str | None:
    candidates = [
        device
        for device in devices
        if device_hardware(device).get("deviceType") == device_type
        and device_hardware(device).get("reality") == "physical"
        and device_hardware(device).get("udid")
    ]
    if not candidates:
        return None
    best = max(candidates, key=device_rank)
    return device_hardware(best)["udid"]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device_type", choices=("iPhone", "iPad"))
    arguments = parser.parse_args()

    # A file also works with Xcode versions that cannot emit JSON to stdout.
    with tempfile.TemporaryDirectory(prefix="heeler-devices-") as directory:
        output = Path(directory) / "devices.json"
        result = subprocess.run(
            ["xcrun", "devicectl", "list", "devices", "--quiet", "--json-output", str(output)],
            stdout=sys.stderr,
            check=False,
        )
        if result.returncode:
            return result.returncode
        devices = json.loads(output.read_text())["result"]["devices"]

    udid = pick_device(devices, arguments.device_type)
    if udid:
        print(udid)
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
