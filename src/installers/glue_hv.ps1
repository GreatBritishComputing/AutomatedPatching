param([switch]$Go)
# ======================================================================
# GBC_Action1, script 2 of 2.
# Run it on the first Hyper-V host (the one named in $StarterHost below), in an elevated PowerShell, signed in as a domain admin.
# Run GBC_Action1_1_DC.ps1 on a domain controller first.
# First edit the environment block just below: the domain, host names and addresses are examples.
#   .\GBC_Action1_2_HV.ps1        shows what it would do, changes nothing
#   .\GBC_Action1_2_HV.ps1 -Go    does it
# It installs on this host and, over WinRM, on the other hypervisor. It needs WinRM
# from here to that hypervisor, the six patch targets and the Veeam server.
# ======================================================================
& {
$ErrorActionPreference = 'Stop'
$Account = 'svc_gbcpatch'
# ---------------------------------------------------------------------------------------------
# EDIT THIS BLOCK FOR YOUR ENVIRONMENT. Everything here is an example. The script stops until the domain is changed.
# Host and VM names must be what Hyper-V, the clusters and DNS call them. Site names are free text (SITEA, SITEB below).
# ---------------------------------------------------------------------------------------------
$Domain = 'ad.example.com'                      # AD DNS domain
$Port = 8443                                    # HTTPS port of the website on each Hyper-V host
$CertTemplate = 'WebServer'                     # AD CS template tried first for the website certificate
$CertTemplate2 = 'Machine'                      # fallback template
$HostNames = @('SITEAHV01', 'SITEBHV01')        # the two Hyper-V hosts, one per site
$StarterHost = 'SITEAHV01'                      # the host that runs the scheduled checks and starts automatic cycles
$ServerNodes = @('SITEAEX01', 'SITEASQL01', 'SITEADC01', 'SITEBEX01', 'SITEBSQL01', 'SITEBDC01')   # the six patch targets (VMs): Exchange, SQL, DC per site
$DcNodes = @('SITEADC01', 'SITEBDC01')
$SqlNodes = @('SITEASQL01', 'SITEBSQL01')
$VeeamServer = 'VEEAM01'                        # Veeam Backup and Replication server
$ExchangeFirst = 'SITEAEX01'
$Witness = 'WITNESS01'                          # file share witness host of the clusters (reachability is only noted)
$Canary = 'SITEBCANARY01'                       # a low-risk VM that is patched, rebooted and watched before the real servers
$SidesCfg = 'SITEB=SITEBEX01,SITEBSQL01,SITEBDC01;SITEA=SITEAEX01,SITEASQL01,SITEADC01'   # Site=Exchange,SQL,DC; the sides are patched in this order
$HostsCfg = 'SITEA=SITEAHV01;SITEB=SITEBHV01'   # Site=Hyper-V host
$HomeEx = 'SITEAEX01'                           # Exchange server the databases normally live on
$HomeSql = 'SITEASQL01'                         # SQL Server that is normally the AG primary
$LinuxHosts = ''                                # optional Ubuntu VMs as Name=IP,Name=IP (for example 'LINUXVM1=192.0.2.11,LINUXVM2=192.0.2.12'); '' = none
$RcBase = ''                                    # optional RollCall address (for example https://rollcall.example.com:8101); '' = RollCall is not paused
$A1Org = ''                                     # Action1 organisation id (or enter it on the website under Settings)
$A1Client = ''                                  # Action1 API client id (or enter it on the website under Settings)
if ($Domain -eq 'ad.example.com') { throw 'Edit the environment block at the top of this script first (the domain and host names are still the examples).' }

function Say([string]$t, [string]$c = 'Gray') { Write-Host $t -ForegroundColor $c }
function Act([string]$What, [scriptblock]$Do) {
    if ($Go) { Say "DO    $What" 'Cyan'; & $Do } else { Say "PLAN  $What" 'DarkGray' }
}
function Test-Tcp([string]$H, [int]$P) {
    $addrs = @()
    try { $addrs = @([Net.Dns]::GetHostAddresses($H) | Where-Object { $_.AddressFamily -eq 'InterNetwork' }) } catch { return $false }
    foreach ($ip in $addrs) {
        try {
            $c = New-Object Net.Sockets.TcpClient
            $a = $c.BeginConnect($ip, $P, $null, $null)
            $ok = $a.AsyncWaitHandle.WaitOne(2500, $false) -and $c.Connected
            $c.Close()
            if ($ok) { return $true }
        } catch { }
    }
    return $false
}
function Invoke-OnHost([string]$H, [scriptblock]$Sb, [object[]]$ArgList = @()) {
    if ($H -ieq $env:COMPUTERNAME) { & $Sb @ArgList } else { Invoke-Command -ComputerName $H -ScriptBlock $Sb -ArgumentList $ArgList }
}

$me = $env:COMPUTERNAME
$prin = New-Object -TypeName Security.Principal.WindowsPrincipal -ArgumentList ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $prin.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this in an elevated PowerShell (Run as administrator).' }
if ($HostNames -notcontains $me) { throw "Run this on one of $($HostNames -join ' or '), not on $me." }
Say "Running on $me. Mode: $(if ($Go) { 'LIVE' } else { 'PLAN ONLY' })" 'Yellow'

# ---------------------------------------------------------------- the service account
$sid = $null
foreach ($n in @("$Account@$Domain", "$($env:USERDOMAIN)\$Account")) {
    if (-not $sid) {
        try { $sid = (New-Object -TypeName Security.Principal.NTAccount -ArgumentList $n).Translate([Security.Principal.SecurityIdentifier]) } catch { $sid = $null }
    }
}
if ($sid) {
    $Acct = $sid.Translate([Security.Principal.NTAccount]).Value
    $SidText = $sid.Value
    Say "Service account: $Acct" 'Yellow'
} else {
    if ($Go) { throw "Cannot find $Account in the domain. Run GBC_Action1_1_DC.ps1 -Go on a domain controller first, and give replication a minute." }
    $Acct = "$($env:USERDOMAIN)\$Account"
    $SidText = "<SID of $Account>"
    Say "NOTE: $Account does not exist yet (script 1 has not been run with -Go), so this is only a plan." 'DarkYellow'
}

# ---------------------------------------------------------------- 0 WinRM paths from here
Say "0. WinRM (TCP 5985) from $me" 'Yellow'
$need = @($HostNames | Where-Object { $_ -ine $me }) + @($ServerNodes) + @($VeeamServer)
$closed = @()
foreach ($n in $need) {
    if (Test-Tcp $n 5985) { Say "  $n open" } else { Say "  $n CLOSED" 'Red'; $closed += $n }
}
if ($closed.Count -gt 0) {
    if ($Go) { throw "WinRM is closed from $me to: $($closed -join ', '). Open those paths first (Windows firewall GPO and UniFi), then run this again." }
    Say '  A -Go run would stop here until those are open.' 'DarkYellow'
}

# ---------------------------------------------------------------- secrets (only when doing it)
$Plain = ''
$A1Plain = ''
$cred = $null
if ($Go) {
    Add-Type -AssemblyName System.DirectoryServices.AccountManagement
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $p1 = Read-Host "Password of $Acct (the one set or generated by script 1)" -AsSecureString
        $Plain = (New-Object Management.Automation.PSCredential 'x', $p1).GetNetworkCredential().Password
        $good = $true
        try {
            $ctx = New-Object -TypeName DirectoryServices.AccountManagement.PrincipalContext -ArgumentList ([DirectoryServices.AccountManagement.ContextType]::Domain), $Domain
            $good = $ctx.ValidateCredentials($Account, $Plain)
        } catch { Say "  Could not check that password against AD ($($_.Exception.Message)); carrying on." 'DarkYellow'; $good = $true }
        if ($good -and $Plain.Length -gt 0) { break }
        Say '  That password is wrong for this account.' 'Red'
        $Plain = ''
    }
    if (-not $Plain) { throw 'No working password was given. Nothing was changed.' }
    $a1s = Read-Host 'Action1 API client secret (press Enter to type it into the website later)' -AsSecureString
    $A1Plain = (New-Object Management.Automation.PSCredential 'x', $a1s).GetNetworkCredential().Password.Trim()
    $cred = New-Object -TypeName Management.Automation.PSCredential -ArgumentList $Acct, (ConvertTo-SecureString $Plain -AsPlainText -Force)
}

