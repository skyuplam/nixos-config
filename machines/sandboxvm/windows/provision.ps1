<#
.SYNOPSIS
  One-time provisioning of the Windows sandbox golden image.

.DESCRIPTION
  Run once, as Administrator, inside the Windows VM while preparing the
  golden image (see README.md). It configures the guest so that, on every
  boot under machines/sandboxvm/windows-guest.nix:

    * the network uses the static address enforced on the host bridge port;
    * the pinned SSH host key is copied in from the read-only
      `sandbox-hostkey` virtiofs share, checked against the pinned public
      key, and the share is unmounted again before sshd starts (fail closed:
      no valid key, no sshd);
    * a non-administrator `pi-agent` (or `-AgentUser`) account accepts only
      the given SSH key;
    * the `sandbox-input`, `sandbox-pi` and `sandbox-gcloud` shares are
      mounted as I:, P: and G:.

  Prerequisites (install before running): virtio-win guest tools (NetKVM,
  viostor, viofs drivers and the VirtIO-FS service), WinFsp with the "Core"
  feature, Git for Windows (pi's bash tool needs it), Node.js LTS and
  Google Cloud CLI (gcloud).

  The script never receives or stores a private key or a password. It ends
  by deleting any SSH host key so none is baked into the image.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$')][string]$GuestAddress,
  [Parameter(Mandatory)][ValidateRange(8, 30)][int]$PrefixLength,
  [Parameter(Mandatory)][ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$')][string]$HostAddress,
  [Parameter(Mandatory)][ValidatePattern('^([0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}$')][string]$MacAddress,
  [Parameter(Mandatory)][ValidatePattern('^ssh-ed25519 [A-Za-z0-9+/=]+( .*)?$')][string]$AgentAuthorizedKey,
  [Parameter(Mandatory)][ValidatePattern('^ssh-ed25519 [A-Za-z0-9+/=]+( .*)?$')][string]$PinnedHostPublicKey,
  [Parameter(Mandatory)][ValidateRange(1, 4294967294)][long]$HostOwnerUid,
  [Parameter(Mandatory)][ValidateRange(1, 4294967294)][long]$HostOwnerGid,
  [ValidatePattern('^[a-z][a-z0-9_-]{0,19}$')][string]$AgentUser = 'pi-agent',
  [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$')][string[]]$DnsServers = @('1.1.1.1', '9.9.9.9')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this script as Administrator.' }

$sandboxDir = Join-Path $env:ProgramData 'sandboxvm'
$sshDir = Join-Path $env:ProgramData 'ssh'
$winfspBin = Join-Path ${env:ProgramFiles(x86)} 'WinFsp\bin'
$virtiofsExe = Join-Path $env:ProgramFiles 'Virtio-Win\VioFS\virtiofs.exe'
$gitBashExe = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
$gitExe = Join-Path $env:ProgramFiles 'Git\cmd\git.exe'

foreach ($p in @((Join-Path $winfspBin 'launchctl-x64.exe'), (Join-Path $winfspBin 'fsreg.bat'), $virtiofsExe, $gitBashExe, $gitExe)) {
  if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "Missing prerequisite: $p" }
}

# Restrict a file or directory to SYSTEM and Administrators only.
function Set-AdminOnlyAcl([string]$Path) {
  $acl = New-Object System.Security.AccessControl.DirectorySecurity
  if (Test-Path -LiteralPath $Path -PathType Leaf) { $acl = New-Object System.Security.AccessControl.FileSecurity }
  $acl.SetAccessRuleProtection($true, $false)
  foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
    $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
    $inherit = if ($acl -is [System.Security.AccessControl.DirectorySecurity]) { 'ContainerInherit,ObjectInherit' } else { 'None' }
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', $inherit, 'None', 'Allow')))
  }
  $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')))
  Set-Acl -LiteralPath $Path -AclObject $acl
}

# Normalize MAC for boot-time NIC matching. Static IPv4 is applied in
# boot.ps1 rather than here because Windows ties static IP config to a NIC's
# PCI slot, which differs between QEMU (image build) and Cloud Hypervisor.
$mac = ($MacAddress -replace ':', '-').ToUpperInvariant()

