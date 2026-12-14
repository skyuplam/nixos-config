param([Parameter(Mandatory)] [string] $BootPath)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Parse the generated script, and run just its ACL helpers and work-volume
# statements: never execute provisioning, SSH, key handling, or mount setup.
$tokens = $null
$errors = $null
$boot = [System.Management.Automation.Language.Parser]::ParseFile(
  $BootPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors -join "`n") }
foreach ($name in 'Get-WorkAllowedSids', 'New-WorkRootAcl') {
  $defs = @($boot.FindAll({ param($n)
      $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name
    }, $false))
  if ($defs.Count -ne 1) { throw "Expected one boot helper: $name" }
  . ([scriptblock]::Create($defs[0].Extent.Text))
}
$starts = @($boot.FindAll({ param($n)
    $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
    $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
    $n.Left.VariablePath.UserPath -eq 'workSerial'
  }, $false))
if ($starts.Count -ne 1) { throw 'Expected one work-volume section' }
$section = @($starts[0].Parent.Statements | Where-Object {
    $_.Extent.StartOffset -ge $starts[0].Extent.StartOffset
  })
$workspaceLines = @(foreach ($statement in $section) {
    if ($statement.Extent.Text -match '^Start-Service\s+sshd\b') { break }
    $statement.Extent.Text
  })
if ($workspaceLines.Count -eq $section.Count) { throw 'Work-volume section must precede sshd startup' }
$workspace = [scriptblock]::Create($workspaceLines -join "`n")

# Real SID and ACL objects cannot be constructed on Linux. Stub their platform
# operations, retaining the inputs and state that Windows would observe.
class WorkAclFixture {
  [bool] $AreAccessRulesProtected
  [string] $OwnerSid
  [object[]] $Rules = @()
  [void] SetAccessRuleProtection([bool] $protected, [bool] $preserve) {
    if ($preserve) { throw 'Expected rules not to inherit from the parent' }
    $this.AreAccessRulesProtected = $protected
  }
  [void] SetOwner([object] $id) { $this.OwnerSid = $id.Value }
  [object] GetOwner([type] $kind) { return [pscustomobject]@{ Value = $this.OwnerSid } }
  [void] AddAccessRule([object] $rule) { $this.Rules += $rule }
  [object[]] GetAccessRules([bool] $explicit, [bool] $inherited, [type] $kind) {
    if (-not ($explicit -and $inherited)) { throw 'Expected all access rules to be inspected' }
    return $this.Rules
  }
}
$agentUser = 'fixture-user'
$fixtureAgentSid = 'S-1-5-21-1001-1002-1003-1004'
$adminSid = 'S-1-5-32-544'
$systemSid = 'S-1-5-18'
$requiredSids = @($systemSid, $adminSid, $fixtureAgentSid)
function New-Object ($TypeName, [object[]] $ArgumentList) {
  switch ($TypeName) {
    System.Security.Principal.NTAccount {
      if ($ArgumentList.Count -ne 1 -or $ArgumentList[0] -ne $agentUser) { throw 'Unexpected NTAccount fixture' }
      $account = [pscustomobject]@{}
      $account | Add-Member ScriptMethod Translate { param([type] $kind) [pscustomobject]@{ Value = $script:fixtureAgentSid } }
      return $account
    }
    System.Security.AccessControl.DirectorySecurity { return [WorkAclFixture]::new() }
    System.Security.Principal.SecurityIdentifier { return [pscustomobject]@{ Value = $ArgumentList[0] } }
    System.Security.AccessControl.FileSystemAccessRule {
      if ($ArgumentList.Count -ne 5) { throw 'Unexpected access rule fixture' }
      return [pscustomobject]@{
        IdentityReference = $ArgumentList[0]
        FileSystemRights = [System.Security.AccessControl.FileSystemRights] $ArgumentList[1]
        InheritanceFlags = [System.Security.AccessControl.InheritanceFlags] $ArgumentList[2]
        PropagationFlags = [System.Security.AccessControl.PropagationFlags] $ArgumentList[3]
        AccessControlType = [System.Security.AccessControl.AccessControlType] $ArgumentList[4]
        IsInherited = $false
      }
    }
    default { throw "Unexpected constructor: $TypeName" }
  }
}
function Get-Disk { [pscustomobject]@{ SerialNumber = 'sandboxvm-work'; Number = 1; PartitionStyle = $script:diskStyle; IsOffline = $false; IsReadOnly = $false } }
function Get-Partition ($DiskNumber) { [pscustomobject]@{ Type = 'Basic'; DriveLetter = 'W' } }
function Initialize-Disk ($Number, $PartitionStyle) {}
function New-Partition ($DiskNumber, [switch] $UseMaximumSize, $DriveLetter) { [pscustomobject]@{ DriveLetter = $DriveLetter } }
function Format-Volume ($Partition, $FileSystem, $NewFileSystemLabel, [switch] $Confirm) {
  if ($Partition.DriveLetter -ne 'W' -or $FileSystem -ne 'NTFS') { throw 'Unexpected format target' }
  $script:events.Add('Format-Volume')
}
function Set-Acl ($LiteralPath, $AclObject) {
  $script:events.Add("Set-Acl $LiteralPath")
  $script:writtenAcl = $AclObject
}
function Get-Acl ($LiteralPath) {
  $script:events.Add("Get-Acl $LiteralPath")
  return $script:existingAcl
}
function Assert-ExactSids ($actual) {
  if ((($actual | Sort-Object) -join ',') -cne (($requiredSids | Sort-Object) -join ',')) { throw 'Expected exactly SYSTEM, Administrators, and agent SIDs' }
}

