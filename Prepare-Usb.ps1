# Run after Rufus writes the official amd64 Installer ISO in ISO Image mode.
param(
    [Parameter(Mandatory = $true)]
    [string]$UsbRoot,
    [string]$PreseedPath = (Join-Path $PSScriptRoot 'preseed_installer.local.cfg'),
    [string]$SecretsPath = (Join-Path $PSScriptRoot 'deployment.env'),
    [string]$SensorProxyCaPath = (Join-Path $PSScriptRoot 'sensorproxy-ca.pem')
)

$ErrorActionPreference = 'Stop'
function Convert-ToLf([string]$value) {
    return $value.Replace("`r`n", "`n").Replace("`r", "`n")
}

$root = (Resolve-Path -LiteralPath $UsbRoot).Path
$defaultPreseed = Join-Path $root 'simple-cdd/default.preseed'
$grubConfig = Join-Path $root 'boot/grub/grub.cfg'
$installerKernel = Join-Path $root 'install.amd/vmlinuz'
$installerInitrd = Join-Path $root 'install.amd/initrd.gz'
$required = @($defaultPreseed, $grubConfig, $installerKernel, $installerInitrd, $PreseedPath, $SecretsPath, $SensorProxyCaPath)
foreach ($path in $required) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Missing $path. Check the full amd64 Installer ISO and the local deployment files."
    }
}

$preseed = Convert-ToLf ([System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $PreseedPath).Path))
$secrets = Convert-ToLf ([System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $SecretsPath).Path))
$sensorProxyCa = Convert-ToLf ([System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $SensorProxyCaPath).Path))
if ($sensorProxyCa -notmatch '-----BEGIN CERTIFICATE-----[\s\S]+-----END CERTIFICATE-----' -or
    $sensorProxyCa -match '-----BEGIN (?:[A-Z ]* )?PRIVATE KEY-----') {
    throw 'SensorProxyCaPath must contain the public Sensor Proxy CA certificate and no private key.'
}
# Older local preseeds set an empty hostname. Supply a valid default, then
# clear its seen flag so netcfg asks for the hostname inside the installer.
$preseed = [regex]::Replace($preseed, '(?m)^d-i netcfg/(?:get_hostname|hostname) (?:string[ \t]*(?:CTDropbox1|CTDropbox)?|seen false[ \t]*)\n', '')
if ($preseed -match '(?m)^d-i netcfg/(?:get_hostname|hostname)\s') {
    throw 'Remove custom netcfg hostname settings from the preseed; the installer asks for the hostname.'
}
$preseed = "d-i netcfg/get_hostname string CTDropbox1`nd-i netcfg/get_hostname seen false`n" + $preseed.TrimStart()
$partmanStart = 'd-i partman/early_command string \'
if (-not $preseed.Contains('debconf-set debconf/priority critical')) {
    if (-not $preseed.Contains($partmanStart)) {
        throw 'The selected preseed is missing the partman early command.'
    }
    $preseed = $preseed.Replace($partmanStart, "$partmanStart`n    debconf-set debconf/priority critical; \`n")
}
$password = [regex]::Match($preseed, '(?m)^d-i passwd/user-password password (.+)$').Groups[1].Value.Trim()
$passwordAgain = [regex]::Match($preseed, '(?m)^d-i passwd/user-password-again password (.+)$').Groups[1].Value.Trim()
if (-not $password -or $password -eq 'changeme' -or $password -ne $passwordAgain) {
    throw 'Set the same non-default Kali user password in both lines of your local preseed copy.'
}
foreach ($setting in @('d-i apt-setup/use_mirror boolean false', 'd-i pkgsel/upgrade select none', 'in-target /bin/sh /root/late-upgrade.sh', 'cp /cdrom/deployment/install-nessus.sh /target/root/install-nessus.sh', 'cp /cdrom/deployment/sensorproxy-ca.pem /target/etc/nessus-sensor-proxy-ca.pem', 'cp /cdrom/deployment/lte/install-tailscale-5g-routing.sh /target/root/lte/install-tailscale-5g-routing.sh', 'cp /cdrom/deployment/lte/install-ctdropbox-status.sh /target/root/lte/install-ctdropbox-status.sh', 'cp /cdrom/deployment/lte/ctdropbox-status.py /target/root/lte/ctdropbox-status.py', 'cp /cdrom/deployment/lte/install-nessus-underlay-report.sh /target/root/lte/install-nessus-underlay-report.sh', 'cp /cdrom/deployment/lte/nessus-underlay-report.py /target/root/lte/nessus-underlay-report.py', 'cp /cdrom/deployment/lte/nessus-underlay-report.service /target/root/lte/nessus-underlay-report.service')) {
    if (-not $preseed.Contains($setting)) {
        throw "The selected preseed is missing: $setting"
    }
}
foreach ($name in @('TENABLE_LINK_KEY', 'TAILSCALE_AUTH_KEY')) {
    if ($secrets -notmatch "(?m)^$name='[^']+'[ \t]*$") {
        throw "Set $name as a single-quoted value in deployment.env."
    }
}
if ($secrets -match 'replace-me') {
    throw 'Replace every placeholder in deployment.env before preparing the USB.'
}
if ($secrets -notmatch "(?m)^TENABLE_LINK_KEY='[A-Za-z0-9]{64}'[ \t]*$") {
    throw 'TENABLE_LINK_KEY must be the current 64-character Tenable VM scanner linking key.'
}
$postScriptText = Convert-ToLf ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'preseed_post.sh')))
$embeddedTokens = [regex]::Match($postScriptText, "(?m)^status_tokens_json='([^']+)'[ \t]*$")
if (-not $embeddedTokens.Success) {
    throw 'preseed_post.sh must contain the CTDropbox1-100 status token map.'
}
try {
    $statusTokens = $embeddedTokens.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop
} catch {
    throw 'preseed_post.sh contains invalid status token JSON.'
}
if ($statusTokens -isnot [pscustomobject] -or @($statusTokens.PSObject.Properties).Count -ne 100) {
    throw 'preseed_post.sh must contain exactly 100 device status tokens.'
}
foreach ($number in 1..100) {
    $token = $statusTokens.PSObject.Properties["CTDropbox$number"].Value
    if ($token -isnot [string] -or $token -notmatch '^[A-Za-z0-9_-]{32,}$') {
        throw "preseed_post.sh is missing a valid status token for CTDropbox$number."
    }
}

