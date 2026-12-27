<#
.SYNOPSIS
  One-time adaptation of a COPY of golden.raw into the fleet-windows base image.

.DESCRIPTION
  Run once, as Administrator, inside the QEMU copy of golden.raw (never on the
  original) from the kit ISO built by seal-fleet-base.sh. It replaces the
  interactive guest's boot task and sshd policy with the shareless Fleet worker
  ones (fleet-boot.ps1, forced command, no forwarding, no PTY, no SFTP).

  The script never receives or stores a private key or a password.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this script as Administrator.' }

Write-Warning 'This rewrites sshd, firewall and boot settings. Run it ONLY in the throwaway COPY of golden.raw.'
if ((Read-Host 'Type FLEET-COPY to continue') -cne 'FLEET-COPY') { throw 'Aborted.' }

# --- Configuration (validated once here; fleet-boot.ps1 trusts the copy) ---
$configPath = Join-Path $PSScriptRoot 'fleet-config.json'
$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json

# \A and \z: '$' would also accept a trailing newline.
$ipv4 = '\A((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\z'
$ed25519 = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}'
$patterns = @{
  agentUser     = '\A[a-z_][a-z0-9_.-]{0,63}\z'
  authorizedKey = "\A$ed25519( [\x20-\x7E]*)?\z"
  pinnedHostKey = "\A$ed25519\z"
  mac           = '\A([0-9A-F]{2}-){5}[0-9A-F]{2}\z'
  guestAddress  = $ipv4
  hostAddress   = $ipv4
}
foreach ($name in $patterns.Keys) {
  $value = $config.$name
  if ($value -isnot [string] -or $value -cnotmatch $patterns[$name]) { throw "Invalid $name in fleet-config.json" }
}
$prefix = $config.prefixLength
if (($prefix -isnot [int] -and $prefix -isnot [long]) -or $prefix -lt 1 -or $prefix -gt 32) {
  throw 'Invalid prefixLength in fleet-config.json'
}

$sshDir = Join-Path $env:ProgramData 'ssh'
$fleetDir = Join-Path $env:ProgramData 'fleet'
$authKeys = Join-Path $sshDir 'agent_authorized_keys'

if (-not (Test-Path -LiteralPath $authKeys -PathType Leaf)) {
  throw "Missing $authKeys; this image was not built with provision.ps1."
}
$agent = Get-LocalUser -Name $config.agentUser
if (Get-LocalGroupMember -Group (Get-LocalGroup -SID 'S-1-5-32-544') | Where-Object { $_.SID -eq $agent.SID }) {
  throw "$($config.agentUser) must not be an Administrator"
}

# --- Retire the interactive guest's boot path ------------------------------
foreach ($taskName in @('sandboxvm-boot', 'fleet-spike-boot')) {
  if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $taskName
    Disable-ScheduledTask -TaskName $taskName | Out-Null
  }
}
# Started only by the boot task, after every check there has passed.
Stop-Service sshd
Set-Service -Name sshd -StartupType Manual

# --- Admin-only fleet directory: the agent may read and execute, not write --
New-Item -ItemType Directory -Force -Path $fleetDir | Out-Null
& "$env:WINDIR\System32\icacls.exe" $fleetDir /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls $fleetDir failed: $LASTEXITCODE" }

foreach ($file in @('fleet-boot.ps1', 'fleet-config.json')) {
  $target = Join-Path $fleetDir $file
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $target -Force
  # Files copied from an ISO keep its ReadOnly attribute.
  Set-ItemProperty -LiteralPath $target -Name IsReadOnly -Value $false
}

# --- OpenSSH: one key, one forced command ----------------------------------
# Overwrite in place so the admin-only ACLs set by provision.ps1 are kept.
[System.IO.File]::WriteAllText($authKeys, "restrict $($config.authorizedKey)`n", [System.Text.Encoding]::ASCII)

# DefaultShell (Git Bash, from provision.ps1) is left as is; it runs ForceCommand.
$sshdConfig = @"
AddressFamily inet
HostKey __PROGRAMDATA__/ssh/ssh_host_ed25519_key
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers $($config.agentUser)
AuthorizedKeysFile __PROGRAMDATA__/ssh/agent_authorized_keys
AllowAgentForwarding no
AllowTcpForwarding no
GatewayPorts no
PermitTunnel no
X11Forwarding no
PermitTTY no
PermitUserEnvironment no
Match User $($config.agentUser)
    ForceCommand /c/ProgramData/fleet/pi-worker-shim.sh
"@
[System.IO.File]::WriteAllText((Join-Path $sshDir 'sshd_config'), ($sshdConfig -replace "`r`n", "`n") + "`n", [System.Text.Encoding]::ASCII)

Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
Get-NetFirewallRule -Name 'sandboxvm-ssh' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -Name 'sandboxvm-ssh' -DisplayName 'SSH from sandbox host only' -Direction Inbound `
  -Profile Any -Protocol TCP -LocalPort 22 -RemoteAddress $config.hostAddress -Action Allow | Out-Null

# --- Drop environment variables that point at the interactive guest's drives
# Only single-path values: PATH-like lists contain ';' and are left alone.
$machineEnv = [Environment]::GetEnvironmentVariables('Machine')
foreach ($name in @($machineEnv.Keys)) {
  if ($machineEnv[$name] -match '\A[GIPW]:\\[^;]*\z') {
    [Environment]::SetEnvironmentVariable($name, $null, 'Machine')
  }
}

# --- Boot task -------------------------------------------------------------
$bootScript = Join-Path $fleetDir 'fleet-boot.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$bootScript`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -RunLevel Highest
Register-ScheduledTask -TaskName 'fleet-windows-boot' -Action $action -Trigger $trigger -Principal $principal -Force | Out-Null

Write-Host 'Done. Shut down cleanly with: shutdown /s /t 0'
