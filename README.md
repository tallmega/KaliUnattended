# Repeatable Kali installs from Windows

Prepare one USB on Windows, then use it to install any number of machines. The USB runs the **full Kali Installer ISO**, whose installer kernel and driver modules match each other. Near the end of each installation, the installed system downloads the current `kali-rolling` kernel and runs a full upgrade. The next boot uses that newly installed kernel. You can keep using the USB later without rebuilding it just to follow Kali kernel updates.

The older `preseed.cfg` and netboot workflow are not used by this process. Netboot can fail when its installer kernel no longer matches the modules on a rolling mirror.

**Keep the LTE USB modem disconnected until the Kali install and first-boot provisioning have fully completed.** A connected modem can become the default route before the customer Ethernet connection is ready. The first-boot script now refuses to proceed when it detects the supported modem during provisioning.

## Prepare the USB once

Do this on a Windows computer with this repository, Rufus, and an 8 GB or larger USB drive. **Writing the ISO erases the USB.** The eventual Kali installation also erases the first NVMe disk selected by the preseed.

1. Download the **Installer** amd64 ISO from [Kali's official download page](https://www.kali.org/get-kali/). Choose Installer rather than NetInstaller or Live.
2. Insert the USB, open Rufus, select that USB under **Device**, select the downloaded ISO under **Boot selection**, and click **Start**. If Rufus asks between **ISO Image mode** and **DD Image mode**, choose **ISO Image mode**; the preparation script needs to edit files on the USB. Confirm the USB erase prompt and wait until Rufus finishes.
3. In File Explorer, note the USB drive letter (for example, `E:`). Check that the drive contains `E:\simple-cdd\default.preseed`, `E:\boot\grub\grub.cfg`, `E:\install.amd\vmlinuz`, and `E:\install.amd\initrd.gz`, replacing `E:` with your drive letter. These are the files `Prepare-Usb.ps1` expects; if they are missing, check that you used the full amd64 Installer ISO in ISO Image mode.
4. Open this repository folder in File Explorer, type `powershell` in the address bar, and press Enter. Create the two local configuration files:

   ```powershell
   Copy-Item .\preseed_installer.cfg .\preseed_installer.local.cfg
   Copy-Item .\deployment.env.example .\deployment.env
   notepad .\preseed_installer.local.cfg
   notepad .\deployment.env
   ```

  In `preseed_installer.local.cfg`, replace both `changeme` password placeholders with the same Kali user password. Review the `partman/early_command` disk selection: it takes the first `/dev/nvme` disk and **erases it during installation**. Change that command if your intended target is different. If you already have a local preseed, add the Nessus, Sensor Proxy CA, and `lte/` copy and permission lines from the updated template while retaining your password and disk choice. In `deployment.env`, set the current 64-character **Tenable VM scanner linking key** and the Tailscale auth key. Get the scanner linking key from Tenable VM under **Settings → Sensors → Linked Scanners → Add Nessus Scanner**. Keep each value inside single quotes, and remove any old `ACTIVATION_CODE_*` entries from an existing local file. These files are ignored by Git. The password and deployment values are copied to the USB in plaintext; the deployment values also reach the installed system until first-boot setup succeeds.

   The per-device Tester Portal status tokens for `CTDropbox1` through `CTDropbox100` are embedded in `preseed_post.sh` and already registered on the portal. `Prepare-Usb.ps1` validates the complete map and copies the setup script to the USB unchanged. Prepare the USB once, then use it to build ten devices with different hostnames; each selects its own token during first boot. USB preparation does not contact the portal. A hostname outside the map leaves first-boot provisioning incomplete and logs the missing hostname. The private repository and USB both contain these tokens.

   Copy the public Sensor Proxy CA certificate from canarytrap into this repository folder. From a PowerShell session with SSH access to `ubuntu@canarytrap`, run:

   ```powershell
   ssh ubuntu@canarytrap 'sudo -n cat /root/sensorproxy-cert/ca.pem' | Out-File -Encoding ascii .\sensorproxy-ca.pem
   ```

   The CA file is also ignored by Git. It is the same CA used by the existing CTDropbox scanners in TVSAPI's Sensor Proxy deployment. Check that the scanner's tailnet policy permits TCP 9443 to `canarytrap.tail92b79.ts.net`.
5. Run the script from the same PowerShell window, replacing `E:\` with your USB drive root:

   ```powershell
   .\Prepare-Usb.ps1 -UsbRoot 'E:\'
   ```

   Wait for `USB prepared at E:\` before removing the drive. If PowerShell blocks local scripts, run `Set-ExecutionPolicy -Scope Process Bypass` in that window, then retry the command. This policy change lasts only for that PowerShell process.
6. Confirm the USB contains `E:\preseed.cfg`, `E:\deployment\deployment.env`, `E:\deployment\sensorproxy-ca.pem`, `E:\deployment\install-nessus.sh`, `E:\deployment\lte\install-tailscale-5g-routing.sh`, and `E:\deployment\lte\install-nessus-underlay-report.sh`. Also check that `E:\boot\grub\grub.cfg` contains `Kali unattended install (hostname in installer)` and `set default=kaliunattended`. Then eject the USB in Windows. The script copies the first-boot scripts and adds an automatic UEFI boot entry that uses `/cdrom/preseed.cfg` with `auto=true priority=high`. The preseed lowers the priority to `critical` before partitioning.

The script leaves the ISO's original `simple-cdd/default.preseed` intact. You can edit your local preseed or credentials and rerun `Prepare-Usb.ps1` on the same USB. Keep the original ISO and a copy of this repository so you can prepare another USB later.

## Install each machine

1. Connect the customer Ethernet cable and leave the LTE USB modem unplugged. Boot the prepared USB in UEFI mode. A short countdown starts the **Kali unattended install (hostname in installer)** entry automatically. If you interrupt the countdown, select that entry yourself. The stock **Install** entry starts Kali's interactive installer.
2. When Kali's installer asks for the hostname, replace the suggested `CTDropbox1` with a unique name such as `CTDropbox41`, `CTDropbox57`, or `CTDropbox75`, and continue. Reuse the same USB for the next machine and enter its hostname at this installer screen. That name is used for the managed Nessus scanner in Tenable VM.
3. Leave the USB connected while installation finishes. The installer uses packages on the USB for its own kernel and the base system. Its late command downloads the current Kali archive keyring, configures `kali-rolling` on the target disk, installs the current `linux-image-amd64`, and runs `apt-get full-upgrade` there. This step requires working internet access and stops the install if it fails.
4. The machine halts when installation finishes. Remove the USB and start the machine from its internal disk, still without the LTE modem. The installed kernel is the one downloaded during that machine's installation. The first-boot script waits for an IPv4 address and default route through customer `eth0`, whether `ifupdown` or NetworkManager initially controls it. It installs extra tools and Tailscale, then installs the customer-primary LTE fallback manager and logon status display from `lte/`. The routing installer migrates a stock Kali `eth0` DHCP stanza from `ifupdown` to NetworkManager, backing up `/etc/network/interfaces`; a custom stanza requires manual migration and leaves provisioning incomplete. It skips apt when its dependencies are already installed, and requests only missing packages without upgrades. First boot waits for the customer route and Tailscale to recover after this step, then installs Nessus and [links it to Tenable VM through Sensor Proxy](https://docs.tenable.com/sensor-proxy/Content/LinkSensors.htm) at `canarytrap.tail92b79.ts.net:9443`. It checks the proxy's TLS certificate with the staged CA before linking, starts the Nessus service, and verifies the managed link. It does not register a standalone Nessus license or create a local Nessus user. It also installs the Tester Portal connectivity reporter using this hostname's token. After the token is configured, it starts the upstream underlay reporter, which sends the scanner's wired, mobile, or unknown path to Sensor Proxy using that token and the staged CA. The reporter only reads network state and does not change Nessus settings or restart Nessus. If setup fails, the boot job stays in place to retry on the next boot; details are kept in the root-only `/var/log/kali-firstboot.log`. An already linked scanner is not linked again. Check Tenable VM for the scanner's new ID and online status after boot.

   Routing release `2026.11.30.2` validates a complete manager script before replacing the installed one atomically. First boot checks that the installed manager reports the same version as the staged installer before it proceeds to Nessus.

5. **Only after provisioning completes**, check `sudo tail -n 30 /var/log/kali-firstboot.log` for `First-boot provisioning complete.` and confirm `sudo systemctl is-active tailscaled nessusd tailscale-5g-manager.timer ctdropbox-status.timer nessus-underlay-report.service` reports `active` for all five. Compare `sudo bash /root/lte/install-tailscale-5g-routing.sh --version` with `sudo /usr/local/sbin/tailscale-5g-manager --version`; both should report `2026.11.30.2`. Check `sudo journalctl -u ctdropbox-status.service -n 20 --no-pager` for the first portal report and `sudo journalctl -u nessus-underlay-report.service -n 20 --no-pager` for the Sensor Proxy underlay report. Both retry temporary delivery failures. Then connect the LTE USB modem. The routing manager recognizes the supported TCL LINKPORT IDs automatically and keeps customer Ethernet primary; no follow-up script is needed for basic LTE routing. Inspect `sudo journalctl -t tailscale-5g -n 50 --no-pager` and `sudo ip route show table 200` to verify modem detection and its separate routing table.

The LTE installer does not need a modem admin password while the modem is unplugged. Without that password it cannot move a factory-fresh modem from `192.168.1.0/24` to the fleet LAN `10.255.254.0/24`. The password is on the modem label, not in this repository; do not guess it. After obtaining the correct label password and connecting the modem, run `sudo bash /root/lte/install-tailscale-5g-routing.sh --dongle-only` and enter the label password when prompted to set the LAN. The helper can accept the dongle's first-use privacy prompt before login when a password is supplied. This matters especially if the customer LAN also uses `192.168.1.0/24`. Until the LAN is moved, verify the customer and modem networks do not overlap before relying on LTE failover. The manager keeps customer DNS exclusive while `eth0` is active and uses dongle DNS only when the customer connection is absent. When LTE is selected and both Tailscale and the customer path are unhealthy, the manager tests mobile Internet after three failed checks. It rebinds Tailscale if mobile Internet works; otherwise it reconnects the cellular session and waits at least 300 seconds before another recovery attempt. On an already installed device, `sudo bash /root/lte/install-tailscale-5g-routing.sh --routing-only` updates routing and DNS profiles without restarting Tailscale or changing the dongle LAN; the first DNS profile update can briefly reconnect the cellular interface. The [LTEFallbackPlan guide](https://github.com/tallmega/LTEFallbackPlan/blob/82243a9/README.md) has the modem and fallback checks.

Running only `install-tailscale-5g-routing.sh` on an existing device installs routing but does not install the portal reporter. The full USB build installs both using the registered per-device token. The updated reporter can identify a customer path from Tailscale's marked IPv4 route even on an older device without the fallback manager; it reports an unknown path when that route is ambiguous. The manager considers Tailscale healthy only when its backend is running, the control plane reports the device online, and the primary peer responds.

Repeat these steps with the same USB. Kali's mirror is expected to change over time; only the **installed system** consults it, after the installer has loaded its matching drivers from the ISO. A future machine may need a newer Installer ISO if its hardware needs newer installer drivers or the old image can no longer upgrade cleanly. Prepare a USB from a newer full Installer ISO and test it on one machine in that case.

For later installs, refresh `deployment.env` if the Tailscale auth key or Tenable VM scanner linking key has changed, and refresh `sensorproxy-ca.pem` if the proxy CA has changed. Then rerun `Prepare-Usb.ps1` against the same USB. Reflashing the ISO is not needed for a credential or script change. If the USB still stops at the stock Kali installer menu or reports `Hostname "" was invalid`, rerun the updated script and check the UEFI entry in `boot\grub\grub.cfg` before booting again.

## Files

- `preseed_installer.cfg`: full Installer preseed template; hostname prompt, local base install, online late upgrade.
- `late-upgrade.sh`: runs inside the target system before installation finishes.
- `preseed_post.sh`: runs on first boot for application setup.
- `install-nessus.sh`: installs Nessus and links it through Sensor Proxy, following the TVSAPI scanner relink workflow.
- `lte/`: LTEFallbackPlan routing, Tester Portal status, and read-only underlay reporting scripts through commit `fc41761`; `lte/deployments/2026.11.30.2.yaml` is the upstream fleet snapshot and is not run by the USB build.
- `Prepare-Usb.ps1`: prepares a Rufus ISO-mode USB on Windows.
- `preseed.cfg`: previous netboot preseed, retained for reference.