$needle = 'preseed/file=/cdrom/simple-cdd/default.preseed'
$replacement = 'auto=true priority=critical preseed/file=/cdrom/preseed.cfg'
$grubText = [System.IO.File]::ReadAllText($grubConfig)
if (-not $grubText.Contains($needle) -and -not $grubText.Contains($replacement)) {
    throw "Expected boot parameter was not found in $grubConfig; this ISO layout needs review."
}
$blockStart = '# BEGIN KaliUnattended UEFI entry'
$blockEnd = '# END KaliUnattended UEFI entry'
if ($grubText.Contains($blockStart) -ne $grubText.Contains($blockEnd)) {
    throw "Incomplete KaliUnattended boot entry in $grubConfig. Restore the original ISO files before retrying."
}
if ($grubText.Contains($blockStart) -and $grubText.IndexOf($blockEnd, $grubText.IndexOf($blockStart)) -lt 0) {
    throw "Malformed KaliUnattended boot entry in $grubConfig. Restore the original ISO files before retrying."
}

$utf8 = [System.Text.UTF8Encoding]::new($false)

$customGrub = @'
# BEGIN KaliUnattended UEFI entry
menuentry 'Kali unattended install (hostname in installer)' --id=kaliunattended {
    linux /install.amd/vmlinuz net.ifnames=0 auto=true priority=high preseed/file=/cdrom/preseed.cfg simple-cdd/profiles=kali desktop=xfce vga=788 --- quiet
    initrd /install.amd/initrd.gz
}
set default=kaliunattended
set timeout_style=countdown
set timeout=2
# END KaliUnattended UEFI entry
'@

[System.IO.File]::WriteAllText((Join-Path $root 'preseed.cfg'), $preseed.Trim() + "`n", $utf8)

$deployment = Join-Path $root 'deployment'
New-Item -ItemType Directory -Path $deployment -Force | Out-Null
foreach ($name in @('late-upgrade.sh', 'preseed_post.sh', 'install-nessus.sh', 'logon-script.sh')) {
    $scriptText = if ($name -eq 'preseed_post.sh') { $postScriptText } else {
        Convert-ToLf ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot $name)))
    }
    [System.IO.File]::WriteAllText((Join-Path $deployment $name), $scriptText, $utf8)
}
$lteDeployment = Join-Path $deployment 'lte'
New-Item -ItemType Directory -Path $lteDeployment -Force | Out-Null
foreach ($name in @('install-tailscale-5g-routing.sh', 'install-ctdropbox-status.sh', 'ctdropbox-status.py', 'install-nessus-underlay-report.sh', 'nessus-underlay-report.py', 'nessus-underlay-report.service')) {
    $scriptText = Convert-ToLf ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "lte/$name")))
    [System.IO.File]::WriteAllText((Join-Path $lteDeployment $name), $scriptText, $utf8)
}
$usbSecrets = [regex]::Replace($secrets, '(?m)^CT_STATUS_TOKENS_JSON=.*(?:\n|$)', '')
[System.IO.File]::WriteAllText((Join-Path $deployment 'deployment.env'), $usbSecrets.TrimEnd() + "`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $deployment 'sensorproxy-ca.pem'), $sensorProxyCa.TrimEnd() + "`n", $utf8)

$configFiles = @(Get-ChildItem -LiteralPath (Join-Path $root 'boot/grub') -Filter '*.cfg' -File -Recurse)
$isolinux = Join-Path $root 'isolinux'
if (Test-Path -LiteralPath $isolinux -PathType Container) {
    $configFiles += @(Get-ChildItem -LiteralPath $isolinux -Filter '*.cfg' -File -Recurse)
}
foreach ($file in $configFiles) {
    $text = [System.IO.File]::ReadAllText($file.FullName)
    # Undo the boot-parameter replacement made by earlier script versions.
    if ($text.Contains($replacement)) {
        [System.IO.File]::WriteAllText($file.FullName, $text.Replace($replacement, $needle), $utf8)
    }
}
if ($grubText.Contains($blockStart)) {
    $start = $grubText.IndexOf($blockStart)
    $endMarker = $grubText.IndexOf($blockEnd, $start)
    if ($endMarker -lt 0) {
        throw "Malformed KaliUnattended boot entry in $grubConfig. Restore the original ISO files before retrying."
    }
    $end = $endMarker + $blockEnd.Length
    $grubText = $grubText.Remove($start, $end - $start)
}
$grubText = (Convert-ToLf $grubText).Replace($replacement, $needle).TrimEnd() + "`n`n" + $customGrub.Trim() + "`n"
[System.IO.File]::WriteAllText($grubConfig, $grubText, $utf8)

Write-Host "USB prepared at $root. UEFI boots the installer automatically; enter a unique hostname when Kali asks."
