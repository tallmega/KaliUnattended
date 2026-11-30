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

   `CT_STATUS_TOKENS_JSON` is optional. It maps each planned `CTDropboxN` hostname to a distinct token of at least 32 letters, digits, underscores, or hyphens. Configure the same mapping on the Tester Portal in `SCAN_VIEWER_DEVICE_STATUS_TOKENS_JSON` before preparing the USB. A reusable USB can then choose the right token from the hostname entered during installation. An empty map skips the portal status reporter while LTE fallback still installs.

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
6. Confirm the USB contains `E:\preseed.cfg`, `E:\deployment\deployment.env`, `E:\deployment\sensorproxy-ca.pem`, `E:\deployment\install-nessus.sh`, and `E:\deployment\lte\install-tailscale-5g-routing.sh`. Also check that `E:\boot\grub\grub.cfg` contains `Kali unattended install (hostname in installer)` and `set default=kaliunattended`. Then eject the USB in Windows. The script copies the first-boot scripts and adds an automatic UEFI boot entry that uses `/cdrom/preseed.cfg` with `auto=true priority=high`. The preseed lowers the priority to `critical` before partitioning.

The script leaves the ISO's original `simple-cdd/default.preseed` intact. You can edit your local preseed or credentials and rerun `Prepare-Usb.ps1` on the same USB. Keep the original ISO and a copy of this repository so you can prepare another USB later.

## Install each machine

1. Connect the customer Ethernet cable and leave the LTE USB modem unplugged. Boot the prepared USB in UEFI mode. A short countdown starts the **Kali unattended install (hostname in installer)** entry automatically. If you interrupt the countdown, select that entry yourself. The stock **Install** entry starts Kali's interactive installer.
2. When Kali's installer asks for the hostname, replace the suggested `CTDropbox1` with a unique name such as `CTDropbox41`, `CTDropbox57`, or `CTDropbox75`, and continue. Reuse the same USB for the next machine and enter its hostname at this installer screen. That name is used for the managed Nessus scanner in Tenable VM.
3. Leave the USB connected while installation finishes. The installer uses packages on the USB for its own kernel and the base system. Its late command downloads the current Kali archive keyring, configures `kali-rolling` on the target disk, installs the current `linux-image-amd64`, and runs `apt-get full-upgrade` there. This step requires working internet access and stops the install if it fails.
4. The machine halts when installation finishes. Remove the USB and start the machine from its internal disk, still without the LTE modem. The installed kernel is the one downloaded during that machine's installation. The first-boot script waits for NetworkManager to establish a customer connection, then installs extra tools and Tailscale. It installs the customer-primary LTE fallback manager and logon status display from `lte/` before installing Nessus and [linking it to Tenable VM through Sensor Proxy](https://docs.tenable.com/sensor-proxy/Content/LinkSensors.htm) at `canarytrap.tail92b79.ts.net:9443`. It checks the proxy's TLS certificate with the staged CA before linking, starts the Nessus service, and verifies the managed link. It does not register a standalone Nessus license or create a local Nessus user. When `CT_STATUS_TOKENS_JSON` includes this hostname, it also installs and starts the Tester Portal connectivity reporter. If setup fails, the boot job stays in place to retry on the next boot; details are kept in the root-only `/var/log/kali-firstboot.log`. An already linked scanner is not linked again. Check Tenable VM for the scanner's new ID and online status after boot.

5. **Only after provisioning completes**, check `sudo tail -n 30 /var/log/kali-firstboot.log` for `First-boot provisioning complete.` and confirm `sudo systemctl is-active tailscaled nessusd tailscale-5g-manager.timer` reports `active` for all three. Then connect the LTE USB modem. The routing manager recognizes the supported TCL LINKPORT IDs automatically and keeps customer Ethernet primary; no follow-up script is needed for basic LTE routing. Inspect `sudo journalctl -t tailscale-5g -n 50 --no-pager` and `sudo ip route show table 200` to verify modem detection and its separate routing table.

The LTE installer does not need a modem admin password while the modem is unplugged. Without that password it cannot move a factory-fresh modem from `192.168.1.0/24` to the fleet LAN `10.255.254.0/24`. The password is on the modem label, not in this repository; do not guess it. After obtaining the correct label password and connecting the modem, run `sudo bash /root/lte/install-tailscale-5g-routing.sh --dongle-only` and enter the label password when prompted to set the LAN. This matters especially if the customer LAN also uses `192.168.1.0/24`. Until the LAN is moved, verify the customer and modem networks do not overlap before relying on LTE failover. The [LTEFallbackPlan guide](https://github.com/tallmega/LTEFallbackPlan/blob/13d9ff1/README.md) has the modem and fallback checks.

Repeat these steps with the same USB. Kali's mirror is expected to change over time; only the **installed system** consults it, after the installer has loaded its matching drivers from the ISO. A future machine may need a newer Installer ISO if its hardware needs newer installer drivers or the old image can no longer upgrade cleanly. Prepare a USB from a newer full Installer ISO and test it on one machine in that case.

For later installs, refresh `deployment.env` if the Tailscale auth key or Tenable VM scanner linking key has changed, and refresh `sensorproxy-ca.pem` if the proxy CA has changed. Then rerun `Prepare-Usb.ps1` against the same USB. Reflashing the ISO is not needed for a credential or script change. If the USB still stops at the stock Kali installer menu or reports `Hostname "" was invalid`, rerun the updated script and check the UEFI entry in `boot\grub\grub.cfg` before booting again.

## Files

- `preseed_installer.cfg`: full Installer preseed template; hostname prompt, local base install, online late upgrade.
- `late-upgrade.sh`: runs inside the target system before installation finishes.
- `preseed_post.sh`: runs on first boot for application setup.
- `install-nessus.sh`: installs Nessus and links it through Sensor Proxy, following the TVSAPI scanner relink workflow.
- `lte/`: vendored LTEFallbackPlan routing, logon, and optional Tester Portal status scripts from commit `13d9ff1`; refresh these files together when that project changes.
- `Prepare-Usb.ps1`: prepares a Rufus ISO-mode USB on Windows.
- `preseed.cfg`: previous netboot preseed, retained for reference.
