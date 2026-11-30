#!/usr/bin/env bash
# Add status reporting without reinstalling or restarting the route manager.
set -Eeuo pipefail

[[ $(id -u) == 0 ]] || { echo 'Run as root' >&2; exit 1; }
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
install -m 0755 "$script_dir/ctdropbox-status.py" /usr/local/sbin/ctdropbox-status

if [[ ! -e /etc/default/ctdropbox-status ]]; then
    cat > /etc/default/ctdropbox-status <<'EOF'
# Set a different random 32-byte-or-longer token for each device. Match it in
# SCAN_VIEWER_DEVICE_STATUS_TOKENS_JSON on the portal server.
CT_STATUS_URL=https://canarytrap.tail92b79.ts.net/api/dropboxes/status
CT_STATUS_DEVICE=
CT_STATUS_TOKEN=
CT_STATUS_CUSTOMER_IF=eth0
EOF
    chmod 0600 /etc/default/ctdropbox-status
fi

cat > /etc/systemd/system/ctdropbox-status.service <<'EOF'
[Unit]
Description=Report CTDropbox connectivity to Tester Portal
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
Type=oneshot
EnvironmentFile=/etc/default/ctdropbox-status
ExecStart=/usr/local/sbin/ctdropbox-status
User=root
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/run/tailscale-5g-routing
EOF

cat > /etc/systemd/system/ctdropbox-status.timer <<'EOF'
[Unit]
Description=Send CTDropbox connectivity report every minute

[Timer]
OnBootSec=90s
OnUnitActiveSec=60s
RandomizedDelaySec=5s
Unit=ctdropbox-status.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now ctdropbox-status.timer
echo 'Installed status reporter. Set CT_STATUS_DEVICE and CT_STATUS_TOKEN in /etc/default/ctdropbox-status, then run systemctl start ctdropbox-status.service.'
