<#
.SYNOPSIS
    Disables AD user accounts and (where the domain has one) moves them to that domain's Disabled OU.

.DESCRIPTION
    - Runs in WHATIF mode by default. Nothing is changed unless -Execute is supplied.
    - Per-environment config (DC, Disabled OU, Admin OUs) lives in the $EnvironmentConfig block below.
    - If an environment has no Disabled OU ($null), the account is disabled only and not moved.
    - Any account whose DN sits under one of the environment's Admin OUs is SKIPPED (safety exclusion).
    - A CSV log of every decision is written at the end (also in WhatIf mode).

.PARAMETER Environment
    Which environment to act on. Must match a key in $EnvironmentConfig.

.PARAMETER SamAccountName
    One or more sAMAccountNames.

.PARAMETER Path
    A .txt file (one sAMAccountName per line) or a .csv file with a SamAccountName column.

.PARAMETER Execute
    Actually make changes. Without this switch the script behaves as if -WhatIf was specified.

.PARAMETER Credential
    Optional credential for the target domain (use if you are not running as an account with rights there).

.PARAMETER Reason
    Short reason or ticket reference (mandatory). Written to the account's Notes field as:
    "Disabled by DOMAIN\user on yyyy-MM-dd - <Reason>". Any existing notes are kept below it.

.EXAMPLE
    .\Disable-ADUsersMultiDomain.ps1 -Environment DomainA-Prod -Path .\leavers.txt -Reason "Leaver INC12345"
    Dry run (WhatIf) against DomainA-Prod.

.EXAMPLE
    .\Disable-ADUsersMultiDomain.ps1 -Environment DomainA-Prod -Path .\leavers.txt -Reason "Leaver INC12345" -Execute
    Makes the changes for real.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [string]$Environment,

    # Short reason / ticket ref written to the account's Notes field, e.g. "Leaver - INC12345"
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Reason,

    [string[]]$SamAccountName,

    [string]$Path,

    [switch]$Execute,

    [pscredential]$Credential,

    [string]$LogPath = (Join-Path -Path $PSScriptRoot -ChildPath ("DisableUsers_{0:yyyyMMdd_HHmmss}.csv" -f (Get-Date)))
)

# ----------------------------------------------------------------------------
# SAFETY DEFAULT: WhatIf unless -Execute is explicitly passed
# ----------------------------------------------------------------------------
if (-not $Execute) { $WhatIfPreference = $true }

# Effective state (also true if the caller passed -Execute -WhatIf, or has $WhatIfPreference set globally)
$isWhatIf = [bool]$WhatIfPreference

if ($isWhatIf) {
    Write-Host "*** WHATIF MODE - no changes will be made. Use -Execute to apply. ***" -ForegroundColor Yellow
}
else {
    Write-Host "*** EXECUTE MODE - changes WILL be made. ***" -ForegroundColor Red
}

# ----------------------------------------------------------------------------
# ENVIRONMENT CONFIG - EDIT THIS BLOCK
#   Server      : a DC (or domain FQDN) to target in that domain
#   DisabledOU  : DN of the Disabled OU, or $null if the domain has none (disable only, no move)
#   AdminOUs    : array of DNs to EXCLUDE entirely (child OUs are covered too)
# ----------------------------------------------------------------------------
$EnvironmentConfig = @{
    'DomainA-Prod' = @{
        Server     = 'dc01.domainA.corp.local'
        DisabledOU = 'OU=Disabled Users,OU=Users,DC=domainA,DC=corp,DC=local'
        AdminOUs   = @('OU=Admin Accounts,DC=domainA,DC=corp,DC=local')
    }
    'DomainB-Prod' = @{
        Server     = 'dc01.domainB.corp.local'
        DisabledOU = $null   # no Disabled OU in this domain - disable only
        AdminOUs   = @('OU=Admins,DC=domainB,DC=corp,DC=local')
    }
    'DomainC-Prod' = @{
        Server     = 'dc01.domainC.corp.local'
        DisabledOU = 'OU=Disabled,DC=domainC,DC=corp,DC=local'
        AdminOUs   = @('OU=Privileged,DC=domainC,DC=corp,DC=local')
    }
    'DomainC-NonProd' = @{
        Server     = 'dc01.nonprod.domainC.corp.local'
        DisabledOU = 'OU=Disabled,DC=nonprod,DC=domainC,DC=corp,DC=local'
        AdminOUs   = @('OU=Admins,DC=nonprod,DC=domainC,DC=corp,DC=local')
    }
}