# --- Agent account: non-admin, random password nobody knows ---------------
$existingUser = Get-LocalUser -Name $AgentUser -ErrorAction SilentlyContinue
if ($existingUser) {
  if (Get-LocalGroupMember -Group (Get-LocalGroup -SID 'S-1-5-32-544') | Where-Object { $_.SID -eq $existingUser.SID }) {
    throw "$AgentUser must not be an Administrator"
  }
}
$bytes = New-Object byte[] 48
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$pw = ConvertTo-SecureString ([Convert]::ToBase64String($bytes)) -AsPlainText -Force
if ($existingUser) {
  Set-LocalUser -Name $AgentUser -Password $pw -PasswordNeverExpires $true
} else {
  New-LocalUser -Name $AgentUser -Password $pw -PasswordNeverExpires -AccountNeverExpires -Description 'Sandbox coding agent' | Out-Null
}
$agentAccount = Get-LocalUser -Name $AgentUser
$agentSid = $agentAccount.SID
$usersGroup = Get-LocalGroup -SID 'S-1-5-32-545'
if (-not (Get-LocalGroupMember -Group $usersGroup | Where-Object { $_.SID -eq $agentSid })) {
  Add-LocalGroupMember -Group $usersGroup -Member $agentAccount
}
if (Get-LocalGroupMember -Group (Get-LocalGroup -SID 'S-1-5-32-544') | Where-Object { $_.SID -eq $agentSid }) {
  throw "$AgentUser must not be an Administrator"
}
$pw = $null; [Array]::Clear($bytes, 0, $bytes.Length)

# --- OpenSSH server ------------------------------------------------------
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
if ($cap.State -ne 'Installed') { Add-WindowsCapability -Online -Name $cap.Name | Out-Null }
Stop-Service sshd -ErrorAction SilentlyContinue
# Started only by the boot task, after the pinned host key is in place.
Set-Service -Name sshd -StartupType Manual

New-Item -ItemType Directory -Force -Path $sshDir, $sandboxDir | Out-Null
# The boot task copies the host key here; it must inherit an admin-only ACL.
Set-AdminOnlyAcl $sshDir
Set-AdminOnlyAcl $sandboxDir

$authKeys = Join-Path $sshDir 'agent_authorized_keys'
Set-Content -LiteralPath $authKeys -Value $AgentAuthorizedKey -Encoding ascii
Set-AdminOnlyAcl $authKeys

Set-Content -LiteralPath (Join-Path $sshDir 'sshd_config') -Encoding ascii -Value @"
AddressFamily inet
HostKey __PROGRAMDATA__/ssh/ssh_host_ed25519_key
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers $AgentUser
AuthorizedKeysFile __PROGRAMDATA__/ssh/agent_authorized_keys
AllowAgentForwarding no
AllowTcpForwarding no
GatewayPorts no
PermitTunnel no
X11Forwarding no
PermitUserEnvironment no
Subsystem sftp sftp-server.exe
"@

# Default SSH login shell to Git Bash (matches pi's bash tool prerequisite).
New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name 'DefaultShell' `
  -Value $gitBashExe -PropertyType String -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name 'DefaultShellCommandOption' `
  -Value '-c' -PropertyType String -Force | Out-Null

# Clear RedirectionGuard (byte 18, bits 0x30) on sshd.exe. Win32-OpenSSH
# enables ProcessRedirectionTrustPolicy via IFEO and child processes inherit
# it, which breaks non-admin symlink/junction traversal (WinError 448) for
# yarn/turbo/cargo over SSH. Preserve all other mitigation bits, and keep
# AuthorizedKeysFile in admin-only ProgramData\ssh.
$sshdIfeo = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\sshd.exe'
New-Item -Path $sshdIfeo -Force | Out-Null
$existingMitProps = Get-ItemProperty -Path $sshdIfeo -Name 'MitigationOptions' -ErrorAction SilentlyContinue
$existingMit = if ($existingMitProps) { $existingMitProps.MitigationOptions } else { $null }
$mitBytes = New-Object byte[] 19
if ($existingMit -is [byte[]]) {
  if ($existingMit.Length -gt 19) { $mitBytes = New-Object byte[] $existingMit.Length }
  [Array]::Copy($existingMit, $mitBytes, $existingMit.Length)
}
$mitBytes[18] = [byte]($mitBytes[18] -band (-bnot 0x30))
New-ItemProperty -Path $sshdIfeo -Name 'MitigationOptions' `
  -PropertyType Binary -Value $mitBytes -Force | Out-Null

Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
Get-NetFirewallRule -Name 'sandboxvm-ssh' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -Name 'sandboxvm-ssh' -DisplayName 'SSH from sandbox host only' -Direction Inbound `
  -Profile Any -Protocol TCP -LocalPort 22 -RemoteAddress $HostAddress -Action Allow | Out-Null

# Windows 11 client SKUs need the EMS-SAC Tools capability for a live SAC>
# serial console; on Server SKUs SAC is built in and this capability is absent.
$sacCap = Get-WindowsCapability -Online -Name 'Windows.Desktop.EMS-SAC.Tools*' | Select-Object -First 1
if ($sacCap -and $sacCap.State -ne 'Installed') {
  Add-WindowsCapability -Online -Name $sacCap.Name | Out-Null
}

