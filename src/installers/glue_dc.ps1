param([switch]$Go, [switch]$ResetPassword)
# ======================================================================
# GBC_Action1, script 1 of 2.  Run this on a domain controller as a domain admin.
#   .\GBC_Action1_1_DC.ps1                      shows what it would do, changes nothing
#   .\GBC_Action1_1_DC.ps1 -Go                  does it
#   .\GBC_Action1_1_DC.ps1 -Go -ResetPassword   also sets a new password on an existing account
# Only Active Directory and Group Policy are touched. It needs no WinRM to anything.
# When it has finished, run GBC_Action1_2_HV.ps1 on the first Hyper-V host.
# Before you run it, set $HostNames below to your two Hyper-V hosts (the script stops until you do).
# ======================================================================
& {
$ErrorActionPreference = 'Stop'
$Account = 'svc_gbcpatch'
$GuiGroup = 'GBC-Patch-Admins'
$HostNames = @('SITEAHV01', 'SITEBHV01')   # EDIT: your two Hyper-V hosts (examples here)
if ($HostNames -contains 'SITEAHV01') { throw 'Edit $HostNames at the top of this script first (the host names are still the examples).' }
$GuiUsers = @($env:USERNAME)
$UserOu = ''
$BackupDir = 'C:\GBC_GpoBackup'

function Say([string]$t, [string]$c = 'Gray') { Write-Host $t -ForegroundColor $c }
function Act([string]$What, [scriptblock]$Do) {
    if ($Go) { Say "DO    $What" 'Cyan'; & $Do } else { Say "PLAN  $What" 'DarkGray' }
}
function New-Pw {
    $chars = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
    $r = New-Object Security.Cryptography.RNGCryptoServiceProvider
    $b = New-Object byte[] 24
    $r.GetBytes($b)
    (-join ($b | ForEach-Object { $chars[$_ % $chars.Length] })) + '!9aZ'
}
function Test-InGroup([string]$Group, $Obj) {
    if (-not $Obj) { return $false }
    try { return (@(Get-ADGroupMember -Identity $Group -ErrorAction Stop | Where-Object { $_.distinguishedName -eq $Obj.DistinguishedName }).Count -gt 0) } catch { return $false }
}

Import-Module 'ActiveDirectory', 'GroupPolicy'
$Dc = $env:COMPUTERNAME
try { $null = Get-ADDomainController -Identity $Dc } catch { $Dc = (Get-ADDomainController -Discover).Name }
$PSDefaultParameterValues['*-AD*:Server'] = $Dc
$PSDefaultParameterValues['*-GP*:Server'] = $Dc
$dom = Get-ADDomain
$Nb = $dom.NetBIOSName
$Dns = $dom.DNSRoot
$DomDn = $dom.DistinguishedName
Say "Domain $Dns (NetBIOS $Nb), working on $Dc. Mode: $(if ($Go) { 'LIVE' } else { 'PLAN ONLY' })" 'Yellow'

# ---------------------------------------------------------------- 1 the service account
Say '1. Service account' 'Yellow'
$user = Get-ADUser -Filter "SamAccountName -eq '$Account'"
$Plain = ''
if ($Go -and ((-not $user) -or $ResetPassword)) {
    Say "Password for $Nb\$Account. It runs the service, and it is an administrator on the servers, so make it long." 'Yellow'
    $s1 = Read-Host 'Type a password, or press Enter to generate one' -AsSecureString
    $Plain = (New-Object Management.Automation.PSCredential 'x', $s1).GetNetworkCredential().Password
    if ($Plain.Length -eq 0) {
        $Plain = New-Pw
        Say "Generated password (shown once, put it in your password manager now, script 2 asks for it): $Plain" 'Green'
    } else {
        $s2 = Read-Host 'Type it again' -AsSecureString
        $Plain2 = (New-Object Management.Automation.PSCredential 'x', $s2).GetNetworkCredential().Password
        if ($Plain -ne $Plain2) { throw 'The two passwords differ. Nothing was changed.' }
    }
}
if (-not $user) {
    Act "create $Nb\$Account (enabled, password never expires, cannot change password)" {
        $a = @{ Name = $Account; SamAccountName = $Account; UserPrincipalName = "$Account@$Dns"; AccountPassword = (ConvertTo-SecureString $Plain -AsPlainText -Force); Enabled = $true; PasswordNeverExpires = $true; CannotChangePassword = $true; Description = 'GBC patch orchestration service account (runs the GBC_Action1 service)' }
        if ($UserOu) { $a['Path'] = $UserOu }
        New-ADUser @a
    }
    if ($Go) { $user = Get-ADUser -Identity $Account }
} elseif ($ResetPassword) {
    Act "set a new password on $Nb\$Account" { Set-ADAccountPassword -Identity $Account -Reset -NewPassword (ConvertTo-SecureString $Plain -AsPlainText -Force) }
} else {
    Say "  $Nb\$Account already exists, its password is left alone (use -ResetPassword to change it)."
}

# ---------------------------------------------------------------- 2 website sign-in group
Say '2. Group for signing in to the website' 'Yellow'
if (-not (Get-ADGroup -Filter "Name -eq '$GuiGroup'")) {
    Act "create group $GuiGroup" { New-ADGroup -Name $GuiGroup -GroupScope Global -GroupCategory Security -Description 'May sign in to the GBC_Action1 patch orchestration website' }
}
foreach ($u in $GuiUsers) {
    $uo = Get-ADUser -Filter "SamAccountName -eq '$u'"
    if (-not $uo) { Say "  user $u not found, so not added to $GuiGroup" 'Red'; continue }
    if (-not (Test-InGroup $GuiGroup $uo)) { Act "add $($uo.Name) to $GuiGroup" { Add-ADGroupMember -Identity $GuiGroup -Members $uo } }
}

# ---------------------------------------------------------------- 3 rights on the domain controllers
Say '3. Rights on the domain controllers' 'Yellow'
if (Test-InGroup 'Administrators' $user) {
    Say "  $Account is already in the domain Administrators group."
} else {
    Act "add $Account to the domain Administrators group (needed to reboot and check the DCs; this is domain-admin equivalent)" { Add-ADGroupMember -Identity 'Administrators' -Members $user }
}

# ---------------------------------------------------------------- 4 Log on as a service in Group Policy
Say '4. Log on as a service (Group Policy)' 'Yellow'
$sidText = "<SID of $Account>"
if ($user) { $sidText = $user.SID.Value }
$Sysvol = "\\$Dc\SYSVOL\$Dns\Policies"
$seen = @{}
$found = 0
foreach ($h in $HostNames) {
    $comp = Get-ADComputer -Identity $h
    $ou = $comp.DistinguishedName -replace '^CN=[^,]+,', ''
    $links = @()
    try { $links = @((Get-GPInheritance -Target $ou).InheritedGpoLinks | Where-Object { $_.Enabled }) } catch { $links = @((Get-GPInheritance -Target $DomDn).InheritedGpoLinks | Where-Object { $_.Enabled }) }
    foreach ($l in $links) {
        $gid = $l.GpoId.ToString().ToUpper()
        if ($seen.ContainsKey($gid)) { continue }
        $seen[$gid] = $true
        $base = "$Sysvol\{$gid}"
        $inf = "$base\Machine\Microsoft\Windows NT\SecEdit\GptTmpl.inf"
        if (-not (Test-Path -LiteralPath $inf)) { continue }
        $txt = [IO.File]::ReadAllText($inf)
        $m = [regex]::Match($txt, '(?m)^SeServiceLogonRight\s*=\s*([^\r\n]*)')
        if (-not $m.Success) { continue }
        $found++
        if ($m.Groups[1].Value.Contains($sidText)) { Say "  GPO '$($l.DisplayName)' already lists $Account."; continue }
        Act "back up GPO '$($l.DisplayName)' to $BackupDir, then add $Account to its Log on as a service list" {
            if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir | Out-Null }
            Backup-GPO -Guid $gid -Path $BackupDir | Out-Null
            $cur = $m.Groups[1].Value.Trim()
            $new = '*' + $sidText
            if ($cur) { $new = $cur + ',*' + $sidText }
            $txt2 = $txt.Substring(0, $m.Groups[1].Index) + $new + $txt.Substring($m.Groups[1].Index + $m.Groups[1].Length)
            [IO.File]::WriteAllText($inf, $txt2, [Text.Encoding]::Unicode)
            $ini = "$base\GPT.INI"
            $iniTxt = [IO.File]::ReadAllText($ini)
            $vm = [regex]::Match($iniTxt, '(?m)^Version\s*=\s*(\d+)')
            if ($vm.Success) {
                $nv = [int64]$vm.Groups[1].Value + 1
                $iniNew = $iniTxt.Substring(0, $vm.Groups[1].Index) + $nv + $iniTxt.Substring($vm.Groups[1].Index + $vm.Groups[1].Length)
                [IO.File]::WriteAllText($ini, $iniNew, [Text.Encoding]::ASCII)
                Set-ADObject -Identity "CN={$gid},CN=Policies,CN=System,$DomDn" -Replace @{ versionNumber = [int]$nv }
            }
        }
    }
}
if ($found -eq 0) { Say '  No Group Policy that applies to the hypervisors sets Log on as a service, so the local grant that script 2 makes is enough.' }

# ---------------------------------------------------------------- 5 replication
Say '5. Replication' 'Yellow'
Act 'push the changes to the other domain controllers (repadmin /syncall)' { & repadmin.exe /syncall /AdeP | Out-Null }

$PSDefaultParameterValues.Remove('*-AD*:Server')
$PSDefaultParameterValues.Remove('*-GP*:Server')
Say 'Done.' 'Yellow'
if (-not $Go) { Say 'That was the plan. Run it again with -Go to do it.' 'Yellow' }
else {
    Say "Give replication a minute or two, then run GBC_Action1_2_HV.ps1 on the first Hyper-V host (plan first, then -Go)." 'Green'
    Say "Script 2 asks for the password of $Nb\$Account." 'Green'
}
}
