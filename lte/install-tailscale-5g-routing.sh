#!/usr/bin/env bash
set -Eeuo pipefail

#
# Tailscale-over-5G policy routing installer
#
# Normal traffic:
#       main routing table -> customer LAN
#
# tailscaled traffic:
#       healthy customer path -> main routing table / eth0
#       failed customer path  -> table 200 / USB 5G router
#
# Tailscale chooses direct, Peer Relay, or DERP within the selected underlay.
#

ROUTING_VERSION="2026.11.30.2"
if [[ "${1:-}" == --version ]]; then
    printf '%s\n' "$ROUTING_VERSION"
    exit 0
fi

LTE_TABLE=200
LTE_TABLE_NAME="fiveg"
TS_RULE_PRIORITY=1000
LTE_SOURCE_RULE_PRIORITY=900
LTE_MANAGEMENT_RULE_PRIORITY=850

# BEGIN INSTALL_LOGON_FUNCTION
install_logon_script()
(
    set -Eeuo pipefail
    # Optional root prefix is used only by the isolated installation tests.
    local root="${1:-}" target tmp backup
    target="${root}/etc/profile.d/logon-script.sh"
    install -d -m 0755 "${root}/etc/profile.d"
    tmp="$(mktemp "${root}/etc/profile.d/.logon-script.XXXXXX")"
    trap 'rm -f "$tmp"' EXIT
    if [[ -e "$target" ]]; then
        # Replace only our managed section; preserve operator customizations.
        awk '
            $0 == "# BEGIN TAILSCALE 5G LOGON STATUS" { managed=1; next }
            $0 == "# END TAILSCALE 5G LOGON STATUS" { managed=0; next }
            !managed && $0 == "NSLOOKUP_RESULTS=$(nslookup \"$DOMAIN\" | grep -oP \"(?<=Address: ).*\")" {
                print "NSLOOKUP_RESULTS="
                print "if [ -n \"$DOMAIN\" ]; then"
                print "    NSLOOKUP_RESULTS=$(nslookup \"$DOMAIN\" 2>/dev/null | grep -oP \"(?<=Address: ).*\" || true)"
                print "fi"
                next
            }
            !managed { print }
            END { if (managed) exit 1 }
        ' "$target" > "$tmp"
    else
        cat > "$tmp" <<'CT_LOGON_ORIGINAL'
export SELFIP=$(ip -4 addr show eth0 | grep -oP "(?<=inet )\d+\.\d+\.\d+\.\d+")
# Check if DOMAIN was successfully extracted
if [ -n "$SELFIP" ]; then
    echo "SELFIP: $SELFIP"
fi

# Extract the last domain from the 'search' line in /etc/resolv.conf
DOMAIN=$(grep -oP '(?<=search ).*' /etc/resolv.conf | awk '{print $NF}')

# Check if DOMAIN was successfully extracted
if [ -n "$DOMAIN" ]; then
    echo "DOMAIN: $DOMAIN"
else
    echo "Domain not found in /etc/resolv.conf"
fi

# Ensure DOMAIN is set
if [ -z "$DOMAIN" ]; then
    echo "DOMAIN not identified."
fi

# Perform nslookup and get the first two responses
NSLOOKUP_RESULTS=
if [ -n "$DOMAIN" ]; then
    NSLOOKUP_RESULTS=$(nslookup "$DOMAIN" 2>/dev/null | grep -oP "(?<=Address: ).*" || true)
fi

# Read the results into variables
DC1=$(echo "$NSLOOKUP_RESULTS" | sed -n '1p')
DC2=$(echo "$NSLOOKUP_RESULTS" | sed -n '2p')

# Check and display the results
if [ -n "$DC1" ]; then
    echo "DC1: $DC1"
else
    echo "No DC response found (DC1)"
fi

if [ -n "$DC2" ]; then
    echo "DC2: $DC2"
else
    echo "No second DC response found (DC2)"
fi
CT_LOGON_ORIGINAL
    fi
    cat >> "$tmp" <<'CT_LOGON_MANAGED'
# BEGIN TAILSCALE 5G LOGON STATUS
# Run Bash checks separately so this profile remains compatible with sh/zsh.
if command -v bash >/dev/null 2>&1; then
    bash <<'CT_LOGON_NETWORK_STATUS'
# Network status displayed by the installed logon script.
# Run in a subshell so sourcing the logon script does not change shell settings.
(
    CUSTOMER_IF=eth0
    TAILSCALE_PRIMARY_PEER=100.86.243.89
    CANDIDATE_PROBE_URL=https://1.1.1.1/cdn-cgi/trace
    if [[ -r /etc/default/tailscale-5g-routing ]]; then
        source /etc/default/tailscale-5g-routing
    fi

    for tool in ip jq tailscale timeout ping curl; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            printf 'NETWORK STATUS: UNKNOWN (missing %s)\n' "$tool"
            exit 0
        fi
    done

    # Query the native socket mark used BEFORE the initial route lookup.
    # 1.1.1.1 represents the default Internet route; no traffic is sent to it.
    transport_route=$(ip -4 -j route get 1.1.1.1 \
        mark 0x80000 2>/dev/null) || transport_route='[]'
    transport_if=$(jq -r '.[0].dev // empty' <<< "$transport_route" 2>/dev/null) || transport_if=''
    if [[ -z "$transport_if" ]]; then
        echo 'TAILSCALE TRANSPORT (IPv4 policy): UNKNOWN (no route)'
    elif [[ "$transport_if" == "$CUSTOMER_IF" ]]; then
        printf 'TAILSCALE TRANSPORT (IPv4 policy): %s (customer)\n' "$transport_if"
    else
        printf 'TAILSCALE TRANSPORT (IPv4 policy): %s (fallback/other uplink)\n' "$transport_if"
    fi

    status_json=$(timeout 3s tailscale status --json 2>/dev/null) || status_json='{}'
    if ! jq -e '.BackendState == "Running"' >/dev/null 2>&1 <<< "$status_json"; then
        echo 'TAILSCALE: NOT READY (daemon unavailable or not Running)'
    elif ! timeout 6s tailscale ping --c 1 --timeout 4s --until-direct=false \
        "$TAILSCALE_PRIMARY_PEER" >/dev/null 2>&1; then
        printf 'TAILSCALE: UNCONFIRMED (no successful ping to %s)\n' "$TAILSCALE_PRIMARY_PEER"
    else
        printf 'TAILSCALE: WORKING (peer %s reachable)\n' "$TAILSCALE_PRIMARY_PEER"
    fi

    # Optional: set CUSTOMER_PROBE_IP to a known, pingable customer IPv4 host.
    # Otherwise test only the current customer gateway, not an inferred DC.
    routes=$(ip -4 -j route show table main default dev "$CUSTOMER_IF" 2>/dev/null) || routes='[]'
    gateway=$(jq -r 'sort_by(.metric // 0) | .[0].gateway // empty' <<< "$routes" 2>/dev/null) || gateway=''
    target=${CUSTOMER_PROBE_IP:-}
    target_kind='configured host'
    if [[ -z "$target" ]]; then
        target=$gateway
        target_kind=gateway
    fi
    if [[ -z "$target" ]]; then
        printf 'CUSTOMER NETWORK: UNKNOWN (no %s gateway; set CUSTOMER_PROBE_IP)\n' "$CUSTOMER_IF"
    elif ! jq -en --arg ip "$target" '$ip | split(".") | length == 4 and all(.[]; test("^[0-9]{1,3}$") and (tonumber <= 255))' >/dev/null 2>&1; then
        echo 'CUSTOMER NETWORK: UNKNOWN (probe target must be an IPv4 address)'
    else
        # Binding alone must not allow a customer/USB gateway collision to
        # report the cellular router as the customer.
        customer_route=$(ip -4 -j route get "$target" oif "$CUSTOMER_IF" 2>/dev/null) || customer_route='[]'
        if ! jq -e --arg iface "$CUSTOMER_IF" \
            '.[0] | .dev == $iface and ((.type // "unicast") == "unicast")' \
            >/dev/null 2>&1 <<< "$customer_route"; then
            printf 'CUSTOMER NETWORK: UNKNOWN (no usable route to %s through %s)\n' "$target" "$CUSTOMER_IF"
        elif timeout 4s ping -4 -n -I "$CUSTOMER_IF" -c 1 -W 2 "$target" >/dev/null 2>&1; then
            printf 'CUSTOMER NETWORK: REACHABLE (%s %s via %s)\n' "$target_kind" "$target" "$CUSTOMER_IF"
        else
            printf 'CUSTOMER NETWORK: UNCONFIRMED (no ping reply from %s %s via %s; ICMP may be blocked)\n' "$target_kind" "$target" "$CUSTOMER_IF"
        fi
    fi

    # This is the manager's customer-path qualification URL. Bind the socket
    # to the customer device and bypass shell proxy settings so LTE cannot
    # make a broken customer path appear healthy.
    if [[ -z "$gateway" ]]; then
        printf 'CUSTOMER INTERNET: UNKNOWN (no default route through %s)\n' "$CUSTOMER_IF"
    else
        if curl_output=$(timeout 6s curl -4 --interface "$CUSTOMER_IF" --noproxy '*' \
            --silent --show-error --verbose --fail --max-time 5 --output /dev/null \
            --write-out 'HTTP_CODE:%{http_code}\n' "$CANDIDATE_PROBE_URL" 2>&1); then
            curl_result=0
        else
            curl_result=$?
        fi
        http_code=$(sed -n 's/^HTTP_CODE://p' <<< "$curl_output" | tail -n 1)
        case "$curl_result" in
            0)  printf 'CUSTOMER INTERNET: WORKING (HTTPS through %s)\n' "$CUSTOMER_IF" ;;
            60) printf 'CUSTOMER INTERNET: CERTIFICATE ERROR (HTTPS inspection or untrusted CA on %s)\n' "$CUSTOMER_IF" ;;
            22) printf 'CUSTOMER INTERNET: HTTP ERROR (status %s through %s)\n' "$http_code" "$CUSTOMER_IF" ;;
            28|124) printf 'CUSTOMER INTERNET: TIMEOUT (HTTPS through %s)\n' "$CUSTOMER_IF" ;;
            *) printf 'CUSTOMER INTERNET: FAILED (HTTPS through %s; curl exit %s)\n' "$CUSTOMER_IF" "$curl_result" ;;
        esac
        # Only on a customer-path certificate error, inspect the chain that
        # the customer network presents for Tailscale's control plane.
        # This read-only probe ignores validation so it can report an
        # otherwise rejected chain; it never changes routing or trust.
        if [[ "$curl_result" == 60 ]]; then
            control_cert_output=$(timeout 6s curl -4 --interface "$CUSTOMER_IF" \
                --noproxy '*' --insecure --silent --show-error --head \
                --max-time 5 --output /dev/null --write-out '%{certs}' \
                https://controlplane.tailscale.com/ 2>&1) || true
            control_subject_dn=$(sed -n 's/^Subject://p' <<< "$control_cert_output" | head -n 1)
            control_issuer_dn=$(sed -n 's/^Issuer://p' <<< "$control_cert_output" | head -n 1)
            control_root_subject_dn=$(sed -n 's/^Subject://p' <<< "$control_cert_output" | tail -n 1)
            control_root_issuer_dn=$(sed -n 's/^Issuer://p' <<< "$control_cert_output" | tail -n 1)
            cert_dn_value()
            {
                printf '%s\n' "$1" | tr ',' '\n' |
                    sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*(.*)/\1/p" |
                    sed -E 's/[[:space:]]+$//' | head -n 1 |
                    LC_ALL=C tr -cd '[:print:]' | cut -c 1-120
            }
            control_subject_cn=$(cert_dn_value "$control_subject_dn" CN)
            control_issuer_cn=$(cert_dn_value "$control_issuer_dn" CN)
            control_issuer_org=$(cert_dn_value "$control_issuer_dn" O)
            control_root_cn=''
            if [[ -n "$control_root_subject_dn" && "$control_root_subject_dn" == "$control_root_issuer_dn" ]]; then
                control_root_cn=$(cert_dn_value "$control_root_subject_dn" CN)
            fi
            control_ca_host=$(sed -nE 's@^[[:space:]]*URI:https?://([^/]+).*@\1@p' <<< "$control_cert_output" | head -n 1 | LC_ALL=C tr -cd '[:print:]' | cut -c 1-120)
            if [[ -n "$control_subject_cn" || -n "$control_issuer_cn" ]]; then
                printf 'CUSTOMER TAILSCALE CERTIFICATE: subject CN=%s\n' "${control_subject_cn:-unknown}"
                printf 'CUSTOMER TAILSCALE ISSUER: CN=%s, O=%s\n' "${control_issuer_cn:-unknown}" "${control_issuer_org:-unknown}"
                printf 'CUSTOMER TAILSCALE ROOT: CN=%s\n' "${control_root_cn:-unknown}"
                printf 'CUSTOMER TAILSCALE CA HOST: %s\n' "${control_ca_host:-unknown}"
            else
                echo 'CUSTOMER TAILSCALE CERTIFICATE: UNAVAILABLE (no certificate received through customer path)'
            fi
        fi
    fi
)
CT_LOGON_NETWORK_STATUS
fi
# END TAILSCALE 5G LOGON STATUS
CT_LOGON_MANAGED
    sh -n "$tmp"
    if [[ -e "$target" ]] && cmp -s "$tmp" "$target"; then
        echo "[*] Logon status already current: $target"
        exit 0
    fi
    if [[ -e "$target" ]]; then
        backup="${target}.backup.$(date +%Y%m%d%H%M%S).$$"
        cp -p "$target" "$backup"
        echo "[*] Previous logon script saved to $backup"
    fi
    chmod 0644 "$tmp"
    mv -f "$tmp" "$target"
    echo "[*] Installed logon status in $target"
)
# END INSTALL_LOGON_FUNCTION

