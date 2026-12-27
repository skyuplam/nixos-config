<#
.SYNOPSIS
  Boot task of the shareless fleet-windows guest (runs as SYSTEM).

.DESCRIPTION
  Installed into C:\ProgramData\fleet by fleet-adapt.ps1. Fail closed: sshd is
  started only if every step succeeds.

    * the SSH host key is read from the read-only FLEETKEY disk, which is taken
      offline again before anything else, and checked against the pinned key;
    * the read-only FLEETRT disk provides Bun and the worker shim;
    * the NIC gets its static address and only the host may reach TCP/22.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$fleetDir = Join-Path $env:ProgramData 'fleet'
$sshDir = Join-Path $env:ProgramData 'ssh'
$keyPath = Join-Path $sshDir 'ssh_host_ed25519_key'
$shimPath = Join-Path $fleetDir 'pi-worker-shim.sh'
$mountvol = Join-Path $env:WINDIR 'System32\mountvol.exe'

# Waits for exactly one volume with this label. Offline disks are brought online
# on the 3rd and 15th try, except those in $KeepOffline.
function Wait-SingleVolume([string]$Label, [int]$Seconds, [int[]]$KeepOffline) {
  for ($try = 1; $try -le $Seconds; $try++) {
    $volumes = @(Get-Volume | Where-Object { $_.FileSystemLabel -eq $Label })
    if ($volumes.Count -gt 0) { break }
    if ($try -eq 3 -or $try -eq 15) {
      foreach ($disk in @(Get-Disk | Where-Object { $_.IsOffline -and $KeepOffline -notcontains $_.Number })) {
        # Best effort: a volume that stays hidden fails the count check below.
        Set-Disk -Number $disk.Number -IsOffline $false -ErrorAction Continue
      }
    }
    Start-Sleep -Seconds 1
  }
  if ($volumes.Count -ne 1) { throw "Expected exactly one $Label volume (found $($volumes.Count))" }
  return $volumes[0]
}