# ---------------------------------------------------------------- 1 Exchange role
Say '1. Exchange permission for the service account' 'Yellow'
$roleCmd = "Add-RoleGroupMember 'Server Management' -Member '$Account'"
Act "add $Account to the Exchange 'Server Management' role group (through $ExchangeFirst)" {
    $xs = $null
    $xm = $null
    try {
        $xs = New-PSSession -ConfigurationName Microsoft.Exchange -ConnectionUri "http://$ExchangeFirst.$Domain/PowerShell/" -Authentication Kerberos
        $xm = Import-PSSession $xs -CommandName Add-RoleGroupMember -AllowClobber -DisableNameChecking -WarningAction SilentlyContinue
        try { Add-RoleGroupMember 'Server Management' -Member $Account -ErrorAction Stop; Say '  added' } catch { if ($_.Exception.Message -match 'already') { Say '  already a member' } else { throw } }
    } catch {
        Say "  MANUAL STEP: in the Exchange Management Shell run: $roleCmd" 'Red'
        Say "  (the automatic attempt said: $($_.Exception.Message))" 'DarkYellow'
    } finally {
        if ($xm) { Remove-Module $xm.Name -Force -ErrorAction SilentlyContinue }
        if ($xs) { Remove-PSSession $xs -ErrorAction SilentlyContinue }
    }
}

