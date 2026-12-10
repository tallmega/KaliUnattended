#!/usr/bin/env python3
"""Report the actual Tailscale underlay to the Sensor Proxy.

This never changes routes or Nessus settings. A route change is sent promptly;
wired state is refreshed every two seconds so a missing report expires quickly.
"""
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import time
from urllib.request import Request, urlopen

STATE = Path("/run/tailscale-5g-routing/state")
CARRIER = Path("/sys/class/net/eth0/carrier")
ENDPOINT = os.getenv("CT_UNDERLAY_URL", "https://canarytrap.tail92b79.ts.net:9443/_ct/underlay")
CA = os.getenv("CT_UNDERLAY_CA", "/etc/nessus-sensor-proxy-ca.pem")


def underlay():
    try:
        state = STATE.read_text() if STATE.exists() else ""
        selected = re.search(r"^selected=(\w+)$", state, re.MULTILINE)
        route = subprocess.run(
            ["ip", "-4", "route", "get", "1.1.1.1", "mark", "0x80000"],
            capture_output=True, text=True, timeout=2, check=True,
        ).stdout
        dev = re.search(r"\bdev\s+(\S+)", route)
        if (not selected or selected.group(1) == "customer") and dev and \
                dev.group(1) == "eth0" and CARRIER.read_text().strip() == "1":
            return "wired"
        return "mobile" if dev and dev.group(1) == "eth1" else "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def report(device, token, state, context):
    payload = json.dumps({"device": device, "underlay": state}).encode()
    request = Request(ENDPOINT, data=payload, headers={
        "Content-Type": "application/json", "X-CT-Status-Token": token,
    }, method="POST")
    with urlopen(request, context=context, timeout=4) as response:
        if response.status != 204:
            raise RuntimeError(f"underlay report returned {response.status}")


def main():
    device, token = os.getenv("CT_STATUS_DEVICE"), os.getenv("CT_STATUS_TOKEN")
    if not device or not token:
        raise SystemExit("CT_STATUS_DEVICE and CT_STATUS_TOKEN are required")
    context = ssl.create_default_context(cafile=CA)
    last_state, last_sent, last_error = None, 0.0, None
    while True:
        state = underlay()
        now = time.monotonic()
        interval = 2 if state == "wired" else 15
        if state != last_state or now - last_sent >= interval:
            try:
                report(device, token, state, context)
                if state != last_state:
                    print(f"underlay={state}", flush=True)
                last_state, last_sent, last_error = state, now, None
            except Exception as exc:
                error = f"{type(exc).__name__}: {exc}"
                if error != last_error:
                    print(f"report failed: {error}", flush=True)
                last_error = error
        time.sleep(1)


if __name__ == "__main__":
    main()