# BEGIN INSTALL_DONGLE_FUNCTION
configure_dongle()
(
    set -Eeuo pipefail
    # Standardise the USB router's LAN subnet through its management API so
    # every appliance's dongle uses the same range, whatever the model. This
    # never fails the installer: the dongle may be absent, unsupported, or the
    # password unknown. It never retries a login, because dongles lock the
    # account after a few misses. Environment overrides exist for the tests.
    local password_file="${DONGLE_PASSWORD_FILE:-/etc/default/dongle-password}"
    local config_file="${TAILSCALE_5G_CONFIG:-/etc/default/tailscale-5g-routing}"
    local tool="${DONGLE_CONFIG_BIN:-/usr/local/sbin/dongle-config}"
    local poll="${DONGLE_POLL_SECONDS:-5}"
    local password="${1:-}" target lte_table gateway="" detect driver caps current probe_result prelogin privacy remaining locked i
    # shellcheck disable=SC1090
    if [[ -r "$config_file" ]]; then source "$config_file"; fi
    lte_table="${LTE_TABLE:-200}"
    target="${DONGLE_LAN_IP:-}"
    if [[ -z "$target" ]]; then
        echo "[*] Dongle LAN standardisation disabled (DONGLE_LAN_IP is empty)"
        return 0
    fi
    if [[ ! -x "$tool" ]]; then
        echo "[!] $tool is not installed; run the full installer first"
        return 0
    fi

    # The manager may have just reactivated the dongle profile; allow a lease.
    echo "[*] Waiting for a USB router lease in table $lte_table (up to $((12 * poll)) seconds)..."
    for i in $(seq 1 12); do
        gateway="$(ip -4 route show table "$lte_table" default 2>/dev/null | awk 'NR==1 {print $3}' || true)"
        [[ -z "$gateway" ]] || break
        sleep "$poll"
    done
    if [[ -z "$gateway" ]]; then
        echo "[!] No USB router lease in table $lte_table; dongle LAN left unchanged."
        echo "    Once the dongle is up: sudo $0 --dongle-only"
        return 0
    fi
    if [[ "$gateway" == "$target" ]]; then
        echo "[*] Dongle LAN already $target"
        return 0
    fi

    # Which model is this, and can its driver change the LAN?
    detect="$("$tool" detect 2>/dev/null || true)"
    driver="$(jq -r '.driver // empty' <<< "$detect" 2>/dev/null || true)"
    caps="$(jq -r '(.capabilities // []) | join(" ")' <<< "$detect" 2>/dev/null || true)"
    if [[ -z "$driver" ]]; then
        echo "[!] No driver for this dongle ($(jq -r '.usb_id // "unknown USB ID"' <<< "$detect" 2>/dev/null || echo unknown)); LAN left unchanged."
        echo "    No password prompt: this USB ID has no tested management driver."
        echo "    LTE routing can still work with a DHCP lease and this USB ID in LTE_USB_IDS."
        echo "    See 'Supporting another dongle model' in the README."
        return 0
    fi
    if [[ " $caps " != *" set-lan "* ]]; then
        echo "[!] Driver $driver cannot set the LAN address; LAN left unchanged."
        return 0
    fi

    # A pre-login probe catches an unreachable Web UI before asking for or
    # storing a password. A refused TCP connection is not a bad password.
    if ! probe_result="$("$tool" probe 2>&1)"; then
        echo "[!] Dongle management API probe failed ($driver); LAN left unchanged."
        echo "    No login attempted; check the dongle's Web UI address and service."
        printf '%s\n' "$probe_result" | tail -n 2
        return 0
    fi

    # First-use privacy state and the login counter are visible without
    # authentication on the IK511. Never spend a password attempt while the
    # counter is nearly exhausted.
    if ! prelogin="$("$tool" prelogin-status 2>&1)"; then
        echo "[!] Could not check dongle first-use/login state ($driver); LAN left unchanged."
        echo "    No login attempted; inspect the dongle Web UI before retrying."
        printf '%s\n' "$prelogin" | tail -n 2
        return 0
    fi
    privacy="$(jq -r '.privacy_flag // empty' <<< "$prelogin" 2>/dev/null || true)"
    remaining="$(jq -r '.login_remaining // empty' <<< "$prelogin" 2>/dev/null || true)"
    locked="$(jq -r '.locked_remaining // empty' <<< "$prelogin" 2>/dev/null || true)"
    if [[ "$locked" =~ ^[0-9]+$ ]] && (( locked > 0 )); then
        echo "[!] Dongle login is locked for $locked more seconds; LAN left unchanged. No login attempted."
        return 0
    fi
    if [[ "$remaining" =~ ^[0-9]+$ ]] && (( remaining <= 1 )); then
        echo "[!] Dongle reports $remaining login attempt(s) remaining; LAN left unchanged."
        echo "    No login attempted. Verify the device label and admin password before trying again."
        return 0
    fi

    # An explicit password must override the previous dongle's stored one
    # during a swap. Keep the old file until the new login succeeds.
    if [[ -z "$password" && -n "${DONGLE_PASSWORD:-}" ]]; then
        password="$DONGLE_PASSWORD"
    elif [[ -z "$password" && -s "$password_file" ]]; then
        password="$(<"$password_file")"
    elif [[ -z "$password" && -t 0 && -r /dev/tty ]]; then
        read -rsp "Dongle admin password from the device label (Enter to skip): " password </dev/tty
        echo
    fi
    if [[ -z "$password" ]]; then
        echo "[!] No dongle password given; dongle LAN left unchanged."
        echo "    Later: sudo $0 --dongle-only --dongle-password '<label password>'"
        return 0
    fi
    if [[ "$privacy" == 0 ]]; then
        echo "[*] Accepting dongle first-use privacy prompt ($driver)"
        if ! "$tool" accept-privacy; then
            echo "[!] Dongle privacy acceptance failed; LAN left unchanged. No login attempted."
            return 0
        fi
        if ! prelogin="$("$tool" prelogin-status 2>&1)"; then
            echo "[!] Could not verify dongle privacy state; LAN left unchanged. No login attempted."
            printf '%s\n' "$prelogin" | tail -n 2
            return 0
        fi
        privacy="$(jq -r '.privacy_flag // empty' <<< "$prelogin" 2>/dev/null || true)"
        remaining="$(jq -r '.login_remaining // empty' <<< "$prelogin" 2>/dev/null || true)"
        locked="$(jq -r '.locked_remaining // empty' <<< "$prelogin" 2>/dev/null || true)"
        if [[ "$privacy" != 1 ]]; then
            echo "[!] Dongle privacy flag is still $privacy; LAN left unchanged. No login attempted."
            return 0
        fi
        if [[ "$locked" =~ ^[0-9]+$ ]] && (( locked > 0 )); then
            echo "[!] Dongle login is locked for $locked more seconds; LAN left unchanged. No login attempted."
            return 0
        fi
        if [[ "$remaining" =~ ^[0-9]+$ ]] && (( remaining <= 1 )); then
            echo "[!] Dongle reports $remaining login attempt(s) remaining; LAN left unchanged. No login attempted."
            return 0
        fi
    fi
    if ! current="$(DONGLE_PASSWORD="$password" "$tool" get-lan 2>&1)"; then
        echo "[!] Dongle login or get-lan failed ($driver); LAN left unchanged."
        echo "    Not retrying automatically; check the specific error below."
        printf '%s\n' "$current" | tail -n 3
        return 0
    fi
    if [[ ! -s "$password_file" || "$(<"$password_file")" != "$password" ]]; then
        (umask 077; printf '%s\n' "$password" > "$password_file")
        chmod 0600 "$password_file"
        echo "[*] Dongle password stored root-only in $password_file"
    fi
    if grep -qF "\"ip\": \"$target\"" <<< "$current"; then
        echo "[*] Dongle LAN already $target; waiting for the lease to follow"
    else
        echo "[*] Setting dongle LAN to $target via $driver (currently leasing via $gateway)"
        if ! DONGLE_PASSWORD="$password" "$tool" set-lan "$target"; then
            echo "[!] set-lan failed; dongle LAN left unchanged."
            return 0
        fi
    fi
    for i in $(seq 1 24); do
        sleep "$poll"
        gateway="$(ip -4 route show table "$lte_table" default 2>/dev/null | awk 'NR==1 {print $3}' || true)"
        if [[ "$gateway" == "$target" ]]; then
            echo "[*] Dongle now leases the appliance via $target"
            return 0
        fi
    done
    echo "[!] Dongle LAN change sent, but no lease via $target yet. Check: ip route show table $lte_table"
    return 0
)
# END INSTALL_DONGLE_FUNCTION