# ---------------------------------------------------------------- 2 local administrator
Say '2. Local administrator rights for the service account' 'Yellow'
$AdminTargets = @($HostNames) + @($ServerNodes | Where-Object { $DcNodes -notcontains $_ }) + @($VeeamServer) + @($Canary)
# Every other Windows guest the engine patches and reboots needs the same right, so find them on both hosts.
foreach ($h in $HostNames) {
    try {
        $guestNames = @(Invoke-OnHost $h { Get-VM | Where-Object { ([string]$_.Name -match '^[A-Za-z]{3}WIN') -and ([string]$_.Name -notmatch '_replica$') } | ForEach-Object { ([string]$_.Name -split '\.')[0] } })
        $AdminTargets += $guestNames
    } catch { Say "  could not list the guests on ${h}: $($_.Exception.Message)" 'Red' }
}
$AdminTargets = @($AdminTargets | Where-Object { $_ -and ($DcNodes -notcontains $_) } | Sort-Object -Unique)
foreach ($t in $AdminTargets) {
    Act "add $Acct to local Administrators on $t" {
        $r = Invoke-OnHost $t { param($a) try { Add-LocalGroupMember -Group 'Administrators' -Member $a -ErrorAction Stop; 'added' } catch { if ($_.Exception.Message -match 'already a member') { 'already a member' } else { throw } } } @($Acct)
        Say "  ${t}: $r"
    }
}
Say "  (the two DCs get their rights from script 1, through the domain Administrators group)"

# ---------------------------------------------------------------- 3 SQL
Say '3. SQL Server access for the service account' 'Yellow'
foreach ($n in $SqlNodes) {
    Act "create the SQL login for $Acct on $n and grant CONNECT SQL, VIEW SERVER STATE, ALTER ANY AVAILABILITY GROUP, VIEW ANY DEFINITION" {
        $r = Invoke-OnHost $n {
            param($a)
            $q = "IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$a') CREATE LOGIN [$a] FROM WINDOWS; GRANT CONNECT SQL TO [$a]; GRANT VIEW SERVER STATE TO [$a]; GRANT ALTER ANY AVAILABILITY GROUP TO [$a]; GRANT VIEW ANY DEFINITION TO [$a];"
            $c = New-Object System.Data.SqlClient.SqlConnection 'Server=localhost;Integrated Security=True;Connect Timeout=15'
            $c.Open()
            try { $cmd = $c.CreateCommand(); $cmd.CommandText = $q; [void]$cmd.ExecuteNonQuery() } finally { $c.Close() }
            'done'
        } @($Acct)
        Say "  ${n}: $r"
    }
}

