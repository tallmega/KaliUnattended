#!/bin/bash
set -e

umask 077
touch /var/log/kali-firstboot.log
chmod 600 /var/log/kali-firstboot.log
exec >>/var/log/kali-firstboot.log 2>&1
echo "$(date -Is) Starting first-boot setup."
trap 'status=$?; if [ "$status" -ne 0 ]; then echo "$(date -Is) First-boot setup failed (exit $status); the boot job remains."; fi' EXIT

# The full Installer USB copies these values to the installed system.
if [ ! -r /root/deployment.env ]; then
    echo "Missing /root/deployment.env" >&2
    exit 1
fi
. /root/deployment.env

if [ -z "${TENABLE_LINK_KEY:-}" ] || [ -z "${TAILSCALE_AUTH_KEY:-}" ]; then
    echo "Deployment credentials are incomplete" >&2
    exit 1
fi

# A plugged-in USB modem can become the default route while the customer
# Ethernet connection is still starting. Provision over the customer port.
for vendor_file in /sys/bus/usb/devices/*/idVendor; do
    [ -r "$vendor_file" ] || continue
    product_file=${vendor_file%/idVendor}/idProduct
    [ -r "$product_file" ] || continue
    vendor=$(<"$vendor_file")
    product=$(<"$product_file")
    case "${vendor,,}:${product,,}" in
        1bbb:0646|1bbb:0643|05c6:f000)
            echo 'Disconnect the LTE USB modem until first-boot provisioning finishes.' >&2
            exit 1
            ;;
    esac
done

# Cron starts @reboot jobs before NetworkManager finishes DHCP. Wait for an
# active connection before making package and download requests.
if ! nm-online --quiet --timeout=180; then
    echo 'NetworkManager did not establish a connection within three minutes.' >&2
    exit 1
fi

# Set Timezone
timedatectl set-timezone America/New_York
timedatectl set-ntp on

# fix keys
#mkdir -p /usr/share/keyrings
#wget https://archive.kali.org/archive-keyring.gpg -O /usr/share/keyrings/kali-archive-keyring.gpg
#apt update

# The full Installer USB provides this script. Legacy netboot installs fetch it.
if [ ! -s /etc/profile.d/logon-script.sh ]; then
    wget https://raw.githubusercontent.com/tallmega/KaliUnattended/refs/heads/main/logon-script.sh -O /etc/profile.d/logon-script.sh
fi

# Configure sudoers
if ! grep -Fxq 'kali    ALL=(ALL:ALL) NOPASSWD:ALL' /etc/sudoers; then
    printf '%s\n' 'kali    ALL=(ALL:ALL) NOPASSWD:ALL' >> /etc/sudoers
fi

# Install necessary packages
apt-get update
apt-get install -y airgeddon unattended-upgrades mitm6 jq tesseract-ocr antiword fzf curl python3 bind9-dnsutils

# Configure Airgeddon
sed -i 's/AIRGEDDON_WINDOWS_HANDLING=xterm/AIRGEDDON_WINDOWS_HANDLING=tmux/' /usr/share/airgeddon/.airgeddonrc

# Enable and start SSH service
systemctl enable ssh.service
systemctl start ssh.service

# Enable unattended-upgrades
systemctl enable unattended-upgrades

# Configure unattended upgrades

# Uncomment "origin=Debian,codename=${distro_codename}-updates";
sed -i 's|// *"origin=Debian,codename=${distro_codename}-updates";|"origin=Debian,codename=${distro_codename}-updates";|' /etc/apt/apt.conf.d/50unattended-upgrades

# Append configurations for unattended upgrades
tee -a /etc/apt/apt.conf.d/50unattended-upgrades <<EOL
// Custom configurations
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::InstallOnShutdown "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
Unattended-Upgrade::OnlyOnACPower "false";
EOL

# Append contents of auto-upgrades settings file
tee -a /etc/apt/apt.conf.d/20auto-upgrades <<EOL
// How often (in days) to apt update
APT::Periodic::Update-Package-Lists "1";
// How often (in days) to download new packages
APT::Periodic::Download-Upgradeable-Packages "7";
// How often (in days) to clean the apt cache
APT::Periodic::AutocleanInterval "7";
// How often (in days) to run unattended-upgrades
APT::Periodic::Unattended-Upgrade "7";
EOL

# Ensure root filesystem is remounted read-write during boot
systemctl add-wants local-fs.target systemd-remount-fs.service
systemctl daemon-reload

# Install and configure Tailscale before contacting Sensor Proxy.
tailscale_setup_ok=false
if ! command -v tailscale >/dev/null 2>&1; then
    if curl -fsSL https://tailscale.com/install.sh -o /root/tsinstall.sh &&
       sh /root/tsinstall.sh; then
        rm -f /root/tsinstall.sh
    else
        echo 'Tailscale installation failed; first-boot setup will retry.' >&2
    fi
fi
if command -v tailscale >/dev/null 2>&1; then
    if tailscale status --json 2>/dev/null | jq -e '.BackendState == "Running"' >/dev/null; then
        tailscale_setup_ok=true
    elif tailscale up --auth-key="$TAILSCALE_AUTH_KEY" --ssh=true --advertise-tags tag:dropbox; then
        tailscale_setup_ok=true
    fi
fi

# Install the customer-primary routing manager while the modem is absent.
# Its optional dongle LAN step is skipped without a modem or label password.
lte_setup_ok=false
if [ "$tailscale_setup_ok" = true ] &&
   bash /root/lte/install-tailscale-5g-routing.sh &&
   systemctl is-active --quiet tailscale-5g-manager.timer; then
    lte_setup_ok=true
else
    echo 'LTE fallback routing setup is incomplete; the first-boot job will retry.' >&2
fi

nessus_setup_ok=false
if [ "$lte_setup_ok" = true ] &&
   TENABLE_LINK_KEY="$TENABLE_LINK_KEY" /root/install-nessus.sh; then
    nessus_setup_ok=true
else
    echo 'Nessus setup is incomplete; the first-boot job will retry.' >&2
fi

# Connectivity reporting is optional until a matching per-device token is
# configured on the Tester Portal. No empty-token timer is enabled.
status_setup_ok=true
device_name=$(hostname -s)
status_tokens_json=${CT_STATUS_TOKENS_JSON:-}
[ -n "$status_tokens_json" ] || status_tokens_json='{}'
status_token=$(jq -r --arg name "$device_name" 'if type == "object" then .[$name] // "" else error("status tokens must be an object") end' <<< "$status_tokens_json")
if [ -n "$status_token" ]; then
    status_setup_ok=false
    if [[ "$status_token" =~ ^[A-Za-z0-9_-]{32,}$ ]] &&
       [[ ${device_name,,} =~ ^ctdropbox[0-9]+$ ]] &&
       [ "$lte_setup_ok" = true ]; then
        cat > /etc/default/ctdropbox-status <<EOF
CT_STATUS_URL=https://canarytrap.tail92b79.ts.net/api/dropboxes/status
CT_STATUS_DEVICE=$device_name
CT_STATUS_TOKEN=$status_token
CT_STATUS_CUSTOMER_IF=eth0
EOF
        chmod 600 /etc/default/ctdropbox-status
        if bash /root/lte/install-ctdropbox-status.sh &&
           systemctl is-active --quiet ctdropbox-status.timer; then
            status_setup_ok=true
            # Delivery can fail temporarily during first boot; the timer retries.
            systemctl start ctdropbox-status.service ||
                echo 'Initial portal status report failed; the timer will retry.' >&2
        fi
    fi
    if [ "$status_setup_ok" != true ]; then
        echo 'Portal status reporting setup is incomplete; the first-boot job will retry.' >&2
    fi
else
    echo 'No portal status token for this device; skipping optional reporting.'
fi
unset TENABLE_LINK_KEY TAILSCALE_AUTH_KEY CT_STATUS_TOKENS_JSON status_token status_tokens_json

# Upgrade packages. Keep the boot job until the managed scanner is verified.
upgrade_ok=false
if sudo apt-get upgrade -y; then
    upgrade_ok=true
fi

if [ "$upgrade_ok" = true ] && [ "$tailscale_setup_ok" = true ] &&
   [ "$lte_setup_ok" = true ] && [ "$nessus_setup_ok" = true ] &&
   [ "$status_setup_ok" = true ]; then
    # Remove the line containing the script entry from the crontab
    if sed -i '\|root/preseed_post.sh|d' /etc/crontab; then
        rm -f /root/deployment.env
        echo "$(date -Is) First-boot provisioning complete."
    else
        echo 'Could not remove the first-boot job; leaving deployment credentials for retry.' >&2
        exit 1
    fi
else
    echo "First-boot setup is incomplete; leaving the boot job in place." >&2
    exit 1
fi