# --- virtiofs: WinFsp launcher entry (multiple instances) ------------------
Set-Service -Name VirtioFsSvc -StartupType Manual -ErrorAction SilentlyContinue
Stop-Service VirtioFsSvc -ErrorAction SilentlyContinue
& (Join-Path $winfspBin 'fsreg.bat') virtiofs $virtiofsExe "-t %1 -m %2 -o $HostOwnerUid`:$HostOwnerGid"
if ($LASTEXITCODE -ne 0) { throw 'fsreg.bat failed' }

# pi needs a writable PI_CODING_AGENT_DIR (for locks, sessions and packages).
# P: mounts the host's bare Git repository read-only; /w/.pi (W:\.pi) is a
# writable clone on W: that the non-admin user updates with the safe fetch +
# `merge --ff-only --no-overwrite-ignore` workflow in README.md (never as
# SYSTEM). Writable state stays under W:\.pi\agent.
[Environment]::SetEnvironmentVariable('PI_CODING_AGENT_DIR', 'W:\.pi\agent', 'Machine')
[Environment]::SetEnvironmentVariable('PI_TELEMETRY', '0', 'Machine')
[Environment]::SetEnvironmentVariable('PI_SKIP_VERSION_CHECK', '1', 'Machine')
[Environment]::SetEnvironmentVariable('CLOUDSDK_CONFIG', 'G:\', 'Machine')
[Environment]::SetEnvironmentVariable('GOOGLE_APPLICATION_CREDENTIALS', 'G:\application_default_credentials.json', 'Machine')
# Persist Cargo, rustup toolchains, and Yarn caches on the W: workspace disk (when attached).
[Environment]::SetEnvironmentVariable('CARGO_HOME', 'W:\.cargo', 'Machine')
[Environment]::SetEnvironmentVariable('RUSTUP_HOME', 'W:\.rustup', 'Machine')
[Environment]::SetEnvironmentVariable('YARN_CACHE_FOLDER', 'W:\.yarn-cache', 'Machine')

# Interactive Git Bash hook: initialize rustup for the W: CARGO_HOME/RUSTUP_HOME
# layout, export GIT_CONFIG_GLOBAL=W:\.config\git\windows.gitconfig for the agent
# account only (never at Machine scope, so SYSTEM and Administrators do not read
# guest-writable files on W:), and reset stuck ConPTY mouse tracking after TUI
# exits. Pi config is not
# synced here; update the W:\.pi clone from the P: bare repo with the safe
# fetch + `merge --ff-only --no-overwrite-ignore` workflow in README.md.
$gitEtc = Join-Path $env:ProgramFiles 'Git\etc'
$bashProfileD = Join-Path $gitEtc 'profile.d'
if (-not (Test-Path -LiteralPath $bashProfileD -PathType Container)) {
  throw "Missing prerequisite: $bashProfileD"
}
$sandboxShellHook = Join-Path $bashProfileD '99-sandboxvm.sh'
$sandboxShellHookContent = @'
# Installed by sandboxvm provision.ps1. Runs only in interactive shells so
# non-interactive SSH transports (e.g. Mutagen) see clean stdout/stderr.
case $- in
  *i*)
    # rustup.exe lives on C: (ephemeral golden image) while CARGO_HOME and
    # RUSTUP_HOME live on persistent W:. Disable auto-self-update so
    # `rustup toolchain install` and `rustup update` do not fail looking for
    # W:\.cargo\bin\rustup.exe.
    sandboxvm_init_rustup() {
      [ -d /w ] && [ "${RUSTUP_HOME:-}" = 'W:\.rustup' ] || return 0
      grep -q '^auto_self_update[[:space:]]*=' /w/.rustup/settings.toml 2>/dev/null && return 0
      command -v rustup >/dev/null 2>&1 || return 0
      mkdir -p /w/.rustup || return 0
      rustup set auto-self-update disable >/dev/null 2>&1 || true
    }
    sandboxvm_init_rustup
    # Use the persistent W: Git config, but only for the agent account and only
    # when every path component is a real directory or file (no symlinks).
    # A caller-supplied GIT_CONFIG_GLOBAL wins.
    sandboxvm_init_git_config() {
      local current_user
      [ -n "${GIT_CONFIG_GLOBAL:-}" ] && return 0
      current_user=$(id -un 2>/dev/null) || return 0
      current_user=$(printf '%s' "$current_user" | tr '[:upper:]' '[:lower:]') || return 0
      [ "$current_user" = '__AGENT_USER__' ] || return 0
      [ -d /w ] && [ ! -L /w ] || return 0
      [ -d /w/.config ] && [ ! -L /w/.config ] || return 0
      [ -d /w/.config/git ] && [ ! -L /w/.config/git ] || return 0
      [ -f /w/.config/git/windows.gitconfig ] && [ ! -L /w/.config/git/windows.gitconfig ] || return 0
      export GIT_CONFIG_GLOBAL='W:\.config\git\windows.gitconfig'
    }
    sandboxvm_init_git_config
    # Turn off SGR mouse tracking if a TUI exited uncleanly over ConPTY.
    _sandboxvm_reset_tty() {
      printf '\033[?1000l\033[?1002l\033[?1003l\033[?1006l\033[?1004l\033[?2004l'
    }
    case ";${PROMPT_COMMAND:-};" in
      *"_sandboxvm_reset_tty"*) ;;
      *) PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND; }_sandboxvm_reset_tty" ;;
    esac
    ;;
