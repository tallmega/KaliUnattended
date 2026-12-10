#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[[ $(id -u) -eq 0 ]] || { echo "Run as root" >&2; exit 1; }
[[ -r /etc/default/ctdropbox-status || -r /etc/default/nessus-underlay-report ]] || {
    echo "Missing underlay reporter device ID and token environment file" >&2
    exit 1
}
[[ -r /etc/nessus-sensor-proxy-ca.pem ]] || {
    echo "Missing Sensor Proxy CA" >&2
    exit 1
}
install -D -m 0755 "$script_dir/nessus-underlay-report.py" \
    /usr/local/lib/ctdropbox/nessus-underlay-report.py
install -m 0644 "$script_dir/nessus-underlay-report.service" \
    /etc/systemd/system/nessus-underlay-report.service
systemctl daemon-reload
systemctl enable nessus-underlay-report.service
systemctl restart nessus-underlay-report.service