# Returns the volume's drive letter, assigning a free one if it has none.
# 'Temporary' tells the caller that it was assigned here.
function Mount-DriveLetter($Volume) {
  $letter = [string]$Volume.DriveLetter
  if ($letter -cmatch '\A[A-Za-z]\z') {
    return @{ Letter = $letter; Temporary = $false }
  }
  $used = @([System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
  foreach ($code in 90..68) {
    $letter = [string][char]$code
    if ($used -notcontains $letter) {
      & $mountvol "${letter}:" $Volume.Path | Out-Null
      if ($LASTEXITCODE -ne 0) { throw "mountvol ${letter}: failed: $LASTEXITCODE" }
      return @{ Letter = $letter; Temporary = $true }
    }
  }
  throw 'No free drive letter'
}

$transcribing = $false
$exitCode = 1
try {
  Start-Transcript -LiteralPath (Join-Path $fleetDir 'boot.log') -Force | Out-Null
  $transcribing = $true

  # Never reuse anything from a previous boot.
  Stop-Service sshd -Force
  Get-ChildItem -LiteralPath $sshDir -Filter 'ssh_host_*' | Remove-Item -Force
  if (Test-Path -LiteralPath $shimPath) { Remove-Item -LiteralPath $shimPath -Force }

  $config = Get-Content -LiteralPath (Join-Path $fleetDir 'fleet-config.json') -Raw | ConvertFrom-Json

  # --- Host key ------------------------------------------------------------
  $keyVolume = Wait-SingleVolume 'FLEETKEY' 60 @()
  $keyDisk = $keyVolume | Get-Partition | Get-Disk
  if (-not $keyDisk.IsReadOnly) { throw 'FLEETKEY disk is not read-only' }

  # .NET file APIs: PowerShell 5.1 does not see a letter assigned by mountvol.
  $keyMount = Mount-DriveLetter $keyVolume
  try {
    $keyBytes = [System.IO.File]::ReadAllBytes("$($keyMount.Letter):\ssh_host_ed25519_key")
  } finally {
    if ($keyMount.Temporary) {
      & $mountvol "$($keyMount.Letter):" /D | Out-Null
      if ($LASTEXITCODE -ne 0) { Write-Output "mountvol /D failed: $LASTEXITCODE" }
    }
    # The disk must be unreachable for the agent. A failure here is fatal.
    Set-Disk -Number $keyDisk.Number -IsOffline $true
  }
  if (-not (Get-Disk -Number $keyDisk.Number).IsOffline) { throw 'FLEETKEY disk is still online' }

  # Restrict the empty file before the key is written into it.
  New-Item -ItemType File -Path $keyPath | Out-Null
  $acl = New-Object System.Security.AccessControl.FileSecurity
  $acl.SetAccessRuleProtection($true, $false)
  foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
    $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', 'Allow')))
  }
  $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')))
  Set-Acl -LiteralPath $keyPath -AclObject $acl
  [System.IO.File]::WriteAllBytes($keyPath, $keyBytes)
  [Array]::Clear($keyBytes, 0, $keyBytes.Length)

  $publicKey = & "$env:WINDIR\System32\OpenSSH\ssh-keygen.exe" -y -f $keyPath
  if ($LASTEXITCODE -ne 0) { throw "ssh-keygen -y failed: $LASTEXITCODE" }
  # -cne: base64 is case-sensitive.
  if ((($publicKey -split ' ')[0..1] -join ' ') -cne $config.pinnedHostKey) {
    throw 'Host key does not match the pinned public key'
  }

  # --- Runtime disk and worker shim ----------------------------------------
  $rtVolume = Wait-SingleVolume 'FLEETRT' 30 @($keyDisk.Number)
  $rtDisk = $rtVolume | Get-Partition | Get-Disk
  if (-not $rtDisk.IsReadOnly) { throw 'FLEETRT disk is not read-only' }
  $rt = (Mount-DriveLetter $rtVolume).Letter
  foreach ($relative in @('bin\bun.exe', 'share\pi-config\fleet\worker-shim\main.ts', 'share\pi-config\fleet\cli\bunfig.toml')) {
    if (-not [System.IO.File]::Exists("${rt}:\$relative")) { throw "Missing on FLEETRT: $relative" }
  }

  # LF and no BOM: Git Bash cannot run a CRLF '#!' script.
  $shim = @'
#!/usr/bin/env bash
set -euo pipefail
unset BUN_OPTIONS FLEET_PI_BIN FLEET_PI_RUNTIME FLEET_PI_CLI FLEET_BUN_CONFIG
exec '__RT__:/bin/bun.exe' \
  --no-env-file \
  --no-install \
  --config='__RT__:/share/pi-config/fleet/cli/bunfig.toml' \
  '__RT__:/share/pi-config/fleet/worker-shim/main.ts' \
  --stdio
'@
  $shim = ($shim -replace "`r`n", "`n").Replace('__RT__', $rt) + "`n"
  [System.IO.File]::WriteAllText($shimPath, $shim, (New-Object System.Text.UTF8Encoding($false)))

  # --- Network and firewall ------------------------------------------------
  for ($try = 1; $try -le 30; $try++) {
    $nics = @(Get-NetAdapter -Physical | Where-Object { $_.MacAddress -eq $config.mac })
    if ($nics.Count -gt 0) { break }
    Start-Sleep -Seconds 1
  }
  if ($nics.Count -ne 1) { throw "Expected exactly one adapter with MAC $($config.mac) (found $($nics.Count))" }
  $ifIndex = $nics[0].ifIndex
  Set-NetIPInterface -InterfaceIndex $ifIndex -AddressFamily IPv4 -Dhcp Disabled
  Get-NetIPAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Remove-NetIPAddress -Confirm:$false
  Get-NetRoute -InterfaceIndex $ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
    Remove-NetRoute -Confirm:$false
  New-NetIPAddress -InterfaceIndex $ifIndex -IPAddress $config.guestAddress -PrefixLength $config.prefixLength `
    -DefaultGateway $config.hostAddress | Out-Null

  Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  Get-NetFirewallRule -Name 'sandboxvm-ssh' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  New-NetFirewallRule -Name 'sandboxvm-ssh' -DisplayName 'SSH from sandbox host only' -Direction Inbound `
    -Profile Any -Protocol TCP -LocalPort 22 -RemoteAddress $config.hostAddress -Action Allow | Out-Null

  Start-Service sshd
  $exitCode = 0
} catch {
  Write-Output "fleet-windows-boot FAILED: $($_.Exception.Message)"
  Stop-Service sshd -Force -ErrorAction SilentlyContinue
  $sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
  if (-not $sshd -or $sshd.Status -ne 'Running') {
    foreach ($path in @($keyPath, $shimPath)) {
      if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
  }
} finally {
  if ($transcribing) { Stop-Transcript | Out-Null }
}
exit $exitCode