esac
'@
# Git Bash needs LF line endings; write without a BOM.
[System.IO.File]::WriteAllText($sandboxShellHook, ($sandboxShellHookContent -replace "`r`n", "`n" -replace '__AGENT_USER__', $AgentUser), [System.Text.Encoding]::ASCII)
$gitBashrc = Join-Path $gitEtc 'bash.bashrc'
$hookSourceLine = '[ -r /etc/profile.d/99-sandboxvm.sh ] && . /etc/profile.d/99-sandboxvm.sh'
if (Test-Path -LiteralPath $gitBashrc -PathType Leaf) {
  $bashrcContent = Get-Content -LiteralPath $gitBashrc -Raw
  if ($bashrcContent -notlike '*99-sandboxvm.sh*') {
    Add-Content -LiteralPath $gitBashrc -Value "`n$hookSourceLine" -Encoding ascii
  }
}

# WinFsp/virtiofs reports files on I: and P: as owned by Everyone (S-1-1-0),
# which trips Git's dubious-ownership check. Allowlist only those two shares:
# I:/* covers repos on I:, and P:/ covers the bare Pi config repo rooted at P:.
# Drop the legacy 'P:/*' entry (exit 5 = nothing to unset), then fail closed on
# any other pre-existing trust entry, including '*'. System include/includeIf
# directives are refused outright: they can pull in files that are not under
# this script's control (--includes below is a second line of defence).
& $gitExe config --system --fixed-value --unset-all safe.directory 'P:/*' 2>$null
if ($LASTEXITCODE -notin 0, 5) { throw "git config --unset-all safe.directory P:/* failed: $LASTEXITCODE" }
$systemIncludes = @(& $gitExe config --system --get-regexp '^include(if)?\.' 2>$null)
if ($LASTEXITCODE -notin 0, 1) { throw "git config --system --get-regexp include failed: $LASTEXITCODE" }
if ($systemIncludes.Count -gt 0) {
  throw "Refusing to provision with system Git include/includeIf directives: $($systemIncludes -join '; ')"
}
$existingSafeDirs = @(& $gitExe config --system --includes --get-all safe.directory 2>$null)
if ($LASTEXITCODE -notin 0, 1) { throw "git config --system --includes --get-all safe.directory failed: $LASTEXITCODE" }
$allowedSafeDirs = @('I:/*', 'P:/')
$unexpectedSafeDirs = @($existingSafeDirs | Where-Object { $_ -notin $allowedSafeDirs })
if ($unexpectedSafeDirs.Count -gt 0) {
  throw "Refusing to provision with unexpected Git safe.directory entries: $($unexpectedSafeDirs -join ', ')"
}
foreach ($safeDir in $allowedSafeDirs) {
  if ($existingSafeDirs -notcontains $safeDir) {
    & $gitExe config --system --add safe.directory $safeDir
    if ($LASTEXITCODE -ne 0) { throw "git config safe.directory $safeDir failed: $LASTEXITCODE" }
  }
}