$rights = [System.Security.AccessControl.FileSystemRights]
$inheritBoth = [System.Security.AccessControl.InheritanceFlags] 'ContainerInherit,ObjectInherit'

function New-ExistingRule ($id, $access, $inheritance = $inheritBoth, $type = 'Allow') {
  # Windows adds Synchronize to Allow entries. Test the actual effective mask
  # the existing-volume verifier will read, not just the constructor string.
  $mask = [System.Security.AccessControl.FileSystemRights] $access
  if ($type -eq 'Allow') { $mask = $mask -bor $rights::Synchronize }
  return [pscustomobject]@{
    IdentityReference = [pscustomobject]@{ Value = $id }
    FileSystemRights = $mask
    InheritanceFlags = [System.Security.AccessControl.InheritanceFlags] $inheritance
    PropagationFlags = [System.Security.AccessControl.PropagationFlags]::None
    AccessControlType = [System.Security.AccessControl.AccessControlType] $type
    IsInherited = $false
  }
}

function Test-RawWorkAcl {
  $script:diskStyle = 'RAW'
  $events.Clear()
  $script:writtenAcl = $null
  & $workspace
  if (($events -join '|') -cne 'Format-Volume|Set-Acl W:\') { throw 'RAW must format then write the W:\ ACL exactly once' }
  Assert-ExactSids @($writtenAcl.Rules | ForEach-Object { $_.IdentityReference.Value })
  if (-not $writtenAcl.AreAccessRulesProtected -or $writtenAcl.OwnerSid -cne $adminSid) {
    throw 'RAW W:\ must be protected and owned by Administrators'
  }
  foreach ($rule in $writtenAcl.Rules) {
    $expected = if ($rule.IdentityReference.Value -eq $fixtureAgentSid) { $rights::Modify } else { $rights::FullControl }
    if ($rule.AccessControlType -ne 'Allow' -or $rule.FileSystemRights -ne $expected -or
        $rule.InheritanceFlags -ne $inheritBoth -or $rule.PropagationFlags -ne 'None') {
      throw "RAW W:\ expected inheritable $expected for $($rule.IdentityReference.Value), got $($rule.FileSystemRights)"
    }
  }
}

function Test-ExistingWorkAcl ($name, $owner, $rules, [bool] $protected, [bool] $accept) {
  $script:diskStyle = 'GPT'
  $script:existingAcl = [WorkAclFixture]::new()
  $existingAcl.OwnerSid = $owner
  $existingAcl.AreAccessRulesProtected = $protected
  $existingAcl.Rules = $rules
  $events.Clear()
  $script:writtenAcl = $null
  $refusal = $null
  try { & $workspace } catch { $refusal = $_ }
  if (($events -join '|') -cne 'Get-Acl W:\' -or $null -ne $writtenAcl) { throw "Existing W: changed disk or ACL state in $name" }
  if ($accept -and $null -ne $refusal) { throw "Valid ACL refused in $name`: $refusal" }
  if (-not $accept -and ($null -eq $refusal -or $refusal.Exception.Message -notmatch 'refusing to start sshd')) {
    throw "Expected boot's ACL refusal for $name; got: $refusal"
  }
}

Assert-ExactSids (Get-WorkAllowedSids)
$script:events = [System.Collections.Generic.List[string]]::new()
$privilegedRules = @((New-ExistingRule $systemSid 'FullControl'), (New-ExistingRule $adminSid 'FullControl'))
$validRules = $privilegedRules + (New-ExistingRule $fixtureAgentSid 'Modify')
$cases = @(
  @{ Name = 'trusted Administrators owner'; Owner = $adminSid; Rules = $validRules; Protected = $true; Accept = $true }
  @{ Name = 'trusted SYSTEM owner'; Owner = $systemSid; Rules = $validRules; Protected = $true; Accept = $true }
  @{ Name = 'BUILTIN Users'; Owner = $adminSid; Rules = $validRules + (New-ExistingRule 'S-1-5-32-545' 'Modify'); Protected = $true; Accept = $false }
  @{ Name = 'Everyone'; Owner = $adminSid; Rules = $validRules + (New-ExistingRule 'S-1-1-0' 'Modify'); Protected = $true; Accept = $false }
  @{ Name = 'foreign owner alone'; Owner = $fixtureAgentSid; Rules = $validRules; Protected = $true; Accept = $false }
  @{ Name = 'unprotected DACL'; Owner = $adminSid; Rules = $validRules; Protected = $false; Accept = $false }
  @{ Name = 'missing agent SID'; Owner = $adminSid; Rules = $privilegedRules; Protected = $true; Accept = $false }
  @{ Name = 'agent FullControl'; Owner = $adminSid; Rules = $privilegedRules + (New-ExistingRule $fixtureAgentSid 'FullControl'); Protected = $true; Accept = $false }
  @{ Name = 'agent DeleteSubdirectoriesAndFiles'; Owner = $adminSid; Rules = $privilegedRules + (New-ExistingRule $fixtureAgentSid 'Modify, DeleteSubdirectoriesAndFiles'); Protected = $true; Accept = $false }
  @{ Name = 'agent ChangePermissions'; Owner = $adminSid; Rules = $privilegedRules + (New-ExistingRule $fixtureAgentSid 'Modify,ChangePermissions'); Protected = $true; Accept = $false }
  @{ Name = 'agent TakeOwnership'; Owner = $adminSid; Rules = $privilegedRules + (New-ExistingRule $fixtureAgentSid 'Modify,TakeOwnership'); Protected = $true; Accept = $false }
  @{ Name = 'agent ACE missing ContainerInherit'; Owner = $adminSid; Rules = $privilegedRules + (New-ExistingRule $fixtureAgentSid 'Modify' 'ObjectInherit'); Protected = $true; Accept = $false }
  @{ Name = 'agent ACE missing ObjectInherit'; Owner = $adminSid; Rules = $privilegedRules + (New-ExistingRule $fixtureAgentSid 'Modify' 'ContainerInherit'); Protected = $true; Accept = $false }
  # Append Deny without removing any valid Allow entry; checking only for the
  # presence of required Allow entries must not admit this ACL.
  @{ Name = 'Deny for a required SID'; Owner = $adminSid; Rules = $validRules + (New-ExistingRule $systemSid 'ReadData' $inheritBoth 'Deny'); Protected = $true; Accept = $false }
)
$failures = @()
try { Test-RawWorkAcl } catch { $failures += $_.Exception.Message }
foreach ($case in $cases) {
  try { Test-ExistingWorkAcl @case } catch { $failures += $_.Exception.Message }
}
if ($failures.Count) { throw ($failures -join "`n") }