# ----------------------------------------------------------------------------
# Validate inputs
# ----------------------------------------------------------------------------
if (-not $EnvironmentConfig.ContainsKey($Environment)) {
    throw "Unknown environment '$Environment'. Valid values: $($EnvironmentConfig.Keys -join ', ')"
}

if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    throw "ActiveDirectory PowerShell module is not installed on this machine."
}
Import-Module ActiveDirectory -ErrorAction Stop

$cfg = $EnvironmentConfig[$Environment]

# Build the user list
$users = @()
if ($SamAccountName) { $users += $SamAccountName }
if ($Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "Input file not found: $Path" }
    if ([IO.Path]::GetExtension($Path) -ieq '.csv') {
        $users += (Import-Csv -LiteralPath $Path).SamAccountName
    }
    else {
        $users += Get-Content -LiteralPath $Path
    }
}
$users = $users | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique
if (-not $users) { throw "No users supplied. Use -SamAccountName and/or -Path." }

# Note written to the account's Notes field (AD attribute 'info'), e.g.
#   "Disabled by CORP\jsmith on 2026-12-14 - Leaver INC12345"
$performedBy = "$env:USERDOMAIN\$env:USERNAME"
$noteText    = "Disabled by $performedBy on $(Get-Date -Format 'yyyy-MM-dd') - $Reason"

# Common AD parameters
$adParams = @{ Server = $cfg.Server }
if ($Credential) { $adParams['Credential'] = $Credential }

# Sanity check: confirm DC reachable and the Disabled OU actually exists
try { $null = Get-ADDomain @adParams -ErrorAction Stop }
catch { throw "Cannot reach $($cfg.Server): $($_.Exception.Message)" }

if ($cfg.DisabledOU) {
    try { $null = Get-ADOrganizationalUnit -Identity $cfg.DisabledOU @adParams -ErrorAction Stop }
    catch { throw "Disabled OU not found in $Environment : $($cfg.DisabledOU)" }
}

Write-Host ("Environment : {0}" -f $Environment)
Write-Host ("Server      : {0}" -f $cfg.Server)
Write-Host ("Disabled OU : {0}" -f $(if ($cfg.DisabledOU) { $cfg.DisabledOU } else { '<none - disable only>' }))
Write-Host ("Admin OUs   : {0}" -f ($cfg.AdminOUs -join ' | '))
Write-Host ("Users       : {0}" -f $users.Count)
Write-Host ""

# ----------------------------------------------------------------------------
# Helper: is a DN inside one of the given OUs (or their children)?
# ----------------------------------------------------------------------------
function Test-DnUnderOu {
    param([string]$DistinguishedName, [string[]]$OuDnList)
    foreach ($ou in $OuDnList) {
        if (-not $ou) { continue }
        if ($DistinguishedName -like "*,$ou") { return $true }   # -like is case-insensitive
    }
    return $false
}

# ----------------------------------------------------------------------------
# Main loop
# ----------------------------------------------------------------------------
$results = New-Object System.Collections.Generic.List[object]