#@@FILES@@

# ---------------------------------------------------------------- what runs on each hypervisor
$Pass1 = {
    param($F, $Dom, $Tmpl, $Tmpl2)
    $ErrorActionPreference = 'Stop'
    $inst = 'C:\Program Files\GBC_Action1'
    $data = 'C:\ProgramData\GBC_Action1'
    $stf = "$data\state.json"
    if (Test-Path $stf) {
        $st = $null
        try { $st = Get-Content -Raw $stf | ConvertFrom-Json } catch { $st = $null }
        if ($st -and (@('Running', 'Handoff') -contains [string]$st.Status)) {
            throw "A patch cycle is in progress on $env:COMPUTERNAME (status $($st.Status)). Not touching the service. Finish or abort it on the website, then run this again."
        }
    }
    $svc = Get-Service GBC_Action1 -ErrorAction SilentlyContinue
    if ($svc -and ($svc.Status -ne 'Stopped')) { Stop-Service GBC_Action1 -Force; $svc.WaitForStatus('Stopped', '00:01:00') }
    foreach ($d in @($inst, $data, "$data\logs")) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d | Out-Null } }
    foreach ($k in @($F.Keys)) { [IO.File]::WriteAllText((Join-Path $inst $k), [string]$F[$k], (New-Object Text.UTF8Encoding($true))) }

    $csc = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path $csc)) { throw "csc.exe not found at $csc" }
    $sma = [psobject].Assembly.Location
    $ErrorActionPreference = 'Continue'
    $out = & $csc /nologo /target:exe /optimize+ "/out:$inst\GBC_Action1.exe" /r:System.dll /r:System.Core.dll /r:System.ServiceProcess.dll /r:System.Web.Extensions.dll /r:System.Security.dll "/r:$sma" "$inst\GBC_Action1.cs" 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($code -ne 0) { throw ("Compile failed on $env:COMPUTERNAME :`n" + (($out | ForEach-Object { [string]$_ }) -join "`n")) }

    $short = $env:COMPUTERNAME.ToLower()
    $fqdn = "$short.$Dom"
    function Test-Name($c, [string]$name) {
        if ($c.Subject -match ('CN=' + [regex]::Escape($name) + '(,|$)')) { return $true }
        foreach ($e in $c.Extensions) { if ($e.Oid.Value -eq '2.5.29.17') { if ($e.Format($false) -match [regex]::Escape($name)) { return $true } } }
        return $false
    }
    function Test-ServerAuth($c) {
        foreach ($e in $c.Extensions) {
            if ($e -is [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]) {
                foreach ($o in $e.EnhancedKeyUsages) { if ($o.Value -eq '1.3.6.1.5.5.7.3.1') { return $true } }
            }
        }
        return $false
    }
    $find = {
        $all = @(Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.HasPrivateKey -and ($_.NotAfter -gt (Get-Date).AddDays(30)) -and (Test-Name $_ $fqdn) -and (Test-ServerAuth $_) })
        $all | Sort-Object -Property @{ Expression = { $_.Issuer -eq $_.Subject }; Ascending = $true }, @{ Expression = { $_.NotAfter }; Descending = $true } | Select-Object -First 1
    }
    $cert = & $find
    $how = 'existing certificate'
    if (-not $cert) {
        $lines = @(
            "foreach (`$t in @('$Tmpl', '$Tmpl2')) {",
            "  try {",
            "    if (`$t -eq '$Tmpl') { Get-Certificate -Template `$t -SubjectName 'CN=$fqdn' -DnsName '$fqdn', '$short' -CertStoreLocation Cert:\LocalMachine\My -ErrorAction Stop | Out-Null }",
            "    else { Get-Certificate -Template `$t -CertStoreLocation Cert:\LocalMachine\My -ErrorAction Stop | Out-Null }",
            "    break",
            "  } catch { }",
            "}"
        )
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(($lines -join "`n")))
        $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -EncodedCommand $enc"
        $pr = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName 'GBC_CertEnroll' -Action $act -Principal $pr -Force | Out-Null
        Start-ScheduledTask -TaskName 'GBC_CertEnroll'
        for ($i = 0; ($i -lt 30) -and (-not $cert); $i++) { Start-Sleep -Seconds 3; $cert = & $find }
        Unregister-ScheduledTask -TaskName 'GBC_CertEnroll' -Confirm:$false
        $how = "enrolled from the CA (template $Tmpl, then $Tmpl2)"
    }
    if (-not $cert) {
        $cert = New-SelfSignedCertificate -DnsName $fqdn, $short -CertStoreLocation Cert:\LocalMachine\My -NotAfter (Get-Date).AddYears(3)
        $how = 'SELF-SIGNED (the CA did not issue one; check the template names near the top of the script). Browsers will warn.'
    }
    New-Object PSObject -Property @{ Thumb = $cert.Thumbprint; How = $how }
}

