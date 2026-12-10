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

# Fresh Kali may bring eth0 up through ifupdown before NetworkManager manages
# it. The LTE installer migrates that stock configuration later in this job.
# Wait for the customer port's IPv4 address and actual default route instead.
customer_route_ready() {
    ip -4 -o addr show dev eth0 scope global 2>/dev/null | grep -q ' inet ' &&
        ip -4 route get 1.1.1.1 2>/dev/null | grep -Eq ' dev eth0([[:space:]]|$)'
}
customer_network_ready=false
for attempt in {1..36}; do
    if customer_route_ready; then
        customer_network_ready=true
        break
    fi
    sleep 5
done
if [ "$customer_network_ready" != true ]; then
    echo 'Customer Ethernet did not establish an IPv4 route within three minutes.' >&2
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
routing_version=$(bash /root/lte/install-tailscale-5g-routing.sh --version 2>/dev/null || true)
if [ "$tailscale_setup_ok" = true ] && [ -n "$routing_version" ] &&
   bash /root/lte/install-tailscale-5g-routing.sh &&
   systemctl is-active --quiet tailscale-5g-manager.timer; then
    manager_version=$(/usr/local/sbin/tailscale-5g-manager --version 2>/dev/null || true)
    if [ "$manager_version" = "$routing_version" ]; then
        # The installer may migrate eth0 into NetworkManager and restart
        # Tailscale. Let both settle before linking Nessus through Sensor Proxy.
        for attempt in {1..12}; do
            if customer_route_ready &&
               tailscale status --json 2>/dev/null | jq -e '.BackendState == "Running" and .Self.Online == true' >/dev/null; then
                lte_setup_ok=true
                break
            fi
            sleep 5
        done
    else
        echo "Routing manager version mismatch: expected $routing_version, got ${manager_version:-none}." >&2
    fi
fi
if [ "$lte_setup_ok" != true ]; then
    echo 'LTE fallback routing setup is incomplete; the first-boot job will retry.' >&2
fi

nessus_setup_ok=false
if [ "$lte_setup_ok" = true ] &&
   TENABLE_LINK_KEY="$TENABLE_LINK_KEY" /root/install-nessus.sh; then
    nessus_setup_ok=true
else
    echo 'Nessus setup is incomplete; the first-boot job will retry.' >&2
fi

