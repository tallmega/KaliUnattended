#!/usr/bin/env python3
"""Report a CTDropbox's current underlay and customer-path evidence."""

import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import urllib.request


CUSTOMER_IF = os.environ.get("CT_STATUS_CUSTOMER_IF", "eth0")
STATE_FILE = Path(os.environ.get("CT_STATUS_STATE_FILE", "/run/tailscale-5g-routing/state"))
DNS_NAME = "controlplane.tailscale.com"


def run(*args, timeout=8):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None


def customer_ipv4():
    result = run("ip", "-4", "-o", "addr", "show", "dev", CUSTOMER_IF, "scope", "global")
    if not result or result.returncode:
        return ""
    match = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)/", result.stdout)
    return match.group(1) if match else ""


def customer_gateway():
    result = run("ip", "-4", "route", "show", "table", "main", "default", "dev", CUSTOMER_IF)
    return bool(result and result.returncode == 0 and "default " in result.stdout)


def customer_dns(source_ip):
    result = run("nmcli", "-g", "IP4.DNS", "device", "show", CUSTOMER_IF)
    if not result or result.returncode:
        return "", ""
    servers = []
    # NetworkManager may print multiple IP4.DNS values as a single
    # "server1 | server2" line (version dependent).
    for value in re.split(r"\s*\|\s*|\s+", result.stdout.strip()):
        try:
            if isinstance(ipaddress.ip_address(value), ipaddress.IPv4Address):
                servers.append(value)
        except ValueError:
            pass
    for server in servers[:2]:
        query = run("dig", "-4", "-b", source_ip, "@" + server, DNS_NAME,
                    "+short", "+tries=1", "+time=4", timeout=6)
        if query and query.returncode == 0:
            for answer in query.stdout.splitlines():
                try:
                    if isinstance(ipaddress.ip_address(answer.strip()), ipaddress.IPv4Address):
                        return "pass", answer.strip()
                except ValueError:
                    pass
    return ("fail" if servers else "unknown"), ""


def customer_https(source_ip, resolved_ip):
    result = run("curl", "-4", "--noproxy", "*", "--interface", source_ip,
                 "--resolve", f"{DNS_NAME}:443:{resolved_ip}", "--silent", "--show-error",
                 "--max-time", "8", "--output", "/dev/null", "--write-out", "%{http_code}",
                 f"https://{DNS_NAME}/", timeout=10)
    if result is None:
        return "unknown", "unknown"
    if result.returncode == 0:
        return "pass", "none"
    if result.returncode in (51, 60):
        return "fail", "customer_tls_untrusted"
    if result.returncode in (7, 28):
        return "fail", "customer_timeout"
    return "fail", "customer_http_error"


def current_path():
    try:
        match = re.search(r"^selected=(customer|lte)$", STATE_FILE.read_text(), re.MULTILINE)
    except OSError:
        # Devices without the fallback manager can still report their current
        # customer path. Check the route a marked Tailscale socket would use;
        # leave other or ambiguous routes unknown.
        route = run("ip", "-4", "route", "get", "1.1.1.1", "mark", "0x80000")
        if route and route.returncode == 0:
            match = re.search(r"\bdev\s+(\S+)", route.stdout)
            if match and match.group(1) == CUSTOMER_IF:
                return "customer"
        return "unknown"
    return {"customer": "customer", "lte": "mobile"}.get(match.group(1), "unknown") if match else "unknown"


def collect():
    checks = {key: "unknown" for key in (
        "customer_link", "customer_ipv4", "customer_gateway", "customer_dns", "customer_https"
    )}
    carrier = Path(os.environ.get("CT_STATUS_SYS_CLASS_NET", "/sys/class/net")) / CUSTOMER_IF / "carrier"
    try:
        checks["customer_link"] = "pass" if carrier.read_text().strip() == "1" else "fail"
    except OSError:
        pass
    source_ip = customer_ipv4()
    checks["customer_ipv4"] = "pass" if source_ip else "fail"
    checks["customer_gateway"] = "pass" if customer_gateway() else "fail"
    cause = "none"
    if checks["customer_link"] == "fail":
        cause = "customer_link_down"
    elif not source_ip:
        cause = "customer_dhcp_missing"
    elif checks["customer_gateway"] == "fail":
        cause = "customer_gateway_missing"
    else:
        checks["customer_dns"], resolved_ip = customer_dns(source_ip)
        if checks["customer_dns"] == "fail":
            cause = "customer_dns_failed"
        elif resolved_ip:
            checks["customer_https"], cause = customer_https(source_ip, resolved_ip)
        else:
            cause = "unknown"
    path = current_path()
    if path == "mobile" and cause == "none":
        cause = "tailscale_peer_unreachable"
    return {"schema_version": 1, "path": path, "probable_cause": cause, "checks": checks}


def main():
    url = os.environ.get("CT_STATUS_URL", "")
    token = os.environ.get("CT_STATUS_TOKEN", "")
    device = os.environ.get("CT_STATUS_DEVICE", "")
    if not url.startswith("https://") or len(token) < 32 or not re.fullmatch(r"CTDropbox\d+", device, re.I):
        print("CTDropbox status URL, device, or token is missing", file=sys.stderr)
        return 2
    body = json.dumps(collect(), separators=(",", ":")).encode()
    request = urllib.request.Request(url, data=body, method="POST", headers={
        "Authorization": "Bearer " + token,
        "X-CTDropbox-Name": device,
        "Content-Type": "application/json",
    })
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            return 0 if response.status == 200 else 1
    except Exception as exc:
        print(f"CTDropbox status delivery failed: {type(exc).__name__}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