$Pass2 = {
    param($Cfg, $Sec, $Thumb, $Port, $Acct, $SidText)
    $ErrorActionPreference = 'Stop'
    $inst = 'C:\Program Files\GBC_Action1'
    $data = 'C:\ProgramData\GBC_Action1'
    Add-Type -AssemblyName System.Security
    $ent = [Text.Encoding]::UTF8.GetBytes('GBC_Action1.v1')
    function Prot([string]$s) { 'dp:' + [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($s), $ent, [Security.Cryptography.DataProtectionScope]::LocalMachine)) }

    # config: installer values first, then anything already saved here (so settings changed on the website survive a re-run)
    $path = "$data\config.json"
    $old = @{}
    if (Test-Path $path) { foreach ($p in (Get-Content -Raw $path | ConvertFrom-Json).PSObject.Properties) { $old[$p.Name] = [string]$p.Value } }
    $out = @{}
    foreach ($k in @($Cfg.Keys)) { $out[$k] = [string]$Cfg[$k] }
    $fixed = @('Peer', 'PeerThumb', 'Port', 'Starter', 'PeerKey')
    foreach ($k in @($old.Keys)) { if ($fixed -notcontains $k) { $out[$k] = $old[$k] } }
    $out['PeerKey'] = Prot $Sec['PeerKey']
    if ($Sec['A1Secret']) { $out['A1Secret'] = Prot $Sec['A1Secret'] }
    elseif (-not $out.ContainsKey('A1Secret')) { $out['A1Secret'] = '' }
    [IO.File]::WriteAllText($path, ($out | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
    & icacls.exe $data /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' ('{0}:(OI)(CI)M' -f $Acct) | Out-Null

    # web listener: URL reservation, certificate binding, firewall
    & netsh.exe http delete urlacl "url=https://+:${Port}/" | Out-Null
    & netsh.exe http add urlacl "url=https://+:${Port}/" "sddl=D:(A;;GX;;;$SidText)" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'netsh add urlacl failed' }
    & netsh.exe http delete sslcert "ipport=0.0.0.0:$Port" | Out-Null
    & netsh.exe http add sslcert "ipport=0.0.0.0:$Port" "certhash=$Thumb" 'appid={5f3b6a7e-2c1d-4e8a-9b0f-6a1d2c3e4f50}' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'netsh add sslcert failed' }
    Get-NetFirewallRule -DisplayName 'GBC_Action1 web and peer' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName 'GBC_Action1 web and peer' -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Domain | Out-Null

    # Log on as a service: grant it here, refresh policy, and see whether Group Policy kept it
    $exe = "$inst\GBC_Action1.exe"
    $g1 = & $exe grantlogon $Acct
    if ($LASTEXITCODE -ne 0) { throw "grantlogon failed: $g1" }
    & gpupdate.exe /force /target:computer | Out-Null
    $kept = $false
    $tmp = Join-Path $env:TEMP 'gbc_rights.inf'
    & secedit.exe /export /cfg $tmp /areas USER_RIGHTS | Out-Null
    if (Test-Path $tmp) {
        $line = Select-String -Path $tmp -Pattern '^SeServiceLogonRight' | Select-Object -First 1
        if ($line -and $line.Line.Contains($SidText)) { $kept = $true }
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
    if (-not $kept) {
        $g1 = & $exe grantlogon $Acct
        if ($LASTEXITCODE -ne 0) { throw "grantlogon failed: $g1" }
    }

    # the service itself
    $pw = $Sec['SvcPass']
    $svc = Get-WmiObject Win32_Service -Filter "Name='GBC_Action1'"
    if ($svc) {
        $r = $svc.Change($null, $null, $null, $null, $null, $null, $Acct, $pw)
        if ($r.ReturnValue -ne 0) { throw "Could not change the service account (WMI return code $($r.ReturnValue))" }
    } else {
        $scred = New-Object -TypeName Management.Automation.PSCredential -ArgumentList $Acct, (ConvertTo-SecureString $pw -AsPlainText -Force)
        New-Service -Name GBC_Action1 -BinaryPathName "`"$exe`"" -DisplayName 'GBC Action1 patch orchestration' -Description 'Patch cycle orchestration with a web page' -StartupType Automatic -Credential $scred | Out-Null
    }
    & sc.exe config GBC_Action1 start= delayed-auto | Out-Null
    & sc.exe failure GBC_Action1 reset= 86400 actions= restart/60000/restart/120000/restart/300000 | Out-Null
    try { Start-Service GBC_Action1 -ErrorAction Stop } catch {
        $tail = ''
        if (Test-Path "$data\logs\service.log") { $tail = (Get-Content "$data\logs\service.log" -Tail 8) -join "`n" }
        throw "Service did not start on $env:COMPUTERNAME : $($_.Exception.Message)`n$tail"
    }
    Start-Sleep -Seconds 5
    New-Object PSObject -Property @{ State = (Get-Service GBC_Action1).Status.ToString(); RightKept = $kept }
}