[[ ${EUID} -eq 0 ]] || { echo "[!] ERROR: run this installer as root" >&2; exit 1; }
mode=full
dongle_password=""
while (( $# )); do
    case "$1" in
        --logon-only) mode=logon ;;                      # refresh login output only
        --dongle-only) mode=dongle ;;                    # standardise the dongle LAN only
        --routing-only) mode=routing ;;                  # update routing without restarting Tailscale or changing dongle LAN
        --dongle-password) shift; dongle_password="${1:-}" ;;
        --dongle-password=*) dongle_password="${1#*=}" ;;
        *)
            echo "Usage: $0 [--logon-only | --dongle-only | --routing-only] [--dongle-password <label password>]" >&2
            exit 1
            ;;
    esac
    shift
done
if [[ "$mode" == logon ]]; then
    install_logon_script
    exit 0
fi
if [[ "$mode" == dongle ]]; then
    echo "[*] Running dongle setup..."
    configure_dongle "$dongle_password"
    exit 0
fi
[[ -d /run/systemd/system ]] || { echo "[!] ERROR: systemd must be PID 1" >&2; exit 1; }

dependencies=(curl jq iproute2 network-manager util-linux udev)
missing_dependencies=()
for package in "${dependencies[@]}"; do
    if [[ "$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)" != "install ok installed" ]]; then
        missing_dependencies+=("$package")
    fi