foreach ($sam in $users) {
    $row = [ordered]@{
        Timestamp      = Get-Date -Format 's'
        Environment    = $Environment
        Mode           = $(if ($isWhatIf) { 'WHATIF' } else { 'EXECUTE' })
        SamAccountName = $sam
        OriginalDN     = ''
        OriginalOU     = ''   # parent container the account lived in before the change (restore target)
        MovedToOU      = ''   # blank if the account was not moved
        ObjectGUID     = ''   # stable ID - still valid after moves/renames
        WasEnabled     = ''
        Action         = ''
        Result         = ''
        Detail         = ''
    }

    try {
        $safeSam = $sam.Replace("'", "''")
        $found = @(Get-ADUser -Filter "SamAccountName -eq '$safeSam'" -Properties Enabled, DistinguishedName, info @adParams -ErrorAction Stop)

        if ($found.Count -eq 0) {
            $row.Action = 'None'; $row.Result = 'NotFound'; $row.Detail = 'No matching user in this domain'
            Write-Warning "$sam : not found in $Environment"
            $results.Add([pscustomobject]$row); continue
        }
        if ($found.Count -gt 1) {
            $row.Action = 'None'; $row.Result = 'Skipped'; $row.Detail = "Ambiguous - $($found.Count) matches"
            Write-Warning "$sam : ambiguous ($($found.Count) matches), skipping"
            $results.Add([pscustomobject]$row); continue
        }

        $user = $found[0]
        $row.OriginalDN = $user.DistinguishedName
        # Strip the first RDN (CN=...) to get the parent container; handles escaped commas like "CN=Doe\, Jane,OU=..."
        $row.OriginalOU = $user.DistinguishedName -replace '^(?:\\.|[^,\\])+,', ''
        $row.ObjectGUID = $user.ObjectGUID.ToString()
        $row.WasEnabled = $user.Enabled

        # SAFETY: admin OU exclusion
        if (Test-DnUnderOu -DistinguishedName $user.DistinguishedName -OuDnList $cfg.AdminOUs) {
            $row.Action = 'None'; $row.Result = 'Skipped'; $row.Detail = 'Account is in an Admin OU (excluded)'
            Write-Warning "$sam : in Admin OU - SKIPPED ($($user.DistinguishedName))"
            $results.Add([pscustomobject]$row); continue
        }

        $actions = @()

        # Step 1: disable
        if ($user.Enabled) {
            Disable-ADAccount -Identity $user.DistinguishedName @adParams -WhatIf:$isWhatIf -ErrorAction Stop
            $actions += 'Disable'
        }
        else {
            Write-Host "$sam : already disabled" -ForegroundColor DarkGray
        }

        # Step 1b: stamp the Notes field (AD attribute 'info'). Done before the move so the DN is still valid.
        # Only stamped when we are actually disabling or moving this account. Existing notes are preserved.
        $needsMove = $cfg.DisabledOU -and -not (Test-DnUnderOu -DistinguishedName $user.DistinguishedName -OuDnList @($cfg.DisabledOU))
        if ($user.Enabled -or $needsMove) {
            $newInfo = if ($user.info) { "$noteText`r`n$($user.info)" } else { $noteText }
            if ($newInfo.Length -gt 1024) {   # 'info' attribute limit
                Write-Warning "$sam : existing notes too long to prepend; note NOT written"
                $row.Detail = 'Notes field too long - note not written'
            }
            else {
                Set-ADUser -Identity $user.DistinguishedName -Replace @{ info = $newInfo } @adParams -WhatIf:$isWhatIf -ErrorAction Stop
                $actions += 'Note'
            }
        }

        # Step 2: move (only if this domain has a Disabled OU and user isn't already in it)
        if ($cfg.DisabledOU) {
            if (Test-DnUnderOu -DistinguishedName $user.DistinguishedName -OuDnList @($cfg.DisabledOU)) {
                Write-Host "$sam : already in Disabled OU" -ForegroundColor DarkGray
            }
            else {
                Move-ADObject -Identity $user.DistinguishedName -TargetPath $cfg.DisabledOU @adParams -WhatIf:$isWhatIf -ErrorAction Stop
                $actions += 'Move'
                $row.MovedToOU = $cfg.DisabledOU
            }
        }

        $row.Action = if ($actions) { $actions -join '+' } else { 'None' }
        $row.Result = if ($isWhatIf) { 'WhatIf' } else { 'Success' }
        if (-not $actions) { $row.Detail = 'Nothing to do (already compliant)' }
    }
    catch {
        $row.Result = 'Error'
        $row.Detail = $_.Exception.Message
        Write-Error "$sam : $($_.Exception.Message)"
    }

    $results.Add([pscustomobject]$row)
}

# ----------------------------------------------------------------------------
# Summary + log
# ----------------------------------------------------------------------------
Write-Host ""
Write-Host "---- Summary ($Environment) ----"
$results | Group-Object Result | Sort-Object Name | ForEach-Object { "{0,-10} {1}" -f $_.Name, $_.Count } | Write-Host

try {
    # Export-Csv supports ShouldProcess, so it must be explicitly exempted or WhatIf mode would skip the log.
    $results | Export-Csv -LiteralPath $LogPath -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false -ErrorAction Stop
    Write-Host "Log written to: $LogPath"
}
catch {
    Write-Warning "Could not write log file: $($_.Exception.Message)"
}

if ($isWhatIf) {
    Write-Host "`nThis was a WhatIf run. Re-run with -Execute to apply changes." -ForegroundColor Yellow
}