$Matrix = {
    param($peer, $port, $nodes, $vo, $wit, $canary)
    function T($x, $p) {
        $addrs = @()
        try { $addrs = @([Net.Dns]::GetHostAddresses($x) | Where-Object { $_.AddressFamily -eq 'InterNetwork' }) } catch { return 'CLOSED' }
        foreach ($ip in $addrs) {
            try {
                $c = New-Object Net.Sockets.TcpClient
                $a = $c.BeginConnect($ip, $p, $null, $null)
                $ok = $a.AsyncWaitHandle.WaitOne(2500, $false) -and $c.Connected
                $c.Close()
                if ($ok) { return 'open' }
            } catch { }
        }
        return 'CLOSED'
    }
    $o = @()
    $o += "to $peer 5985: $(T $peer 5985)"
    $o += "to $peer ${port}: $(T $peer $port)"
    $o += "to $vo 5985: $(T $vo 5985)"
    foreach ($n in $nodes) { $o += "to $n 5985: $(T $n 5985)" }
    $o += "to $canary 5985 (canary): $(T $canary 5985)"
    $o += "to $wit 445 (witness): $(T $wit 445)"
    $vms = @()
    try { $vms = @(Get-VM | ForEach-Object { [string]$_.Name } | Where-Object { ($_ -match '^[A-Za-z]{3}WIN') -and ($_ -notmatch '_replica$') } | ForEach-Object { ($_ -split '\.')[0] }) } catch { $vms = @() }
    foreach ($v in $vms) { if (($nodes -notcontains $v) -and ($v -ne $canary) -and ($v -ne $vo)) { $o += "to guest $v 5985: $(T $v 5985)" } }
    $o
}

# ---------------------------------------------------------------- 4 files, compile, certificate
Say '4. Copy the source, compile it, get a web certificate' 'Yellow'
$Thumbs = @{}
foreach ($h in $HostNames) {
    Act "copy the source to $h, compile it with csc, get a web certificate" {
        $r = @(Invoke-OnHost $h $Pass1 @($Files, $Domain, $CertTemplate, $CertTemplate2))[-1]
        $Thumbs[$h] = $r.Thumb
        Say "  ${h}: certificate $($r.Thumb) ($($r.How))"
    }
}