done
if (( ${#missing_dependencies[@]} )); then
    echo "[*] Installing missing dependencies: ${missing_dependencies[*]}"
    apt-get update
    apt-get install -y --no-upgrade --no-install-recommends "${missing_dependencies[@]}"
else
    echo "[*] All dependencies are installed; skipping apt"
fi

#
# Install Tailscale if it isn't already installed.
#
if ! command -v tailscaled >/dev/null 2>&1; then
    echo "[*] Installing Tailscale..."
    curl -fsSL https://tailscale.com/install.sh | sh
fi

#
# Routing table name. Use a drop-in because newer Kali/iproute2 packages may
# not create the legacy /etc/iproute2/rt_tables file.
#
install -d -m 0755 /etc/iproute2/rt_tables.d
printf '%s %s\n' "$LTE_TABLE" "$LTE_TABLE_NAME" \
    > "/etc/iproute2/rt_tables.d/${LTE_TABLE}-${LTE_TABLE_NAME}.conf"

#
# Address-conflict hardening. The appliance holds a customer address on
# CUSTOMER_IF and a dongle-issued address on the USB interface. By default
# Linux answers ARP for any local address on any interface, so a customer LAN
# that overlaps the dongle subnet could see this host claim a dongle-leased
# address and create a duplicate-address fault on the customer network.
# Answer only for addresses configured on the interface that received the
# request, and use that interface's own address in outgoing ARP.
#
install -d -m 0755 /etc/sysctl.d
cat > /etc/sysctl.d/90-tailscale-5g.conf <<'EOF'
net.ipv4.conf.all.arp_ignore = 1
net.ipv4.conf.default.arp_ignore = 1
net.ipv4.conf.all.arp_announce = 2
net.ipv4.conf.default.arp_announce = 2
EOF
sysctl -q -p /etc/sysctl.d/90-tailscale-5g.conf

#
# Main configuration file. Preserve operator changes on upgrades and append
# newly introduced settings with safe defaults.
#
if [[ ! -e /etc/default/tailscale-5g-routing ]]; then
cat > /etc/default/tailscale-5g-routing <<EOF
# Leave blank for automatic USB network-interface detection.
LTE_IF=""
CUSTOMER_IF="eth0"
# USB IDs (vendor:product, space separated) that identify the cellular dongle.
# Add a model here to have the manager use it; dongle-config needs a matching
# driver for LAN standardisation and reboot. Both IDs have been observed on
# TCL LinkPort IK511US units and verified with the tcl-jrd management driver.
LTE_USB_IDS="1bbb:0646 1bbb:0643"
# Client MAC NetworkManager presents on the USB router interface. The IK511
# hands the host a new random MAC after each of its reboots, and its DHCP can
# bind the lease to the first MAC it saw. "stable" derives a fixed per-profile
# MAC; leave blank to keep the device MAC.
LTE_CLONED_MAC="stable"
# Fleet-standard LAN address for the USB router. The installer sets it through
# the dongle's management API when it has the label password. Blank disables.
DONGLE_LAN_IP="10.255.254.1"

LTE_TABLE="${LTE_TABLE}"
TS_RULE_PRIORITY="${TS_RULE_PRIORITY}"
LTE_SOURCE_RULE_PRIORITY="${LTE_SOURCE_RULE_PRIORITY}"
CUSTOMER_PROBE_RULE_PRIORITY="890"
LTE_MANAGEMENT_RULE_PRIORITY="${LTE_MANAGEMENT_RULE_PRIORITY}"

TAILSCALE_PRIMARY_PEER="100.86.243.89"
# DNS-free IPv4 URL fetched through a candidate uplink before it is selected.
CANDIDATE_PROBE_URL="https://1.1.1.1/cdn-cgi/trace"
CHECK_TIMEOUT_SECONDS="8"
PING_TIMEOUT="5s"
SWITCH_SETTLE_SECONDS="5"
FAILOVER_FAILURES="3"
FAILBACK_SUCCESSES="12"
FAILED_LTE_RECOVERY_SUCCESSES="3"
MANAGEMENT_CONFLICT_POLICY="warn"
# Disconnect the TCL cellular bearer while the customer path is healthy.
# Adds connection time to failover; set to no for warm standby.
COLD_STANDBY="yes"
COLD_STANDBY_RECHECK_SECONDS="300"
COLD_STANDBY_WAKE_SECONDS="60"
STATE_DIR="/run/tailscale-5g-routing"
EOF
else
    ensure_setting()
    {
        local key="$1"
        local value="$2"
        grep -qE "^[[:space:]]*${key}=" /etc/default/tailscale-5g-routing ||
            printf '%s="%s"\n' "$key" "$value" >> /etc/default/tailscale-5g-routing
    }

    ensure_setting CUSTOMER_PROBE_RULE_PRIORITY 890
    ensure_setting CUSTOMER_IF eth0
    ensure_setting LTE_USB_IDS "1bbb:0646 1bbb:0643"
    ensure_setting DONGLE_LAN_IP 10.255.254.1
    ensure_setting LTE_MANAGEMENT_RULE_PRIORITY "$LTE_MANAGEMENT_RULE_PRIORITY"
    ensure_setting LTE_CLONED_MAC stable
    ensure_setting TAILSCALE_PRIMARY_PEER 100.86.243.89
    ensure_setting CANDIDATE_PROBE_URL https://1.1.1.1/cdn-cgi/trace
    ensure_setting CHECK_TIMEOUT_SECONDS 8
    ensure_setting PING_TIMEOUT 5s
    ensure_setting SWITCH_SETTLE_SECONDS 5
    ensure_setting FAILOVER_FAILURES 3
    ensure_setting FAILBACK_SUCCESSES 12
    ensure_setting FAILED_LTE_RECOVERY_SUCCESSES 3
    ensure_setting MANAGEMENT_CONFLICT_POLICY warn
    ensure_setting COLD_STANDBY yes
    ensure_setting COLD_STANDBY_RECHECK_SECONDS 300
    ensure_setting COLD_STANDBY_WAKE_SECONDS 60
    ensure_setting STATE_DIR /run/tailscale-5g-routing
fi

# Pin the customer profile before the manager can inspect the USB dongle.
# Without this binding, NetworkManager may attach the customer's generic
# Ethernet profile to the USB router first after a reboot.
# BEGIN INSTALL_NM_FUNCTION
migrate_simple_ifupdown_customer()
{
    local customer_if="$1" interfaces="${TAILSCALE_5G_INTERFACES_FILE:-/etc/network/interfaces}"
    local interfaces_dir="${TAILSCALE_5G_INTERFACES_DIR:-/etc/network/interfaces.d}"
    local nm_dropin_dir="${TAILSCALE_5G_NM_DROPIN_DIR:-/etc/NetworkManager/conf.d}"
    local backup managed nm_dropin
    managed="$(nmcli -g GENERAL.NM-MANAGED device show "$customer_if" 2>/dev/null || true)"
    [[ "$managed" == "yes" ]] && return 0
    if [[ "$managed" != "no" ]]; then
        echo "[!] Cannot determine whether NetworkManager manages $customer_if" >&2
        return 1
    fi

    # Fresh Kali images may still give the customer port to ifupdown. Only
    # migrate the stock two-line DHCP stanza; stop on custom configurations.
    if [[ ! -f "$interfaces" ]] ||
        ! grep -qx "allow-hotplug $customer_if" "$interfaces" ||
        ! grep -qx "iface $customer_if inet dhcp" "$interfaces" ||
        grep -RqsE "^[[:space:]]*(auto|allow-hotplug|iface)[[:space:]].*\b${customer_if}\b" \
            "$interfaces_dir" 2>/dev/null ||
        ! awk -v dev="$customer_if" '
            $1 == "iface" && $2 == dev {
                if ($3 != "inet" || $4 != "dhcp" || NF != 4) exit 1
                in_stanza=1; next
            }
            in_stanza && /^[[:space:]]+[^#[:space:]]/ { exit 1 }
            in_stanza && $1 ~ /^(auto|allow-hotplug|iface|source)$/ { in_stanza=0 }
        ' "$interfaces"; then
        echo "[!] $customer_if is unmanaged by NetworkManager; migrate its custom ifupdown configuration before installing" >&2
        return 1
    fi

    backup="${interfaces}.tailscale-5g-$(date +%Y%m%d%H%M%S).bak"
    nm_dropin="${nm_dropin_dir}/90-tailscale-customer-${customer_if}.conf"
    if [[ -e "$nm_dropin" ]]; then
        echo "[!] Refusing to overwrite existing NetworkManager configuration: $nm_dropin" >&2
        return 1
    fi
    cp -a "$interfaces" "$backup"
    echo "[*] Moving stock $customer_if DHCP configuration from ifupdown to NetworkManager (backup: $backup)"
    ifdown "$customer_if" >/dev/null 2>&1 || true
    sed -i -e "/^allow-hotplug ${customer_if}$/d" -e "/^iface ${customer_if} inet dhcp$/d" "$interfaces"
    install -d -m 0755 "$nm_dropin_dir"
    cat > "$nm_dropin" <<EOF
[device-ct-customer-${customer_if}]
match-device=interface-name:${customer_if}
managed=1
EOF
    if ! systemctl restart NetworkManager ||
       ! nmcli device set "$customer_if" managed yes ||
       [[ "$(nmcli -g GENERAL.NM-MANAGED device show "$customer_if" 2>/dev/null || true)" != "yes" ]]; then
        cp -a "$backup" "$interfaces"
        rm -f "$nm_dropin"
        systemctl restart NetworkManager || true
        ifup "$customer_if" >/dev/null 2>&1 || true
        echo "[!] NetworkManager did not take over $customer_if; restored $interfaces" >&2
        return 1
    fi
}

ensure_customer_nm_profile()
{
    local customer_if="$1" conn bound uuid dedicated="ct-customer-${1}"
    migrate_simple_ifupdown_customer "$customer_if"
    conn="$(nmcli -g GENERAL.CONNECTION device show "$customer_if" 2>/dev/null || true)"
    if [[ -z "$conn" || "$conn" == "--" ]]; then
        while IFS= read -r uuid; do
            [[ -n "$uuid" ]] || continue
            bound="$(nmcli -g connection.interface-name connection show "$uuid" 2>/dev/null || true)"
            if [[ "$bound" == "$customer_if" ]]; then
                conn="$(nmcli -g connection.id connection show "$uuid")"
                break
            fi
        done < <(nmcli -g UUID connection show)
    fi
    if [[ -n "$conn" && "$conn" != "--" ]]; then
        bound="$(nmcli -g connection.interface-name connection show "$conn" 2>/dev/null || true)"
        if [[ "$bound" != "$customer_if" ]]; then
            echo "[*] Binding customer NetworkManager profile '$conn' to $customer_if"
            nmcli connection modify "$conn" connection.interface-name "$customer_if"
        fi
        nmcli connection modify "$conn" connection.autoconnect yes \
            ipv4.ignore-auto-dns no ipv4.dns-priority -100 \
            ipv6.dns-priority -100
        nmcli device reapply "$customer_if" >/dev/null 2>&1 || true
        return 0
    fi

    if ! nmcli connection show "$dedicated" >/dev/null 2>&1; then
        echo "[*] Creating customer DHCP profile '$dedicated' bound to $customer_if"
        nmcli connection add type ethernet ifname "$customer_if" con-name "$dedicated" \
            connection.autoconnect yes ipv4.method auto ipv4.route-table 0 \
            ipv4.never-default no ipv4.ignore-auto-dns no \
            ipv4.dns-priority -100 ipv6.method auto ipv6.dns-priority -100
    fi
    bound="$(nmcli -g connection.interface-name connection show "$dedicated" 2>/dev/null || true)"
    if [[ "$bound" != "$customer_if" ]]; then
        echo "[!] Customer profile '$dedicated' is not bound to $customer_if" >&2
        return 1
    fi
    nmcli connection modify "$dedicated" connection.autoconnect yes \
        ipv4.ignore-auto-dns no ipv4.dns-priority -100 \
        ipv6.dns-priority -100
    nmcli connection up "$dedicated" ifname "$customer_if" >/dev/null ||
        { if [[ "$(cat "/sys/class/net/$customer_if/carrier" 2>/dev/null || true)" == "1" ]]; then
              echo "[!] Customer profile '$dedicated' failed to activate despite carrier" >&2
              return 1
          fi
          echo "[*] Customer profile '$dedicated' awaits cable/DHCP" >&2; }
}
# END INSTALL_NM_FUNCTION

source /etc/default/tailscale-5g-routing
ensure_customer_nm_profile "${CUSTOMER_IF:-eth0}"

#
# Main route manager.
#
# Tailscale sets SO_MARK 0x80000 (mask 0xff0000) on every socket it opens,
# before the kernel's initial route lookup. A policy rule on that mark is all
# the steering needed; no packet-marking firewall rules are involved.
#
manager_tmp="$(mktemp /usr/local/sbin/.tailscale-5g-manager.XXXXXX)"
trap 'rm -f "$manager_tmp"' EXIT
cat > "$manager_tmp" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

ROUTING_VERSION="__CT_ROUTING_VERSION__"
if [[ "${1:-}" == --version ]]; then
    printf '%s\n' "$ROUTING_VERSION"
    exit 0
fi

CONFIG_FILE="${TAILSCALE_5G_CONFIG:-/etc/default/tailscale-5g-routing}"
source "$CONFIG_FILE"

# Tailscale's native SO_MARK; present before the initial route lookup, so the
# rule works even when the main table has no default route.
TS_SOCKET_MARK="0x80000/0xff0000"
CUSTOMER_PROBE_RULE_PRIORITY="${CUSTOMER_PROBE_RULE_PRIORITY:-890}"
CANDIDATE_PROBE_URL="${CANDIDATE_PROBE_URL:-https://1.1.1.1/cdn-cgi/trace}"

STATE_FILE="${STATE_DIR}/state"
LOCK_FILE="${STATE_DIR}/manager.lock"
SYS_CLASS_NET="${TAILSCALE_5G_SYS_CLASS_NET:-/sys/class/net}"
selected="customer"
customer_failures=0
customer_successes=0
lte_failures=0
cellular_last_check=0
cellular_last_recovery=0
cellular_api_disabled=0
DONGLE_CONFIG_BIN="${DONGLE_CONFIG_BIN:-/usr/local/sbin/dongle-config}"
COLD_STANDBY="${COLD_STANDBY:-yes}"
COLD_STANDBY_RECHECK_SECONDS="${COLD_STANDBY_RECHECK_SECONDS:-300}"
COLD_STANDBY_WAKE_SECONDS="${COLD_STANDBY_WAKE_SECONDS:-60}"
LTE_RECOVERY_FAILURES="${LTE_RECOVERY_FAILURES:-3}"
LTE_RECOVERY_COOLDOWN_SECONDS="${LTE_RECOVERY_COOLDOWN_SECONDS:-300}"
LTE_RECOVERY_SETTLE_SECONDS="${LTE_RECOVERY_SETTLE_SECONDS:-3}"

log()
{
    logger -t tailscale-5g -- "$*"
    printf '[tailscale-5g] %s\n' "$*" >&2
}

delete_rule_priority()
{
    local family="$1" priority="$2"
    while ip "-$family" rule del priority "$priority" 2>/dev/null; do :; done
}

load_state()
{
    if [[ -r "$STATE_FILE" ]]; then
        # The file is root-owned under /run and contains only assignments made
        # by save_state.
        source "$STATE_FILE"
    fi

    if ip -4 rule show | grep -qE "^[[:space:]]*${TS_RULE_PRIORITY}:.*fwmark"; then
        selected="lte"
    else
        selected="customer"
    fi
}

save_state()
{
    local tmp
    tmp="$(mktemp "${STATE_DIR}/state.XXXXXX")"
    printf 'selected=%q\ncustomer_failures=%q\ncustomer_successes=%q\nlte_failures=%q\ncellular_last_check=%q\ncellular_last_recovery=%q\ncellular_api_disabled=%q\n' \
        "$selected" "$customer_failures" "$customer_successes" "$lte_failures" \
        "$cellular_last_check" "$cellular_last_recovery" "$cellular_api_disabled" > "$tmp"
    chmod 0600 "$tmp"
    mv -f "$tmp" "$STATE_FILE"
}

find_lte_iface()
{
    if [[ -n "${LTE_IF:-}" && -e "${SYS_CLASS_NET}/${LTE_IF}" ]]; then
        printf '%s\n' "$LTE_IF"
        return 0
    fi

    # Accept any vendor:product ID listed in LTE_USB_IDS. An empty list matches
    # any USB network interface other than the customer one.
    local path iface props vid pid ids
    local -a matches=()
    ids="${LTE_USB_IDS:-}"
    ids="${ids,,}"
    for path in "${SYS_CLASS_NET}"/*; do
        iface="${path##*/}"
        case "$iface" in lo|tailscale*|"$CUSTOMER_IF") continue ;; esac
        props="$(udevadm info --query=property --path="$path" 2>/dev/null || true)"
        grep -q '^ID_BUS=usb$' <<< "$props" || continue
        if [[ -n "$ids" ]]; then
            vid="$(sed -n 's/^ID_VENDOR_ID=//p' <<< "$props" | head -n 1)"
            pid="$(sed -n 's/^ID_MODEL_ID=//p' <<< "$props" | head -n 1)"
            [[ " $ids " == *" ${vid,,}:${pid,,} "* ]] || continue
        fi
        matches+=("$iface")
    done

    (( ${#matches[@]} == 1 )) || {
        log "Expected one matching USB 5G interface; found ${#matches[@]}"
        return 1
    }
    printf '%s\n' "${matches[0]}"
}

configure_nm_profile()
{
    local iface="$1" conn customer_conn bound_iface dedicated="ct-5g-${1}"
    local current_table current_mac current_dns current_autoconnect reactivate=0
    conn="$(nmcli -g GENERAL.CONNECTION device show "$iface" 2>/dev/null || true)"
    customer_conn="$(nmcli -g GENERAL.CONNECTION device show "$CUSTOMER_IF" 2>/dev/null || true)"
    bound_iface=""
    if [[ -n "$conn" && "$conn" != "--" ]]; then
        bound_iface="$(nmcli -g connection.interface-name connection show "$conn" 2>/dev/null || true)"
    fi
    # An unbound Ethernet profile can attach to the USB device first after a
    # reboot. Never turn that profile into the LTE profile: it may be the
    # customer's only DHCP profile, leaving the customer port disconnected.
    if [[ -z "$conn" || "$conn" == "--" || "$bound_iface" != "$iface" ||
          ( "$customer_conn" != "--" && "$conn" == "$customer_conn" ) ]]; then
        log "USB $iface has unbound/customer profile '${conn:---}'; using dedicated profile '$dedicated'"
        if ! nmcli connection show "$dedicated" >/dev/null 2>&1; then
            nmcli connection add type ethernet ifname "$iface" con-name "$dedicated" \
                connection.autoconnect yes ipv4.method auto \
                ipv4.route-table "$LTE_TABLE" ipv4.never-default no \
                ipv4.ignore-auto-dns yes ipv6.method disabled
        fi
        bound_iface="$(nmcli -g connection.interface-name connection show "$dedicated" 2>/dev/null || true)"
        if [[ "$bound_iface" != "$iface" ]]; then
            log "Dedicated profile '$dedicated' is not bound to $iface; refusing to activate it"
            return 1
        fi
        nmcli connection up "$dedicated" ifname "$iface" >/dev/null || return 1
        conn="$dedicated"
    fi
    current_autoconnect="$(nmcli -g connection.autoconnect connection show "$conn" 2>/dev/null || true)"
    if [[ "$current_autoconnect" != yes ]]; then
        nmcli connection modify "$conn" connection.autoconnect yes
    fi
    current_table="$(nmcli -g ipv4.route-table connection show "$conn" 2>/dev/null || true)"
    if [[ "$current_table" != "$LTE_TABLE" ]]; then
        log "Moving NetworkManager profile '$conn' routes to table $LTE_TABLE"
        nmcli connection modify "$conn" \
            ipv4.route-table "$LTE_TABLE" ipv4.never-default no \
            ipv6.route-table "$LTE_TABLE" ipv6.never-default no
        reactivate=1
    fi
    # The IK511 presents a new random host MAC after every reboot, and in IP
    # passthrough mode its DHCP binds the single carrier address to the first
    # MAC it saw. A stable client MAC keeps the lease obtainable across dongle
    # reboots instead of receiving only "wrong network" NACKs.
    if [[ -n "${LTE_CLONED_MAC:-}" ]]; then
        current_mac="$(nmcli -g 802-3-ethernet.cloned-mac-address connection show "$conn" 2>/dev/null || true)"
        if [[ "$current_mac" != "$LTE_CLONED_MAC" ]]; then
            log "Pinning NetworkManager profile '$conn' client MAC to '$LTE_CLONED_MAC'"
            nmcli connection modify "$conn" 802-3-ethernet.cloned-mac-address "$LTE_CLONED_MAC"
            reactivate=1
        fi
    fi
    # Permit the dongle's DNS only when no customer profile is active. The
    # customer's negative DNS priority excludes this server while connected;
    # if its cable is removed, the dongle resolver keeps Tailscale's control
    # plane and ordinary public-name lookups working over the LTE gateway.
    current_dns="$(nmcli -g ipv4.ignore-auto-dns connection show "$conn" 2>/dev/null || true)"
    if [[ "$current_dns" != "no" ]] ||
        [[ "$(nmcli -g ipv4.dns-priority connection show "$conn" 2>/dev/null || true)" != "100" ]]; then
        log "Setting standby DNS priority on NetworkManager profile '$conn'"
        nmcli connection modify "$conn" ipv4.ignore-auto-dns no \
            ipv4.dns-priority 100 ipv6.ignore-auto-dns yes
        reactivate=1
    fi
    if (( reactivate )); then
        nmcli connection down "$conn" >/dev/null 2>&1 || true
        sleep 2
        nmcli connection up "$conn" ifname "$iface" >/dev/null
        sleep 5
    fi
}

interface_ip()
{
    ip -4 -o addr show dev "$1" scope global 2>/dev/null |
        awk 'NR==1 {split($4,a,"/"); print a[1]}'
}

lte_gateway()
{
    ip -4 route show table "$LTE_TABLE" default dev "$1" 2>/dev/null |
        awk 'NR==1 {print $3}'
}

lte_link_ready()
{
    local iface="$1"
    [[ -n "$(interface_ip "$iface")" ]] &&
        ip -4 route show table "$LTE_TABLE" default dev "$iface" 2>/dev/null |
            grep -q '^default '
}

# The management LAN stays reachable while the TCL
# cellular bearer is disconnected; Connect/DisConnect were verified on 0646.
dongle_rpc()
{
    local method="$1" params="${2:-}" output
    if [[ -n "$params" ]]; then
        output="$(timeout 20s "$DONGLE_CONFIG_BIN" call "$method" "$params" 2>&1)" || {
            log "Dongle $method API request failed"
            return 1
        }
    else
        output="$(timeout 20s "$DONGLE_CONFIG_BIN" call "$method" 2>&1)" || {
            log "Dongle $method API request failed"
            return 1
        }
    fi
    jq -e 'has("error") | not' >/dev/null 2>&1 <<< "$output" || {
        log "Dongle $method API returned an error"
        return 1
    }
    printf '%s\n' "$output"
}

dongle_connection_state()
{
    local output
    output="$(dongle_rpc GetConnectionState)" || return 1
    jq -er '.data.ConnectionStatus | select(. == 0 or . == 1 or . == 2)' \
        <<< "$output" 2>/dev/null
}

cold_standby_quiesce()
{
    local iface="$1" force="${2:-0}" now state
    [[ "$COLD_STANDBY" == yes ]] || return 0
    (( cellular_api_disabled == 0 )) || return 0
    [[ -n "$iface" ]] && lte_link_ready "$iface" || return 0
    now="$(date +%s)"
    if [[ "$force" != 1 ]] && (( now - cellular_last_check < COLD_STANDBY_RECHECK_SECONDS )); then
        return 0
    fi
    cellular_last_check="$now"
    state="$(dongle_connection_state)" || {
        cellular_api_disabled=1
        log "Cold standby disabled for this boot: dongle state unavailable"
        return 0
    }
    if [[ "$state" == 2 ]]; then
        if dongle_rpc DisConnect '{"ReconnectFlag":0}' >/dev/null; then
            log "Cold standby disconnected cellular data; customer path remains selected"
        else
            cellular_api_disabled=1
            log "Cold standby disabled for this boot: disconnect failed"
        fi
    fi
}

cold_standby_wake()
{
    local state deadline
    [[ "$COLD_STANDBY" == yes ]] || return 0
    (( cellular_api_disabled == 0 )) || {
        log "Cannot wake cold standby: dongle API was disabled after an error; testing LTE directly"
        return 0
    }
    state="$(dongle_connection_state)" || {
        cellular_api_disabled=1
        log "Cannot wake cold standby: dongle state unavailable; testing LTE directly"
        return 0
    }
    [[ "$state" != 2 ]] || return 0
    if [[ "$state" == 0 ]]; then
        dongle_rpc Connect >/dev/null || {
            cellular_api_disabled=1
            log "Cannot wake cold standby: connect failed; testing LTE directly"
            return 0
        }
    fi
    deadline=$((SECONDS + COLD_STANDBY_WAKE_SECONDS))
    while (( SECONDS < deadline )); do
        sleep 5
        state="$(dongle_connection_state)" || {
            cellular_api_disabled=1
            log "Cannot wake cold standby: status check failed; testing LTE directly"
            return 0
        }
        if [[ "$state" == 2 ]]; then
            log "Cold standby cellular session connected"
            return 0
        fi
    done
    log "Cold standby cellular connection timed out; testing LTE directly"
    return 0
}

recover_lte()
{
    local iface="$1" now state ip_addr deadline
    (( lte_failures >= LTE_RECOVERY_FAILURES )) || return 0
    (( cellular_api_disabled == 0 )) || return 0
    [[ -n "$iface" ]] && lte_link_ready "$iface" || return 0
    now="$(date +%s)"
    (( now - cellular_last_recovery >= LTE_RECOVERY_COOLDOWN_SECONDS )) || return 0
    cellular_last_recovery="$now"
    ip_addr="$(interface_ip "$iface")"

    # A peer or control-plane outage with working mobile Internet is not a
    # reason to interrupt the cellular session. Rebind Tailscale instead.
    if timeout "${CHECK_TIMEOUT_SECONDS}s" curl -4 --interface "$ip_addr" \
        --noproxy '*' --silent --show-error --fail \
        --max-time "$CHECK_TIMEOUT_SECONDS" --output /dev/null \
        "$CANDIDATE_PROBE_URL"; then
        log "Mobile Internet works; rebinding Tailscale after $lte_failures failed checks"
        force_tailscale_rebind
        return 0
    fi

    state="$(dongle_connection_state)" || {
        log "Mobile Internet failed, but the dongle API is unavailable; retrying after cooldown"
        return 0
    }
    log "Mobile Internet failed; reconnecting cellular session (state $state)"
    if [[ "$state" != 0 ]]; then
        dongle_rpc DisConnect '{"ReconnectFlag":0}' >/dev/null || {
            log "Cellular disconnect failed; retrying after cooldown"
            return 0
        }
        sleep "$LTE_RECOVERY_SETTLE_SECONDS"
    fi
    dongle_rpc Connect >/dev/null || {
        log "Cellular connect failed; retrying after cooldown"
        return 0
    }
    deadline=$((SECONDS + COLD_STANDBY_WAKE_SECONDS))
    while (( SECONDS < deadline )); do
        state="$(dongle_connection_state)" || break
        if [[ "$state" == 2 ]]; then
            log "Cellular session reconnected; rebinding Tailscale"
            force_tailscale_rebind
            return 0
        fi
        sleep 5
    done
    log "Cellular reconnect did not complete; retrying after cooldown"
}

customer_link_ready()
{
    [[ -e "${SYS_CLASS_NET}/${CUSTOMER_IF}" ]] &&
        [[ -n "$(interface_ip "$CUSTOMER_IF")" ]] &&
        ip -4 route show table main default dev "$CUSTOMER_IF" 2>/dev/null |
            grep -q '^default '
}

refresh_management_rule()
{
    local iface="$1" gateway conflict=""
    delete_rule_priority 4 "$LTE_MANAGEMENT_RULE_PRIORITY"
    gateway="$(lte_gateway "$iface")"
    [[ -n "$gateway" ]] || return 0

    conflict="$(ip -4 route show table main match "$gateway" 2>/dev/null |
        awk '$1 != "default" {print; exit}')"
    if [[ -n "$conflict" ]]; then
        log "WARNING: customer route overlaps 5G gateway $gateway: $conflict"
        if [[ "$MANAGEMENT_CONFLICT_POLICY" == "suppress" ]]; then
            log "Suppressing 5G management rule because conflict policy is suppress"
            return 0
        fi
    fi

    ip -4 rule add priority "$LTE_MANAGEMENT_RULE_PRIORITY" \
        to "${gateway}/32" lookup "$LTE_TABLE"
}

refresh_lte_source_rule()
{
    local iface="$1" ip_addr="" existing
    if [[ -n "$iface" ]] && lte_link_ready "$iface"; then
        ip_addr="$(interface_ip "$iface")"
    fi
    existing="$(ip -N -4 rule show priority "$LTE_SOURCE_RULE_PRIORITY")"
    # Keep this rule in both modes: explicitly LTE-bound probes and reverse
    # path validation need it even when main has no default route. Ordinary
    # unbound traffic still uses the customer/main table.
    if [[ -n "$ip_addr" ]] &&
        grep -qF "from $ip_addr lookup $LTE_TABLE" <<< "$existing"; then
        return 0
    fi
    delete_rule_priority 4 "$LTE_SOURCE_RULE_PRIORITY"
    [[ -n "$ip_addr" ]] || return 0
    ip -4 rule add priority "$LTE_SOURCE_RULE_PRIORITY" \
        from "${ip_addr}/32" lookup "$LTE_TABLE"
}

cleanup_customer_probe()
{
    delete_rule_priority 4 "$CUSTOMER_PROBE_RULE_PRIORITY"
    delete_rule_priority 4 "$((CUSTOMER_PROBE_RULE_PRIORITY + 1))"
}

customer_candidate_healthy()
{
    local ip_addr result=1
    customer_link_ready || return 1
    ip_addr="$(interface_ip "$CUSTOMER_IF")"
    # A netcheck process also uses Tailscale's native mark. Give its bound
    # customer source precedence, or it could falsely qualify LTE as customer.
    ip -4 rule add priority "$CUSTOMER_PROBE_RULE_PRIORITY" \
        from "${ip_addr}/32" lookup main || return 1
    ip -4 rule add priority "$((CUSTOMER_PROBE_RULE_PRIORITY + 1))" \
        from "${ip_addr}/32" prohibit || { cleanup_customer_probe; return 1; }
    if candidate_healthy "$CUSTOMER_IF"; then result=0; fi
    cleanup_customer_probe
    return "$result"
}

select_customer()
{
    delete_rule_priority 4 "$TS_RULE_PRIORITY"
    delete_rule_priority 6 "$TS_RULE_PRIORITY"
    selected="customer"
    lte_failures=0
    log "Selected customer underlay on $CUSTOMER_IF"
}

select_lte()
{
    delete_rule_priority 4 "$TS_RULE_PRIORITY"
    delete_rule_priority 6 "$TS_RULE_PRIORITY"
    ip -4 rule add priority "$TS_RULE_PRIORITY" \
        fwmark "$TS_SOCKET_MARK" lookup "$LTE_TABLE"
    # LTE is IPv4-only. Do not let marked IPv6 sockets fall through to the
    # customer route while LTE is selected; tailscaled will retry over IPv4.
    ip -6 rule add priority "$TS_RULE_PRIORITY" \
        fwmark "$TS_SOCKET_MARK" prohibit
    selected="lte"
    lte_failures=0
    log "Selected 5G underlay in table $LTE_TABLE"
}

force_tailscale_rebind()
{
    timeout "${CHECK_TIMEOUT_SECONDS}s" tailscale debug rebind >/dev/null 2>&1 ||
        log "tailscale debug rebind unavailable or failed"
    timeout "${CHECK_TIMEOUT_SECONDS}s" tailscale debug restun >/dev/null 2>&1 || true
}

tailscale_green()
{
    local status_json ping_output health
    status_json="$(timeout "${CHECK_TIMEOUT_SECONDS}s" tailscale status --json 2>/dev/null)" || {
        log "Tailscale status command failed"
        return 1
    }
    jq -e '.BackendState == "Running"' >/dev/null 2>&1 <<< "$status_json" || {
        log "Tailscale is not Running"
        return 1
    }
    jq -e '.Self.Online == true' >/dev/null 2>&1 <<< "$status_json" || {
        log "Tailscale control plane reports this device offline"
        return 1
    }
    health="$(jq -r '(.Health // []) | join("; ")' <<< "$status_json" 2>/dev/null || true)"
    [[ -z "$health" ]] || log "Tailscale health notices: $health"

    ping_output="$(timeout "${CHECK_TIMEOUT_SECONDS}s" tailscale ping \
        --c 1 --timeout "$PING_TIMEOUT" --until-direct=false \
        "$TAILSCALE_PRIMARY_PEER" 2>&1)" || {
        log "Primary peer $TAILSCALE_PRIMARY_PEER did not respond"
        return 1
    }
    log "Primary peer reachable: ${ping_output//$'\n'/ }"
}

derp_probe_target()
{
    # "<hostname> <ipv4>" of a DERP relay from tailscaled's cached map, so the
    # probe needs no DNS. Prefer the home region Tailscale is actually using.
    local derp_map home_region
    derp_map="$(timeout "${CHECK_TIMEOUT_SECONDS}s" tailscale debug derp-map 2>/dev/null)" || return 1
    home_region="$(timeout "${CHECK_TIMEOUT_SECONDS}s" tailscale status --json 2>/dev/null |
        jq -r '.Self.Relay // empty' 2>/dev/null || true)"
    jq -r --arg home "$home_region" '
        def nodes(f): [.Regions[]? | select(f) | .Nodes[]?
            | select(.HostName != null and .IPv4 != null) | "\(.HostName) \(.IPv4)"];
        (nodes(.RegionCode == $home) + nodes(true)) | first // empty' \
        <<< "$derp_map" 2>/dev/null
}

candidate_healthy()
{
    local iface="$1" ip_addr derp_host derp_ip
    ip_addr="$(interface_ip "$iface")"
    [[ -n "$ip_addr" ]] || return 1

    # IPv4 Internet through the candidate with no DNS dependency. On a standby
    # uplink the only resolvers may be unreachable or non-recursive, and the
    # system resolver is MagicDNS, which depends on Tailscale being up. The
    # candidate's source rule (900 for LTE, 890 for customer) keeps a socket
    # bound to this address on the candidate path.
    timeout "${CHECK_TIMEOUT_SECONDS}s" curl -4 --interface "$ip_addr" \
        --silent --show-error --fail --max-time "$CHECK_TIMEOUT_SECONDS" \
        --output /dev/null "$CANDIDATE_PROBE_URL" || {
        log "Candidate $iface ($ip_addr) failed Internet probe"
        return 1
    }

    # A Tailscale relay by IP address. tailscale netcheck is not used: its
    # HTTPS fallback ignores --bind-address and reported DERP latency over the
    # other uplink while the bound path passed no traffic at all.
    read -r derp_host derp_ip < <(derp_probe_target || true)
    if [[ -z "${derp_host:-}" || -z "${derp_ip:-}" ]]; then
        log "DERP map unavailable; candidate $iface qualified on Internet probe only"
        return 0
    fi
    # --resolve pins the relay hostname to its mapped address without DNS while
    # keeping TLS SNI and certificate validation intact; relays refuse
    # handshakes made to a bare IP address.
    timeout "${CHECK_TIMEOUT_SECONDS}s" curl -4 --interface "$ip_addr" \
        --silent --show-error --fail --max-time "$CHECK_TIMEOUT_SECONDS" \
        --resolve "${derp_host}:443:${derp_ip}" \
        --output /dev/null "https://${derp_host}/derp/probe" || {
        log "Candidate $iface ($ip_addr) cannot reach DERP relay $derp_host ($derp_ip)"
        return 1
    }
}

lte_candidate_healthy()
{
    local iface="$1"
    lte_link_ready "$iface" && candidate_healthy "$iface"
}

trial_customer()
{
    select_customer
    force_tailscale_rebind
    sleep "$SWITCH_SETTLE_SECONDS"
    if tailscale_green; then
        customer_failures=0
        customer_successes=0
        log "Customer recovery accepted"
        return 0
    fi
    select_lte
    force_tailscale_rebind
    customer_successes=0
    log "Customer recovery rejected; restored 5G"
    return 1
}

main()
{
    local iface="" current_ok=0 candidate_ok=0 recovery_threshold

    mkdir -p -m 0755 "$STATE_DIR"
    exec 9>"$LOCK_FILE"
    flock -n 9 || exit 0
    cleanup_customer_probe
    trap cleanup_customer_probe EXIT
    load_state

    iface="$(find_lte_iface || true)"
    if [[ -n "$iface" ]]; then
        configure_nm_profile "$iface" || iface=""
    fi
    refresh_lte_source_rule "$iface"
    if [[ -n "$iface" ]]; then refresh_management_rule "$iface"; fi
    if [[ "$selected" == "lte" && -z "$iface" ]]; then select_customer; fi

    if tailscale_green; then current_ok=1; fi

    if [[ "$selected" == "customer" ]]; then
        if (( current_ok )); then
            customer_failures=0
            cold_standby_quiesce "$iface"
        else
            (( customer_failures += 1 ))
            log "Customer Tailscale failure $customer_failures/$FAILOVER_FAILURES"
        fi

        if (( customer_failures >= FAILOVER_FAILURES )); then
            if [[ -n "$iface" ]] && lte_link_ready "$iface" && cold_standby_wake; then
                if lte_candidate_healthy "$iface"; then
                    log "5G standby qualification succeeded"
                    select_lte
                    force_tailscale_rebind
                    sleep "$SWITCH_SETTLE_SECONDS"
                    tailscale_green || log "5G selected but end-to-end Tailscale is not yet green"
                    customer_successes=0
                else
                    # Never move Tailscale onto an unproven uplink. A registered
                    # SIM with no data session would otherwise turn a customer
                    # outage into a Tailscale outage with no automatic way back.
                    # Qualification is retried on every check while failures persist.
                    log "5G standby qualification failed; staying on customer and retrying"
                fi
            else
                log "Cannot select 5G because its link/table is unavailable"
            fi
        fi
    else
        if (( current_ok )); then
            lte_failures=0
        else
            (( lte_failures += 1 ))
        fi
        if customer_candidate_healthy; then
            candidate_ok=1
            (( customer_successes += 1 ))
        else
            customer_successes=0
        fi

        if (( current_ok )); then
            recovery_threshold="$FAILBACK_SUCCESSES"
        else
            recovery_threshold="$FAILED_LTE_RECOVERY_SUCCESSES"
        fi
        log "Customer recovery $customer_successes/$recovery_threshold; LTE green=$current_ok"
        if (( candidate_ok && customer_successes >= recovery_threshold )); then
            if trial_customer; then cold_standby_quiesce "$iface" 1; fi
        elif (( ! current_ok && ! candidate_ok )); then
            recover_lte "$iface"
        fi
    fi

    save_state
}

main "$@"
EOF

sed -i "s/__CT_ROUTING_VERSION__/${ROUTING_VERSION}/" "$manager_tmp"
bash -n "$manager_tmp"
[[ "$(bash "$manager_tmp" --version)" == "$ROUTING_VERSION" ]]
chmod 0755 "$manager_tmp"
mv -f "$manager_tmp" /usr/local/sbin/tailscale-5g-manager
trap - EXIT

#
# Manager systemd service.
#
cat > /etc/systemd/system/tailscale-5g-manager.service <<'EOF'
[Unit]
Description=Tailscale 5G route manager
After=NetworkManager.service network-online.target
Wants=NetworkManager.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tailscale-5g-manager
TimeoutStartSec=180
EOF

#
# Periodic health check.
#
cat > /etc/systemd/system/tailscale-5g-manager.timer <<'EOF'
[Unit]
Description=Check Tailscale 5G path

[Timer]
OnBootSec=30
OnUnitInactiveSec=10
AccuracySec=1
Unit=tailscale-5g-manager.service

[Install]
WantedBy=timers.target
EOF

#
# React immediately to USB router network changes.
#
cat > /etc/NetworkManager/dispatcher.d/90-tailscale-5g <<'EOF'
#!/bin/bash

case "$2" in
    up|down|dhcp4-change|connectivity-change)
        systemctl --no-block start tailscale-5g-manager.service
        ;;
esac

exit 0
EOF

chmod 0755 /etc/NetworkManager/dispatcher.d/90-tailscale-5g

#
# Dongle management tool. Drives the USB router's management API from the
# appliance shell, so no browser is needed to standardise the LAN subnet or
# reboot the dongle. Models are supported through drivers selected by USB ID;
# see "Supporting another dongle model" in the README. The admin password is
# on the device label.
#
cat > /usr/local/sbin/dongle-config <<'DONGLE_TOOL_EOF'
#!/usr/bin/env python3
"""Configure the appliance's USB cellular router (dongle) over its management API.

No GUI is needed. The dongle model is detected from the USB ID of the interface
that carries routing table 200, and a matching driver is chosen. Each driver
implements the same operations, so the installer and operators use one command
regardless of model:

  dongle-config detect                 # USB ID, driver, capabilities, gateway
  dongle-config prelogin-status        # first-use prompt and remaining attempts
  dongle-config accept-privacy         # clear first-use prompt before login
  dongle-config status
  dongle-config get-lan
  dongle-config set-lan 10.255.254.1 [--start A --end B] [--dry-run]
  dongle-config reboot
  dongle-config call <Method> [json]   # raw driver call, for exploration

Drivers implemented:
  tcl-jrd    TCL / Alcatel "jrd/webapi" JSON-RPC (LinkPort IK511 and relatives)

Adding a model: subclass Driver, set `name`, `usb_ids`, and `capabilities`,
implement the operations, and add the class to DRIVERS. Nothing else changes.

The admin password is the one on the device label. Pass it with --password,
put it in DONGLE_PASSWORD, or in the file named by --password-file
(root-only, default /etc/default/dongle-password).
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

DEFAULT_PASSWORD_FILE = "/etc/default/dongle-password"
LTE_TABLE = "200"


# --------------------------------------------------------------------------
# Driver interface
# --------------------------------------------------------------------------
class DriverError(Exception):
    pass


class Driver:
    """One dongle model family. Subclasses override the methods they support."""

    name = "abstract"
    usb_ids = ()                 # ("vvvv:pppp", ...) lower-case
    capabilities = frozenset()   # subset of {"status", "get-lan", "set-lan", "reboot", "call"}
    factory_lan = None           # e.g. "192.168.1.1", informational

    def __init__(self, gateway, source_ip="", debug=False):
        self.gateway = gateway
        self.source_ip = source_ip
        self.debug = debug

    def log(self, *parts):
        if self.debug:
            print("[debug]", *parts, file=sys.stderr)

    # --- session ---
    def probe(self):
        """Return something truthy if the device answers without a login."""
        raise DriverError(f"{self.name}: probe not implemented")

    def prelogin_status(self):
        """Return available unauthenticated login state (None if unsupported)."""
        return {"privacy_flag": None, "login_remaining": None, "locked_remaining": None}

    def accept_privacy(self):
        raise DriverError(f"{self.name}: privacy acceptance not supported")

    def login(self, password, username="admin"):
        raise DriverError(f"{self.name}: login not implemented")

    def logout(self):
        pass

    # --- operations; return plain dicts ---
    def status(self):
        raise DriverError(f"{self.name}: status not supported")

    def get_lan(self):
        """Return {"ip", "mask", "dhcp_start", "dhcp_end", "raw"}."""
        raise DriverError(f"{self.name}: get-lan not supported")

    def set_lan(self, ip, mask, dhcp_start, dhcp_end):
        raise DriverError(f"{self.name}: set-lan not supported")

    def reboot(self):
        raise DriverError(f"{self.name}: reboot not supported")

    def call(self, method, params=None):
        raise DriverError(f"{self.name}: raw calls not supported")


# --------------------------------------------------------------------------
# TCL / Alcatel "jrd/webapi" driver (LinkPort IK511 and relatives)
# --------------------------------------------------------------------------
class TclJrdDriver(Driver):
    """JSON-RPC over HTTP; params and results AES-encrypted in OpenSSL
    "Salted__" form with MD5 key derivation, exactly as the web UI does.
    Reverse engineered from IK511US firmware IK511US_WM_01.00_02."""

    name = "tcl-jrd"
    usb_ids = ("1bbb:0646", "1bbb:0643")
    capabilities = frozenset({"accept-privacy", "status", "get-lan", "set-lan", "reboot", "call"})
    factory_lan = "192.168.1.1"

    VERIFICATION_KEY = "KSDHSDFOGQ5WERYTUIQWERTYUISDFG1HJZXCVCXBN2GDSMNDHKVKFsVBNf"
    DEFAULT_PHRASE = "TCT@MiFiRouter"             # pre-login and "free" methods
    ENCRYPT_KEY = "e5dl12XYVggihggafXWf0f2YSf2Xngd1"  # UI encryptKey (nibble XOR)
    # Pre-login calls always use the default phrase. Which other methods are
    # "free" varies by product, so a call answered "method not found" is
    # retried once with the other phrase and the answer remembered.
    FREE_APIS = {"GetDeviceSt", "GetPrivacySettings", "SetPrivacySettings", "GetLoginState", "Login"}

    def __init__(self, gateway, source_ip="", debug=False):
        super().__init__(gateway, source_ip, debug)
        self.token = None
        self.phrase = self.DEFAULT_PHRASE
        self.session_phrase = None
        self._rpc_id = 0
        self._retrying = False
        self._free = set(self.FREE_APIS)

    # --- crypto helpers ---
    @staticmethod
    def _aes(plaintext_or_cipher, phrase, decrypt=False):
        cmd = ["openssl", "enc", "-aes-256-cbc", "-md", "md5", "-a", "-A", "-pass", "pass:" + phrase]
        cmd.insert(2, "-d") if decrypt else cmd.insert(2, "-salt")
        out = subprocess.run(cmd, input=plaintext_or_cipher.encode(), capture_output=True)
        if out.returncode != 0:
            raise ValueError("openssl failed")
        return out.stdout.decode("utf-8", "replace").strip()

    def _obfuscate_username(self, name):
        key = self.ENCRYPT_KEY
        chars = []
        for a, ch in enumerate(name):
            k = ord(key[a % len(key)])
            i = ord(ch)
            chars.append(chr((0xF0 & k) | ((0x0F & i) ^ (0x0F & k))))
            chars.append(chr((0xF0 & k) | ((i >> 4) ^ (0x0F & k))))
        return "".join(chars)

    @staticmethod
    def _hash_password(password, salt):
        return hashlib.pbkdf2_hmac("sha512", password.encode(), salt.encode(), 1024, 64).hex()

    @staticmethod
    def _format_str(s):
        half = len(s) // 2
        return s[half:] + s[:half]

    # --- transport ---
    def _post(self, method, body, timeout):
        url = f"http://{self.gateway}/jrd/webapi?name={method}"
        headers = {"Content-Type": "application/json",
                   "Referer": f"http://{self.gateway}/index.html",
                   "_TclRequestVerificationKey": self.VERIFICATION_KEY}
        # The Web UI omits this header until Login returns a real token.
        if self.token:
            headers["_TclRequestVerificationToken"] = self.token
        if self.source_ip:
            # urllib cannot bind a source address; curl can.
            cmd = ["curl", "-s", "-m", str(timeout), "--interface", self.source_ip]
            for k, v in headers.items():
                cmd += ["-H", f"{k}: {v}"]
            cmd += ["-d", body, url]
            try:
                out = subprocess.run(cmd, capture_output=True, check=True)
            except subprocess.CalledProcessError as exc:
                reason = {7: "could not connect", 28: "timed out"}.get(exc.returncode,
                                                                   f"curl exit {exc.returncode}")
                raise DriverError(f"Management API {reason} at {url} before login") from None
            return out.stdout.decode()
        req = urllib.request.Request(url, data=body.encode(), headers=headers)
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read().decode()

    def call(self, method, params=None, timeout=10):
        self._rpc_id += 1
        if params is None:
            params = {}
        phrase = self.DEFAULT_PHRASE if method in self._free else self.phrase
        body = json.dumps({"_": int(time.time() * 1000), "id": f"{self._rpc_id}.1",
                           "jsonrpc": "2.0", "method": method,
                           "params": self._aes(json.dumps(params, separators=(",", ":")), phrase)})
        self.log("->", method, f"(phrase={phrase[:4]}...)")
        raw = self._post(method, body, timeout)
        self.log("<-", raw[:300])
        reply = json.loads(raw)
        if "error" in reply:
            err = reply["error"]
            if str(err.get("message", "")).lower() == "method not found" and not self._retrying:
                self._retrying = True
                try:
                    if method in self._free:
                        self._free.discard(method)
                    else:
                        self._free.add(method)
                    self.log("retrying", method, "with the other phrase")
                    return self.call(method, params, timeout)
                finally:
                    self._retrying = False
            return {"error": err}
        result = reply.get("result")
        if isinstance(result, str):
            for candidate in [p for p in (phrase, self.session_phrase, self.DEFAULT_PHRASE) if p]:
                try:
                    return {"data": json.loads(self._aes(result, candidate, decrypt=True))}
                except (ValueError, json.JSONDecodeError):
                    continue
            return {"error": {"message": "undecryptable result", "raw": result}}
        return {"data": result}

    @staticmethod
    def _ok(reply, what):
        if "error" in reply:
            raise DriverError(f"{what} failed: {reply['error']}")
        return reply["data"]

    # --- session ---
    def probe(self):
        return self._ok(self.call("GetDeviceSt"), "GetDeviceSt")

    def prelogin_status(self):
        privacy = self._ok(self.call("GetPrivacySettings"), "GetPrivacySettings")
        login = self._ok(self.call("GetLoginState"), "GetLoginState")
        return {"privacy_flag": privacy.get("PrivacyFlag"),
                "login_remaining": login.get("LoginRemainingTimes"),
                "locked_remaining": login.get("LockedRemainingTime")}

    def accept_privacy(self):
        self._ok(self.call("SetPrivacySettings", {"PrivacyFlag": 1}), "SetPrivacySettings")
        privacy = self._ok(self.call("GetPrivacySettings"), "GetPrivacySettings")
        if privacy.get("PrivacyFlag") != 1:
            raise DriverError(f"SetPrivacySettings did not set PrivacyFlag: {privacy}")
        return {"privacy_flag": 1}

    def login(self, password, username="admin"):
        salt = self._ok(self.call("GetDeviceSt"), "GetDeviceSt")["Salt"]
        hashed = self._hash_password(password, salt)
        data = self._ok(self.call("Login", {"UserName": self._obfuscate_username(username),
                                             "Password": hashed}), "Login")
        token = data.get("token") or data.get("Token")
        if not token:
            raise DriverError(f"Login returned no token: {data}")
        self.token = str(token)
        self.session_phrase = self._format_str(hashed)
        self.phrase = self.session_phrase
        return data

    def logout(self):
        try:
            self.call("Logout")
        except Exception:
            pass

    # --- operations ---
    def status(self):
        out = {}
        for m in ("GetSystemInfo", "GetConnectionState", "GetLanSettings"):
            out[m] = self.call(m)
        return out

    def get_lan(self):
        raw = self._ok(self.call("GetLanSettings"), "GetLanSettings")
        return {"ip": raw.get("IPv4IPAddress"), "mask": raw.get("SubnetMask"),
                "dhcp_start": raw.get("StartIPAddress"), "dhcp_end": raw.get("EndIPAddress"),
                "raw": raw}

    def set_lan(self, ip, mask, dhcp_start, dhcp_end):
        new = dict(self.get_lan()["raw"])
        new.update({"IPv4IPAddress": ip, "SubnetMask": mask,
                    "StartIPAddress": dhcp_start, "EndIPAddress": dhcp_end})
        return self._ok(self.call("SetLanSettings", new), "SetLanSettings")

    def reboot(self):
        return self._ok(self.call("SetDeviceReboot", {}), "SetDeviceReboot")


DRIVERS = [TclJrdDriver]


# --------------------------------------------------------------------------
# Detection and CLI
# --------------------------------------------------------------------------
def detect_link(table=LTE_TABLE):
    """Return (gateway, interface, source_ip) from the cellular routing table."""
    out = subprocess.run(["ip", "-4", "route", "show", "table", table, "default"],
                         capture_output=True, text=True).stdout
    m = re.search(r"default via (\S+) dev (\S+)", out)
    if not m:
        return None, None, ""
    gateway, dev = m.group(1), m.group(2)
    addr = subprocess.run(["ip", "-4", "-o", "addr", "show", "dev", dev, "scope", "global"],
                          capture_output=True, text=True).stdout.split()
    return gateway, dev, (addr[3].split("/")[0] if len(addr) > 3 else "")


def usb_id_of(dev):
    """'vvvv:pppp' for a network interface, from udev; None if not USB."""
    if not dev:
        return None
    props = subprocess.run(["udevadm", "info", "--query=property", f"--path=/sys/class/net/{dev}"],
                           capture_output=True, text=True).stdout
    vid = re.search(r"^ID_VENDOR_ID=(\w+)$", props, re.M)
    pid = re.search(r"^ID_MODEL_ID=(\w+)$", props, re.M)
    if vid and pid:
        return f"{vid.group(1).lower()}:{pid.group(1).lower()}"
    return None


def driver_for(usb_id=None, name=None):
    if name:
        for d in DRIVERS:
            if d.name == name:
                return d
        raise SystemExit(f"Unknown driver '{name}'. Known: {', '.join(d.name for d in DRIVERS)}")
    if usb_id:
        for d in DRIVERS:
            if usb_id.lower() in d.usb_ids:
                return d
    return None


def read_password(args):
    if args.password:
        return args.password
    if os.environ.get("DONGLE_PASSWORD"):
        return os.environ["DONGLE_PASSWORD"]
    path = args.password_file or DEFAULT_PASSWORD_FILE
    if os.path.exists(path):
        with open(path) as fh:
            return fh.read().strip()
    raise SystemExit("No password: use --password, DONGLE_PASSWORD, or " + DEFAULT_PASSWORD_FILE)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--gateway", help="dongle address (default: gateway of routing table 200)")
    ap.add_argument("--source", help="local address to send from (default: the dongle interface address)")
    ap.add_argument("--driver", help="force a driver instead of detecting by USB ID")
    ap.add_argument("--password")
    ap.add_argument("--password-file")
    ap.add_argument("--username", default="admin")
    ap.add_argument("--debug", action="store_true")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("detect", help="show USB ID, driver, capabilities, and gateway as JSON")
    sub.add_parser("probe", aliases=["salt"], help="check the API answers without logging in")
    sub.add_parser("prelogin-status", help="show first-use prompt and login attempts without logging in")
    sub.add_parser("accept-privacy", help="accept the dongle first-use privacy prompt without logging in")
    sub.add_parser("login-test", help="log in and out")
    sub.add_parser("status", help="model-specific status")
    sub.add_parser("get-lan", help="LAN address and DHCP pool")
    p = sub.add_parser("set-lan", help="set LAN address and DHCP pool")
    p.add_argument("ip")
    p.add_argument("--mask", default="255.255.255.0")
    p.add_argument("--start", help="DHCP pool start (default .100)")
    p.add_argument("--end", help="DHCP pool end (default .200)")
    p.add_argument("--dry-run", action="store_true")
    sub.add_parser("reboot", help="reboot the dongle (full firmware restart)")
    c = sub.add_parser("call", help="raw driver call (after login)")
    c.add_argument("method")
    c.add_argument("params", nargs="?")
    args = ap.parse_args()

    gateway, dev, source_ip = detect_link()
    if args.gateway:
        gateway = args.gateway
    if args.source is not None:
        source_ip = args.source
    usb_id = usb_id_of(dev)
    driver_cls = driver_for(usb_id, args.driver)

    if args.cmd == "detect":
        print(json.dumps({"interface": dev, "usb_id": usb_id, "gateway": gateway,
                          "driver": driver_cls.name if driver_cls else None,
                          "capabilities": sorted(driver_cls.capabilities) if driver_cls else [],
                          "factory_lan": driver_cls.factory_lan if driver_cls else None}, indent=2))
        return
    if not gateway:
        raise SystemExit("No dongle gateway in routing table 200; pass --gateway")
    if not driver_cls:
        known = ", ".join(f"{d.name} ({'/'.join(d.usb_ids)})" for d in DRIVERS)
        raise SystemExit(f"No driver for dongle USB ID {usb_id or 'unknown'} on {dev or '?'}. "
                         f"Known: {known}. Force one with --driver, or add a driver (see README).")
    drv = driver_cls(gateway, source_ip or "", debug=args.debug)

    if args.cmd == "probe":
        try:
            print(json.dumps({"driver": drv.name, "probe": drv.probe()}, indent=2))
        except (DriverError, ValueError, json.JSONDecodeError) as exc:
            raise SystemExit(str(exc)) from None
        return

    if args.cmd == "prelogin-status":
        try:
            print(json.dumps(drv.prelogin_status(), indent=2))
        except (DriverError, ValueError, json.JSONDecodeError) as exc:
            raise SystemExit(str(exc)) from None
        return

    if args.cmd == "accept-privacy":
        try:
            print(json.dumps(drv.accept_privacy(), indent=2))
        except (DriverError, ValueError, json.JSONDecodeError) as exc:
            raise SystemExit(str(exc)) from None
        return

    try:
        drv.login(read_password(args), args.username)
    except DriverError as exc:
        raise SystemExit(str(exc)) from None
    try:
        if args.cmd == "login-test":
            print(f"login ok ({drv.name})")
        elif args.cmd == "status":
            print(json.dumps(drv.status(), indent=2))
        elif args.cmd == "get-lan":
            print(json.dumps(drv.get_lan(), indent=2))
        elif args.cmd == "call":
            print(json.dumps(drv.call(args.method, json.loads(args.params) if args.params else None), indent=2))
        elif args.cmd == "reboot":
            print(json.dumps(drv.reboot(), indent=2))
            return  # the dongle drops the session
        elif args.cmd == "set-lan":
            if "set-lan" not in drv.capabilities:
                raise SystemExit(f"{drv.name} cannot set the LAN address")
            lan = drv.get_lan()
            prefix = ".".join(args.ip.split(".")[:3])
            start = args.start or f"{prefix}.100"
            end = args.end or f"{prefix}.200"
            print("current:", json.dumps({k: lan[k] for k in ("ip", "mask", "dhcp_start", "dhcp_end")}))
            print("new:    ", json.dumps({"ip": args.ip, "mask": args.mask, "dhcp_start": start, "dhcp_end": end}))
            if args.dry_run:
                print("dry run; nothing sent")
                return
            drv.set_lan(args.ip, args.mask, start, end)
            print("Applied. The dongle will re-lease; confirm with: ip route show table 200")
            return
    except DriverError as exc:
        raise SystemExit(str(exc))
    finally:
        drv.logout()


if __name__ == "__main__":
    main()
DONGLE_TOOL_EOF

chmod 0755 /usr/local/sbin/dongle-config

install_logon_script

echo "[*] Reloading systemd..."

systemctl daemon-reload

systemctl enable tailscaled.service
systemctl enable --now tailscale-5g-manager.timer

if [[ "$mode" == full ]]; then
    systemctl restart tailscaled.service
    sleep 2
fi

systemctl start tailscale-5g-manager.service

# Standardise the dongle LAN now that the tool is installed and the manager
# has brought the USB router profile up.
if [[ "$mode" == full ]]; then configure_dongle "$dongle_password"; fi

echo
echo "============================================================"
echo " Tailscale 5G routing installation complete"
echo "============================================================"
echo
echo "Useful checks:"
echo
echo "  ip route show table main"
echo "  ip route show table ${LTE_TABLE}"
echo "  ip rule show"
echo "  journalctl -t tailscale-5g -n 50"
echo "  tailscale netcheck"
echo