# Require a matching token so the build cannot silently omit portal reports.
status_setup_ok=false
device_name=$(hostname -s)
# The same prepared USB selects this device's token from the embedded map.
status_tokens_json='{"CTDropbox1":"_ZHBZZqBlKc8M_X-wzJHBSf2daNLjCE716kX8PEm-ms","CTDropbox10":"KYgv_U7GJDHtlG_6jBQipJ5pyMSjLX4gbxAq7Qh83Hw","CTDropbox100":"06WDx49D4rBPnyl8vxqzCHllAs8tsEXekXwfs8VEFAI","CTDropbox11":"u0L3B_6Ua7cgQhK9-r6cpoHvtTLh4RuipdHuhx0IE4w","CTDropbox12":"zoY3O6U7QV6x904Xc0Aoj3yb7zqjbALvtWzOBfEXer0","CTDropbox13":"vYCcKzpntUQfPQWrjbQaa1L3tDmrHIRPSxCXQ3sTV8o","CTDropbox14":"Ox8-sR0eUQamFohiPsbc0hN486s3Pyk6YTC4bSmyU0U","CTDropbox15":"w0rruPH3FwvH4vQiTAyX_h6o8KjpdEsIiLm4pY0D55I","CTDropbox16":"rXCcumCbM54k_5KuOdouVB-699yx8-czhvqYlITj-pg","CTDropbox17":"yzNSSoIEfGAY5AIUZ8tfxrrZ0dePkBTKnuGepe8medk","CTDropbox18":"_eytrXxmAHxsTjN8jNKMGADGGDgiBC22Ui2aADUhCXQ","CTDropbox19":"qwpifyOtlEz0slvZ5pHsskGhXI6igcAlhfBm0TbC9eg","CTDropbox2":"9eXKqIW2-r6uAEjjk9HlJc1crXAm9g8pZ5xC_hMwL-g","CTDropbox20":"b97cbe747e52798e26830d0d495958ab934c5879ad45479eda3b3a3df95f4c72","CTDropbox21":"qS8UAE6kZ7pECteKpDNqg-Aq2Ptze2ti3RvnxEAtGsM","CTDropbox22":"991Jwhe90tWzAJSgkFaPGtgKiNvgCpHRLbpHIlESarY","CTDropbox23":"0tTLTHLX0nO5wfzLj-CXTcEQec_ldU5vNeHjqfbDoew","CTDropbox24":"KduTiwpyD5oY9JIEmiR6eTegD7MgtJlSheDZ08qAi4Q","CTDropbox25":"ZBPH21q-HIbikWC3TmUPAK3_egI60STBg0JKPO2Ap6g","CTDropbox26":"bOnICKWIRkONyRfWbBlKi7Au97JylGjUcy21B36fOsw","CTDropbox27":"vQvv7AAQtkAOsPKTBWpBYhHA_UA-QJsNoxRLS0MnLU8","CTDropbox28":"k-6p-N7tb5YCG2j141DpBEKNXEZWeJrgIya2BotiPX0","CTDropbox29":"z3jhmt2LQM4Uh8roiOYXuVc_HFowiLD75_yWXyvZMzI","CTDropbox3":"V0OHCJp4qbUWDaVgEVGPOLQY-H5jSrSkMlCE-SLiqrM","CTDropbox30":"-S3F-HosmiUREoKm0ygV0dA3gxNVv0KF2Ate4RSmiE0","CTDropbox31":"d2275b084df23459b0c21562a3119ad69845dffaa354bdc49a8aa953aaf66393","CTDropbox32":"vVh64czkOiuNVpaCQu3J9MvJaFcJm0gPxzDoX_bnJu8","CTDropbox33":"hxa_VN67hZCi8DDQQYbSFzMbcgIUf-OcaBPPNZGEwSg","CTDropbox34":"yqODfQRAQEpMkHVEh7i_UCN36etAXdaAuE9b0ag74l8","CTDropbox35":"I7BmpuHU28GHGJS-uoPJ8F2TwFZVEMvLyrev-9v2pdg","CTDropbox36":"Wa-FfcWcjujCSPf3dlrQuQa6lrx9-IeQPWlZt0vOs70","CTDropbox37":"o1rT0-oRiKFBxW4Huh4n093P0eK1XyKJOfFAkBeFzAk","CTDropbox38":"_0sxGao-JsO48BahMMJpW9fpMGSeSn8OLawrHvXITEI","CTDropbox39":"Pejd8TJem7oFBs3ZOQIwINNNW5vGrO8yR8WLftf4sWo","CTDropbox4":"d032423b61c2d04ea9bdf6bb4233d8d5e9c9d382319aa33d42275595a5a12ec2","CTDropbox40":"rW15eXFlKPEVHCC9yScwcJNmnfT-Osa3pd1HhTBgSy8","CTDropbox41":"8T8lZC8kx3U8HL-plSo1LFtfwK1iuBYN4-BoTlj_Af4","CTDropbox42":"KXiR2gTBoOczhhVN6po4TA5R42wTl0rHAOpYh5Bd1Xg","CTDropbox43":"yfPLlJ1_Vrh7JUIyI7XjGoxRRRawWlAd9fL7ibFz4SU","CTDropbox44":"8qm-WrVSgB2Tjxdc1rQ-KiSR68oUmav7QT6HCIh5fOo","CTDropbox45":"1MufYcOSVKLyWywEYOEKlEdISJ-qNzKciAYvV-9KvGc","CTDropbox46":"3hDoYBniKHijhiN8bELmOnTO_TKJzvyFb5NQx0-I3BY","CTDropbox47":"XT18xU2SkzdGa_z35jST_wH4zgzKWQnlRTsYXTrIewE","CTDropbox48":"B7GfNy6eXHI79FsUIXM7bXAoudfiIcrcsK8tVtqOBc8","CTDropbox49":"vmV9vIxAFJTyzPq_vU1vaUJfNKNlYz2nr9UJTamrH6s","CTDropbox5":"D8owzik4PWRXnGhovacJDQGF0IdB38obuYqqcplxivk","CTDropbox50":"2KAPFO8J1j_XPwUuMfA8zyoRkxBHkQfu4UJJJVAaGcY","CTDropbox51":"gF-XupqGJ7xcUXiW16XTBPKfRSh0jpPKiVe4Z9ArVEM","CTDropbox52":"863fxT-1U6n22HfRLX2830bmJuyU1gPD9r8V2PRcL9c","CTDropbox53":"wzLLfeuR68Unrgku552E-9AlZAevKO7OlNxzyKqrUV4","CTDropbox54":"H-DSf72FVfh7c5mN1_pLJ-mXdX3z4fUW6ZgzXGh_g0s","CTDropbox55":"AygEM5O0A3ai2OcSo2eyuMS_fBzlMlWkvtW97K2eygA","CTDropbox56":"T0n4Mu2ELpWZKqMaCVNp2-t2EPFjYqVyL1icGlC-ngU","CTDropbox57":"ziCZJx0O8kAzRXwV6e6vvtM2QdszRFPSPzCnz0dFWms","CTDropbox58":"GXGN487tYwMHt09yMIyU0uVu3gBHZywMQQkyJDQ7gOQ","CTDropbox59":"SW5iJof2dIiSLmki-dhqB7gyZZMTLCk3QxYS7r-lHbE","CTDropbox6":"_hbcpntZPooasuNgb5KPtXNTePboYvQ3gD4Kb5qvzx4","CTDropbox60":"aS10M3FeDrmpDJLBscr7VCg-fyz_nCygJs0jzV8Icgc","CTDropbox61":"R5l7xqdxgkqv8WPoOodPBbcFazVyMCQYD4c-7fs2ZiI","CTDropbox62":"RUu-0wX2muu74NXPvp7GxzqUHDQ5jtcmiCsMGkCnnPw","CTDropbox63":"gCJgT__h8Kz6S6n6J119_69KeOsTEAjEW6pes3cSdqI","CTDropbox64":"7GsTYbSHCgOWpBU_o-Tnlb4Udwe3r9pnwuhI5J2g_xQ","CTDropbox65":"uMTJSJscpEmIEZTdL6ogGrgIcJMq-pvzSqL2A_8qvws","CTDropbox66":"170eJRrPVK41PAx8kmWOk65DFCBkOAdChlWrEYklPIc","CTDropbox67":"WuLph5plrmd31Ddv4_m58rygwAp1eDtM_hyUY3zE1qQ","CTDropbox68":"H34pr-ZEfehrx1jZLQrMOkIsihjubam7WbZ2tmoldYE","CTDropbox69":"WjG55VS9i5NP38HWea7XtwSEKHfmjNgSgHNPXoBuSeE","CTDropbox7":"4PZ4FqO16xbOWUajAgfSJewnXxpX8Kzb3svq5P9k590","CTDropbox70":"W6WLA2rOF3CvlZMy57GxtLDd5uEgbP_fTwQIZ2h9Ms0","CTDropbox71":"SKZy-cXFQWSPaFcIdw_A2FlTn8m7k7im9Cq2wHI0Zp0","CTDropbox72":"1zGHnVRuFLKoJzEswHrQowvKTXxqxY5rm-rOBQlDcqw","CTDropbox73":"NtL75lX5pe6T_c4WXng-vJV6SlPHsslvDs9Pt--5NDI","CTDropbox74":"GCSN6-v6XXEk4Ai1PgVU44DZm9pfYcsfTlvxCVCbeyg","CTDropbox75":"pgdF5g6WTz_NgccI7DeV_N9qHhqpiRQN136d6KtyFG4","CTDropbox76":"JPnuHp33In31svut9K-4WezU5som4xACSGHvpjhoBFo","CTDropbox77":"e9XmMwychofZcBYPNFQQa4ygdpTzP0VXxlh-zVWFJNA","CTDropbox78":"hZmu-6tLZIYr82dbUKy91dcr6HgehNAqeIDD-VTIvIE","CTDropbox79":"RP82C-1QzRRfGinF_SfJeXU9-MVnLhUOLky6FRGM-Co","CTDropbox8":"szOpSY2vxKwRybf-xRnpvv_iqDaGd9FhlVvW6ZC25eo","CTDropbox80":"lCkJbmLkh3A8AbHFdGoL2jkUAHQHi_mAQFsPcOP1k3A","CTDropbox81":"1WtG6M2MGH3zRZwK5mHzshJLRWyN3rj-_-62_Xd3VZA","CTDropbox82":"fDK2z2mR0BWWMRCEd3uqvEVoaWz-UgEAcfSYNs9wR-8","CTDropbox83":"QeJVzjrYAkLWsMO746WTll1K06viHHi_jHd7Trs-Vcs","CTDropbox84":"fkciwsd62xeckDiwUBX-Mxj8sF5UPDSK3In0Y0ZsVN8","CTDropbox85":"s2g-WKjde6F1ScDNJJwzTkdpH0w-vvv3RS2qQo5mKKM","CTDropbox86":"_efZ13C8j3rfdWoGq0SHdNbzudiPHC1iIzvE6D7UX5o","CTDropbox87":"R8wvKPYpvCpqsLt_-Ag6wkQjcnVWYGPy_PVXfbcsAzI","CTDropbox88":"aa47HqPlEphsAf2rzKpoDA19GM1HXQnN4ljrm3FFr_Q","CTDropbox89":"G1EsmpwL8CfIf-tp8UmfeLNf_KrI85xdIokRMvQxbOs","CTDropbox9":"rCIia9fCp_r-zPkD-ptoQOxJeSTTKGbtJ7LrT4RTcOI","CTDropbox90":"7I-mAWhX5DD0RXO-GKZyuQtEAaHw-wlGfYR3b-ctIew","CTDropbox91":"7xiszFdpIStslpk_pLezW4s374-RygvxxjnflMZJ35c","CTDropbox92":"PkK5ku4VxLciHBsPxRJ2gfXhAyCKBaUCmUdIsSwrvOU","CTDropbox93":"IRHbl_XzBSbtt0cMHGrRzZ18HVC9I5UywcTqIKYbESA","CTDropbox94":"MfjHcLEHyEkR0-3H1hs9wsBWMyj_yVEW9oxJIMreNOU","CTDropbox95":"OOKAoZ3hP4Y3Kve-G0HmpHy3uYGIl0JOd8NPS4pkNdc","CTDropbox96":"BYzdl5rsQrPNVNH3rNl6DKpMbU0Ufh1g8rF7zt-UxAo","CTDropbox97":"wkarxuOUZrGIDSjdt_iE8PiFwVtgucE5xmvb7SKSmmU","CTDropbox98":"P5zdV4Bg3usM9dt7WBV8EDqJ22VhadVQAC6CJbITEm0","CTDropbox99":"g2xx3Zch-ZBFIZDD24W9h44b3jZAj64qRJ1T7UEYbS8"}'
status_token=$(jq -r --arg name "${device_name,,}" 'if type == "object" then with_entries(.key |= ascii_downcase) | .[$name] // "" else error("status tokens must be an object") end' <<< "$status_tokens_json")
if [ -n "$status_token" ]; then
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
    echo "No portal status token for $device_name; first-boot setup will retry." >&2
fi

# The Sensor Proxy uses the same per-device status token to learn whether the
# scanner is actually using wired Ethernet or LTE beneath Tailscale.
underlay_report_setup_ok=false
if [ "$status_setup_ok" = true ] &&
   bash /root/lte/install-nessus-underlay-report.sh &&
   systemctl is-active --quiet nessus-underlay-report.service; then
    underlay_report_setup_ok=true
else
    echo 'Nessus underlay reporting is incomplete; the first-boot job will retry.' >&2
fi

unset TENABLE_LINK_KEY TAILSCALE_AUTH_KEY status_token status_tokens_json

# Upgrade packages. Keep the boot job until the managed scanner is verified.
upgrade_ok=false
if sudo apt-get upgrade -y; then
    upgrade_ok=true
fi

if [ "$upgrade_ok" = true ] && [ "$tailscale_setup_ok" = true ] &&
   [ "$lte_setup_ok" = true ] && [ "$nessus_setup_ok" = true ] &&
   [ "$status_setup_ok" = true ] && [ "$underlay_report_setup_ok" = true ]; then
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