# ---------------------------------------------------------------- 5 config, rights, service
Say '5. Config, certificate binding, firewall, Log on as a service, service' 'Yellow'
$rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
$kb = New-Object byte[] 32
$rng.GetBytes($kb)
$PeerKey = [Convert]::ToBase64String($kb)
$NoCp = ($ServerNodes -join ',')
$rightsLost = New-Object System.Collections.ArrayList
foreach ($h in $HostNames) {
    $peer = @($HostNames | Where-Object { $_ -ine $h })[0]
    Act "write the config, bind the certificate, open TCP $Port, grant Log on as a service, install and start GBC_Action1 as $Acct on $h" {
        $cfg = @{
            Domain = $Domain; A1Base = 'https://app.eu.action1.com/api/3.0'; A1Org = $A1Org; A1Client = $A1Client; A1Template = 'ORCH-Patch'
            ExUser = ''; ExPass = ''
            VeeamServer = $VeeamServer; VeeamWait = '240'; AutoCycle = 'false'; CheckHours = '6'; MinPending = '1'
            NoticeMin = '5'; MinFreeGB = '10'; LinuxHosts = $LinuxHosts; LinuxUser = 'gbcpatch'; LinuxDocker = 'true'; RcPause = $(if ($RcBase) { 'true' } else { 'false' }); RcBase = $RcBase; RcTrustCert = 'true'; RcMinutes = '240'; CfPause = 'true'; CfAccount = ''; CfMatch = ''; MailOn = 'true'; MailTo = ''; MailFrom = ''; SmtpHost = ''; SmtpPort = '25'; SmtpTls = 'false'; SmtpTrustCert = 'false'; SmtpUser = ''; Canary = $Canary; CanaryBake = '10'; SoakMin = '10'; NoCheckpoint = $NoCp
            Sides = $SidesCfg
            Hosts = $HostsCfg; HomeEx = $HomeEx; HomeSql = $HomeSql; Witness = $Witness; Admins = 'GBC-Patch-Admins'
            Peer = $peer; PeerThumb = [string]$Thumbs[$peer]; Port = [string]$Port; Starter = $StarterHost
        }
        $secrets = @{ PeerKey = $PeerKey; A1Secret = $A1Plain; SvcPass = $Plain }
        $r = @(Invoke-OnHost $h $Pass2 @($cfg, $secrets, [string]$Thumbs[$h], $Port, $Acct, $SidText))[-1]
        Say "  ${h}: service is $($r.State)" 'Green'
        if (-not $r.RightKept) { [void]$rightsLost.Add($h) }
    }
}
if ($rightsLost.Count -gt 0) {
    Say "WARNING: on $($rightsLost -join ', ') a Group Policy sets Log on as a service without $Acct. The service can start now, but the next policy refresh will remove the right." 'Red'
    Say '  Run script 1 again with -Go once replication has finished (it adds the account to that policy), then run this script again.' 'Red'
}