# Allow non-admin users (pi-agent) to create NTFS symlinks on local clones
# (virtiofs on I: cannot expose POSIX symlinks to Windows tools).
$devModeKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock'
New-Item -Path $devModeKey -Force | Out-Null
New-ItemProperty -Path $devModeKey -Name 'AllowDevelopmentWithoutDevLicense' `
  -Value 1 -PropertyType DWORD -Force | Out-Null
& $gitExe config --system core.symlinks true
if ($LASTEXITCODE -ne 0) { throw "git config core.symlinks failed: $LASTEXITCODE" }

# --- Boot task -----------------------------------------------------------
$pinned = ($PinnedHostPublicKey -split ' ')[0..1] -join ' '
$dnsArrayLiteral = ($DnsServers | ForEach-Object { "'$_'" }) -join ', '
$bootScript = Join-Path $sandboxDir 'boot.ps1'
Set-Content -LiteralPath $bootScript -Encoding ascii -Value @"
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'
`$launchctl = '$(Join-Path $winfspBin 'launchctl-x64.exe')'
`$sshDir = '$sshDir'
`$dest = Join-Path `$sshDir 'ssh_host_ed25519_key'
`$pinned = '$pinned'
`$mac = '$mac'
`$guestAddress = '$GuestAddress'
`$prefixLength = $PrefixLength
`$hostAddress = '$HostAddress'
`$dnsServers = @($dnsArrayLiteral)
`$agentUser = '$AgentUser'
function Invoke-Launchctl([string[]]`$LaunchArgs) {
  & `$launchctl @LaunchArgs | Out-Null
  if (`$LASTEXITCODE -ne 0) { throw "launchctl `$(`$LaunchArgs -join ' ') failed: `$LASTEXITCODE" }
}
# W:\ is private to SYSTEM, Administrators (both FullControl) and the agent
# account (Modify only: neither WRITE_DAC nor WRITE_OWNER, so the agent cannot
# re-ACL or re-own the volume root): no
# BUILTIN\Users (or Everyone/Authenticated Users) access, so no other local
# user can pre-create, swap or tamper with names directly under W:\ (for
# example the staged .pi.new/.pi.old directories of the README recovery).
# Get-WorkAllowedSids is the single source of the allowed principals, used both
# to build the root ACL of a freshly formatted disk and to verify the root ACL
# of an existing one. The ACL is only ever WRITTEN to a disk that boot has just
# formatted (empty, so no guest-created file can be touched). On an existing
# disk it is only READ and verified: Set-Acl as SYSTEM would make Windows
# rewrite the ACLs of every non-protected child, i.e. open and modify
# guest-controlled files (symlink/junction LPE), so a mismatch fails closed
# instead: sshd stays stopped, and there is no in-place repair (re-owning or
# re-ACL-ing would mean walking content the guest controlled). The only
# recovery is: sudo sandboxvm-win-reset-work --snapshot <id> (see README).
# The ACL is bound to the agent's SID: rebuilding golden.raw gives the agent a
# new SID, which an existing W: no longer grants, so W: must be reset the same
# way.
function Get-WorkAllowedSids {
  `$agentSid = (New-Object System.Security.Principal.NTAccount(`$agentUser)).Translate([System.Security.Principal.SecurityIdentifier])
  return @('S-1-5-18', 'S-1-5-32-544', `$agentSid.Value)
}
function New-WorkRootAcl {
  # Get-WorkAllowedSids: SYSTEM, Administrators, then the agent.
  `$allowedSids = @(Get-WorkAllowedSids)
  `$agentSid = `$allowedSids[2]
  `$wAcl = New-Object System.Security.AccessControl.DirectorySecurity
  `$wAcl.SetAccessRuleProtection(`$true, `$false)
  foreach (`$sid in `$allowedSids) {
    `$id = New-Object System.Security.Principal.SecurityIdentifier(`$sid)
    `$aceRights = if (`$sid -eq `$agentSid) { 'Modify' } else { 'FullControl' }
    `$wAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$id, `$aceRights, 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
  }
  `$wAcl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')))
  return `$wAcl
}
Start-Transcript -LiteralPath '$(Join-Path $sandboxDir 'boot.log')' -Force | Out-Null
`$ok = `$false
try {
  # Never reuse a key from a previous boot. The ssh directory is
  # SYSTEM/Administrators-only, so the copy below inherits that ACL.
  Get-ChildItem -LiteralPath `$sshDir -Filter 'ssh_host_*' -ErrorAction SilentlyContinue | Remove-Item -Force

  Invoke-Launchctl @('start', 'virtiofs', 'viofsK', 'sandbox-hostkey', '\\.\K:')
  `$src = 'K:\ssh_host_ed25519_key'
  for (`$i = 0; `$i -lt 60 -and -not (Test-Path -LiteralPath `$src); `$i++) { Start-Sleep -Seconds 1 }
  if (-not (Test-Path -LiteralPath `$src -PathType Leaf)) { throw 'host key share not available' }
  Copy-Item -LiteralPath `$src -Destination `$dest -Force
  # Unmount before anything else runs so the key is only reachable here.
  Invoke-Launchctl @('stop', 'virtiofs', 'viofsK')

  `$acl = New-Object System.Security.AccessControl.FileSecurity
  `$acl.SetAccessRuleProtection(`$true, `$false)
  foreach (`$sid in @('S-1-5-18', 'S-1-5-32-544')) {
    `$id = New-Object System.Security.Principal.SecurityIdentifier(`$sid)
    `$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$id, 'FullControl', 'Allow')))
  }
  `$acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')))
  Set-Acl -LiteralPath `$dest -AclObject `$acl

  `$derived = ((& "`$env:WINDIR\System32\OpenSSH\ssh-keygen.exe" -y -f `$dest) -split ' ')[0..1] -join ' '
  if (`$LASTEXITCODE -ne 0 -or `$derived -ne `$pinned) {
    throw 'host key does not match the pinned public key'
  }

  # Configure static IPv4 on the NIC with the bridge-enforced MAC. Done at
  # boot (after host-key verification) because Windows binds static IP config
  # to the NIC's PCI slot, which differs between QEMU and Cloud Hypervisor,
  # and keeping it after host-key check leaves QEMU DHCP intact during maintenance.
  `$matchedNics = @()
  for (`$i = 0; `$i -lt 30 -and `$matchedNics.Count -eq 0; `$i++) {
    `$matchedNics = @(Get-NetAdapter -Physical | Where-Object { `$_.MacAddress -eq `$mac })
    if (`$matchedNics.Count -eq 0) { Start-Sleep -Seconds 1 }
  }
  if (`$matchedNics.Count -ne 1) { throw "Expected exactly one adapter with MAC `$mac (found `$(`$matchedNics.Count))" }
  `$nic = `$matchedNics[0]
  Set-NetIPInterface -InterfaceIndex `$nic.ifIndex -AddressFamily IPv4 -Dhcp Disabled
  Get-NetIPAddress -InterfaceIndex `$nic.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Remove-NetIPAddress -Confirm:`$false
  Get-NetRoute -InterfaceIndex `$nic.ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
    Remove-NetRoute -Confirm:`$false
  New-NetIPAddress -InterfaceIndex `$nic.ifIndex -IPAddress `$guestAddress -PrefixLength `$prefixLength -DefaultGateway `$hostAddress | Out-Null
  Set-DnsClientServerAddress -InterfaceIndex `$nic.ifIndex -ServerAddresses `$dnsServers
  # The host drops all non-IPv4 frames from the guest anyway.
  Disable-NetAdapterBinding -Name `$nic.Name -ComponentID ms_tcpip6

  Invoke-Launchctl @('start', 'virtiofs', 'viofsI', 'sandbox-input', '\\.\I:')
  Invoke-Launchctl @('start', 'virtiofs', 'viofsP', 'sandbox-pi', '\\.\P:')
  Invoke-Launchctl @('start', 'virtiofs', 'viofsG', 'sandbox-gcloud', '\\.\G:')

  # Attach persistent workspace disk (W:) if present, matched strictly by
  # virtio-blk serial. Only initialize and format when the disk is empty
  # (PartitionStyle -eq 'RAW'); the protected volume-root ACL (SYSTEM,
  # Administrators FullControl, agent Modify; see New-WorkRootAcl) is written only then, to the
  # empty new volume. On an existing disk the root ACL is only read and
  # verified (fail closed). Nothing under W:\ is ever opened, modified or
  # walked as SYSTEM on an existing disk (prevents symlink/junction LPE).
  `$workSerial = 'sandboxvm-work'
  `$workDisks = @(Get-Disk | Where-Object { `$_.SerialNumber -and `$_.SerialNumber.Trim() -eq `$workSerial })
  if (`$workDisks.Count -gt 1) {
    throw "Expected at most one workspace disk with serial `$workSerial (found `$(`$workDisks.Count))"
  }
  if (`$workDisks.Count -eq 1) {
    `$wd = `$workDisks[0]
    if (`$wd.IsOffline) {
      Set-Disk -Number `$wd.Number -IsOffline `$false
      `$wd = Get-Disk -Number `$wd.Number
    }
    if (`$wd.IsReadOnly) {
      Set-Disk -Number `$wd.Number -IsReadOnly `$false
      `$wd = Get-Disk -Number `$wd.Number
    }
    if (`$wd.PartitionStyle -eq 'RAW') {
      Initialize-Disk -Number `$wd.Number -PartitionStyle GPT | Out-Null
      `$part = New-Partition -DiskNumber `$wd.Number -UseMaximumSize -DriveLetter W
      Format-Volume -Partition `$part -FileSystem NTFS -NewFileSystemLabel 'sandbox-work' -Confirm:`$false | Out-Null
      Set-Acl -LiteralPath 'W:\' -AclObject (New-WorkRootAcl)
    } else {
      `$parts = @(Get-Partition -DiskNumber `$wd.Number | Where-Object { `$_.Type -eq 'Basic' })
      if (`$parts.Count -ne 1) {
        throw "Workspace disk `$(`$wd.Number) has unexpected Basic partition count (`$(`$parts.Count)); refusing to modify"
      }
      `$part = `$parts[0]
      if (`$part.DriveLetter -ne 'W') {
        Set-Partition -DiskNumber `$wd.Number -PartitionNumber `$part.PartitionNumber -NewDriveLetter W
      }
      # Existing W: (including one formatted before W:\ became private to the
      # agent, or before a golden.raw rebuild changed the agent's SID): the
      # root must be owned by SYSTEM or Administrators, and its ACL must be
      # protected and consist only of inheritable Allow rules: FullControl for
      # SYSTEM and Administrators and exactly Modify (Windows adds Synchronize
      # to Allow entries) for the current agent SID. It is only read here. Never Set-Acl an existing
      # disk as SYSTEM: that rewrites the ACLs of guest-created children. If
      # the check fails, throw so sshd is never started on an untrusted W:.
      `$allowedSids = @(Get-WorkAllowedSids)
      `$rootAcl = Get-Acl -LiteralPath 'W:\'
      `$rootRules = @(`$rootAcl.GetAccessRules(`$true, `$true, [System.Security.Principal.SecurityIdentifier]))
      `$agentSid = `$allowedSids[2]
      `$fsRights = [System.Security.AccessControl.FileSystemRights]
      `$inheritBoth = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
      `$hasOthers = @(`$rootRules | Where-Object { `$allowedSids -notcontains `$_.IdentityReference.Value }).Count -gt 0
      `$hasNonAllow = @(`$rootRules | Where-Object { `$_.AccessControlType -ne 'Allow' }).Count -gt 0
      `$badInherit = @(`$rootRules | Where-Object { `$_.InheritanceFlags -ne `$inheritBoth -or `$_.PropagationFlags -ne 'None' }).Count -gt 0
      `$hasFull = @(@('S-1-5-18', 'S-1-5-32-544') | Where-Object {
          `$want = `$_
          @(`$rootRules | Where-Object {
              `$_.IdentityReference.Value -eq `$want -and `$_.AccessControlType -eq 'Allow' -and
              ([int][System.Security.AccessControl.FileSystemRights]`$_.FileSystemRights -band [int]`$fsRights::FullControl) -eq [int]`$fsRights::FullControl
            }).Count -eq 0
        }).Count -eq 0
      `$agentRules = @(`$rootRules | Where-Object { `$_.IdentityReference.Value -eq `$agentSid })
      # Exactly Modify modulo Synchronize: rejects FullControl, ChangePermissions,
      # TakeOwnership, DeleteSubdirectoriesAndFiles and anything below Modify.
      `$agentExact = `$agentRules.Count -gt 0 -and @(`$agentRules | Where-Object {
          `$_.AccessControlType -ne 'Allow' -or
          ([int]`$_.FileSystemRights -bor [int]`$fsRights::Synchronize) -ne ([int]`$fsRights::Modify -bor [int]`$fsRights::Synchronize)
        }).Count -eq 0
      `$ownerSid = `$rootAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
      `$ownerOk = `$ownerSid -in @('S-1-5-18', 'S-1-5-32-544')
      `$needsAcl = (-not `$ownerOk) -or (-not `$rootAcl.AreAccessRulesProtected) -or `$hasOthers -or `$hasNonAllow -or `$badInherit -or (-not `$hasFull) -or (-not `$agentExact)
      if (`$needsAcl) {
        throw "W:\ root is not owned by SYSTEM or Administrators, or its ACL is not exactly FullControl for SYSTEM and Administrators and Modify for `$agentUser (legacy BUILTIN\Users access, extra rights, a foreign owner, or a stale agent SID after a golden.raw rebuild); refusing to start sshd and not modifying W:. There is no in-place repair: run 'sudo sandboxvm-win-reset-work --snapshot <id>' on the host (discards W:; see README)."
      }
    }
  }

  Start-Service sshd
  `$ok = `$true
} catch {
  Write-Output "sandboxvm-boot FAILED: `$_"
} finally {
  # Best effort: normally already unmounted above.
  try { & `$launchctl stop virtiofs viofsK 2>`$null | Out-Null } catch { }
  Stop-Transcript | Out-Null
}
if (-not `$ok) {
  # Fail closed: no verified host key, no sshd. See boot.log via RDP/SAC.
  Stop-Service sshd -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath `$dest -Force -ErrorAction SilentlyContinue
  exit 1
}
"@
Set-AdminOnlyAcl $bootScript

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$bootScript`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -RunLevel Highest
Register-ScheduledTask -TaskName 'sandboxvm-boot' -Action $action -Trigger $trigger -Principal $principal -Force | Out-Null

# --- Image hygiene -------------------------------------------------------
# The disk is discarded on every stop; hibernation and fast startup only
# waste space and can resurrect state.
powercfg.exe /hibernate off | Out-Null
# Serial console (SAC) for headless debugging under Cloud Hypervisor.
bcdedit.exe /emssettings emsport:1 emsbaudrate:115200 | Out-Null
bcdedit.exe /ems on | Out-Null
bcdedit.exe /bootems on | Out-Null

# --- Headless VM performance tuning ---------------------------------------
# All steps are idempotent. The isolation boundary is the hypervisor, the
# egress-only nftables policy on the host and the disposable C:, not
# in-guest Defender/update/desktop features.

# High Performance power scheme (the default Balanced scheme parks/throttles
# vCPUs). Some SKUs hide it; duplicate it from its well-known GUID then.
# Native stderr merged by 2>&1 would be a terminating error under 'Stop' in
# Windows PowerShell 5.1, so check exit codes with 'Continue' instead.
$highPerfGuid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$savedErrorAction = $ErrorActionPreference
try {
  $ErrorActionPreference = 'Continue'
  powercfg.exe /setactive $highPerfGuid 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) {
    $dupOutput = (powercfg.exe /duplicatescheme $highPerfGuid 2>&1 | Out-String)
    $dupMatch = [regex]::Match($dupOutput, '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')
    if ($LASTEXITCODE -eq 0 -and $dupMatch.Success) {
      powercfg.exe /setactive $dupMatch.Value 2>&1 | Out-Null
      if ($LASTEXITCODE -ne 0) {
        Write-Warning "Could not activate duplicated High Performance power scheme $($dupMatch.Value): $LASTEXITCODE"
      }
    } else {
      Write-Warning "Could not activate or duplicate the High Performance power scheme; leaving the current scheme."
    }
  }
} finally {
  $ErrorActionPreference = $savedErrorAction
}

# Windows Defender exclusions for the workspace/share drives and build tools.
$winDefend = Get-Service -Name WinDefend -ErrorAction SilentlyContinue
if ((Get-Command Add-MpPreference -ErrorAction SilentlyContinue) -and
    $winDefend -and $winDefend.Status -eq 'Running') {
  Add-MpPreference -ExclusionPath @('W:\', 'I:\', 'P:\', 'G:\')
  Add-MpPreference -ExclusionProcess @(
    'cargo.exe', 'rustc.exe', 'rust-analyzer.exe', 'lld-link.exe', 'link.exe',
    'node.exe', 'npm.cmd', 'yarn.cmd', 'git.exe', 'bash.exe', 'sh.exe',
    'mutagen-agent.exe'
  )
}

# Headless desktop: no auto sign-in after updates, no Edge/OneDrive/Update
# background work (C: is discarded on stop, so updates would be lost anyway).
function Set-PolicyDword {
  param([string]$Path, [string]$Name, [int]$Value)
  if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force | Out-Null }
  New-ItemProperty -LiteralPath $Path -Name $Name -PropertyType DWord -Value $Value -Force | Out-Null
}
Set-PolicyDword 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'DisableAutomaticRestartSignOn' 1
Set-PolicyDword 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'StartupBoostEnabled' 0
Set-PolicyDword 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'BackgroundModeEnabled' 0
Set-PolicyDword 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive' 'DisableFileSyncNGSC' 1
Set-PolicyDword 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'NoAutoUpdate' 1
foreach ($runKey in @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run')) {
  Remove-ItemProperty -LiteralPath $runKey -Name 'OneDrive' -ErrorAction SilentlyContinue
  Remove-ItemProperty -LiteralPath $runKey -Name 'OneDriveSetup' -ErrorAction SilentlyContinue
}
# Not UsoSvc/WaaSMedicSvc: they are TrustedInstaller-protected (Access Denied).
foreach ($svcName in @('WSearch', 'SysMain', 'DiagTrack', 'wuauserv')) {
  if (Get-Service -Name $svcName -ErrorAction SilentlyContinue) {
    Set-Service -Name $svcName -StartupType Disabled
    Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
  }
}

# Never ship a host key in the golden image.
Get-ChildItem -LiteralPath $sshDir -Filter 'ssh_host_*' -ErrorAction SilentlyContinue | Remove-Item -Force

Write-Host 'Provisioning complete. Shut down (not reboot) and copy the disk out as the golden image.'