# ---------------------------------------------------------------- 6 what the service account can do
Say '6. What the service account can do (signing in as it from here)' 'Yellow'
if (-not $Go) { Say '  (done with -Go)' 'DarkGray' }
else {
    foreach ($n in (@($HostNames) + @($ServerNodes) + @($VeeamServer))) {
        if ($n -ieq $me) { continue }
        try {
            $r = Invoke-Command -ComputerName $n -Credential $cred -ScriptBlock { $pr = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); [string]$pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
            if ($r -eq 'True') { Say "  ${n}: signs in over WinRM and is an administrator" } else { Say "  ${n}: signs in but is NOT an administrator" 'Red' }
        } catch { Say "  ${n}: cannot sign in as $Acct over WinRM ($($_.Exception.Message))" 'Red' }
    }
    $xs = $null
    $xm = $null
    try {
        $xs = New-PSSession -ConfigurationName Microsoft.Exchange -ConnectionUri "http://$ExchangeFirst.$Domain/PowerShell/" -Authentication Kerberos -Credential $cred
        $xm = Import-PSSession $xs -AllowClobber -DisableNameChecking -CommandName 'Get-MailboxDatabaseCopyStatus', 'Move-ActiveMailboxDatabase', 'Set-MailboxServer', 'Set-ServerComponentState', 'Redirect-Message' -WarningAction SilentlyContinue -ErrorAction SilentlyContinue
        $have = @()
        if ($xm) { $have = @($xm.ExportedCommands.Keys) }
        if ($have.Count -ge 5) { Say '  Exchange: all five cmdlets are available to the account' }
        else { Say "  Exchange: only $($have.Count) of 5 cmdlets are available (a new role group member can take up to 15 minutes to count; run this script again later)" 'Red' }
    } catch { Say "  Exchange: could not open a session as ${Acct} ($($_.Exception.Message))" 'Red' }
    finally {
        if ($xm) { Remove-Module $xm.Name -Force -ErrorAction SilentlyContinue }
        if ($xs) { Remove-PSSession $xs -ErrorAction SilentlyContinue }
    }
    foreach ($n in $SqlNodes) {
        try {
            $r = Invoke-Command -ComputerName $n -Credential $cred -ScriptBlock {
                $c = New-Object System.Data.SqlClient.SqlConnection 'Server=localhost;Integrated Security=True;Connect Timeout=15'
                $c.Open()
                try { $cmd = $c.CreateCommand(); $cmd.CommandText = "SELECT CONVERT(varchar(5), HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW SERVER STATE')) + ',' + CONVERT(varchar(5), HAS_PERMS_BY_NAME(NULL, NULL, 'ALTER ANY AVAILABILITY GROUP'))"; [string]$cmd.ExecuteScalar() } finally { $c.Close() }
            }
            if ($r -eq '1,1') { Say "  ${n}: SQL permissions are in place" } else { Say "  ${n}: SQL permissions look incomplete (VIEW SERVER STATE, ALTER ANY AVAILABILITY GROUP = $r)" 'Red' }
        } catch { Say "  ${n}: SQL check failed ($($_.Exception.Message))" 'Red' }
    }
}

# ---------------------------------------------------------------- 7 network and website
Say '7. Network paths from each hypervisor, and the website' 'Yellow'
if (-not $Go) { Say '  (done with -Go, after the install)' 'DarkGray' }
else {
    foreach ($h in $HostNames) {
        $peer = @($HostNames | Where-Object { $_ -ine $h })[0]
        try {
            $res = @(Invoke-OnHost $h $Matrix @($peer, $Port, $ServerNodes, $VeeamServer, $Witness, $Canary))
            Say "  from ${h}:"
            foreach ($l in $res) { if ([string]$l -like '*CLOSED*') { Say "    $l" 'Red' } else { Say "    $l" } }
        } catch { Say "  could not run the port check on ${h} ($($_.Exception.Message))" 'Red' }
    }
    if (-not ('GbcTrust' -as [type])) {
        Add-Type -TypeDefinition 'using System.Net; public static class GbcTrust { public static void On() { ServicePointManager.ServerCertificateValidationCallback = delegate { return true; }; } public static void Off() { ServicePointManager.ServerCertificateValidationCallback = null; } }'
    }
    [GbcTrust]::On()
    foreach ($h in $HostNames) {
        try {
            $w = Invoke-WebRequest -Uri "https://${h}.${Domain}:${Port}/" -UseBasicParsing -TimeoutSec 20
            Say "  https://${h}.${Domain}:${Port}/ answered $($w.StatusCode)" 'Green'
        } catch { Say "  https://${h}.${Domain}:${Port}/ did not answer from here ($($_.Exception.Message))" 'Red' }
    }
    [GbcTrust]::Off()
}

Say 'Done.' 'Yellow'
if (-not $Go) { Say 'That was the plan. Run it again with -Go to do it.' 'Yellow' }
else {
    Say "Open https://${StarterHost}.${Domain}:${Port}/ and sign in with your domain account (it must be in GBC-Patch-Admins; script 1 added whoever ran it)." 'Green'
    Say 'Cycles start switched OFF. Do a Dry run from the page first, then switch AutoCycle on in Settings.' 'Green'
}
}
