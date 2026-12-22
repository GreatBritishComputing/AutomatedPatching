# GBC_Action1 engine. Hosted in-process by the GBC_Action1 service (Windows PowerShell 5.1).
# The service sets: $Cfg (hashtable), $Mode, $Resume, $DataDir, $InstallDir, $Self
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Log([string]$m) {
    $line = ('{0:HH:mm:ss} {1}' -f (Get-Date), $m)
    # The last lines are kept so a failure email can show what the log said just before it.
    if ($G -and $G.ContainsKey('Ring')) { $G.Ring = @(@($G.Ring) + $line | Select-Object -Last 80) }
    Write-Host $line
}
function Show($Lines) { foreach ($l in @($Lines)) { if ($null -ne $l) { Log "  $l" } } }

$Domain = $Cfg['Domain']
$Base = $Cfg['A1Base']
$Org = $Cfg['A1Org']
$HomeEx = $Cfg['HomeEx']
$HomeSql = $Cfg['HomeSql']
$VeeamServer = $Cfg['VeeamServer']
$MinFreeGB = [int]$Cfg['MinFreeGB']
$NoticeMin = [int]$Cfg['NoticeMin']
$NoCp = @(([string]$Cfg['NoCheckpoint']) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$Hosts = @{}
foreach ($p in (([string]$Cfg['Hosts']) -split ';')) { $k, $v = $p -split '='; $Hosts[$k] = $v }
$Sides = @()
foreach ($p in (([string]$Cfg['Sides']) -split ';')) {
    $k, $v = $p -split '='
    $x = @($v -split ',')
    $Sides += @{ Name = $k; Ex = $x[0]; Sql = $x[1]; Other = @($x | Select-Object -Skip 2) }
}
$ExNodes = @($Sides | ForEach-Object { $_.Ex })
$SqlNodes = @($Sides | ForEach-Object { $_.Sql })
$AllNodes = @($Sides | ForEach-Object { $_.Ex; $_.Sql; $_.Other })
$StateFile = Join-Path $DataDir 'state.json'
$ReleaseFlag = Join-Path $DataDir 'release.flag'
$G = @{ Ring = @(); Token = $null; Until = (Get-Date); Phase = ''; State = $null; Dry = $false; Actions = @(); Managed = @(); PatchFailed = $false; Shown = $false }

# ---------------------------------------------------------------- state
function ConvertTo-Hash($o) {
    if ($null -eq $o) { return $null }
    if ($o -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = ConvertTo-Hash $p.Value }
        return $h
    }
    if (($o -is [System.Array]) -or ($o -is [System.Collections.IList])) {
        $list = @()
        foreach ($i in $o) { $list += , (ConvertTo-Hash $i) }
        return , $list
    }
    return $o
}
function New-State {
    @{ Id = ''; Status = 'Idle'; Phase = ''; Executor = ''; Started = ''; Ended = ''; Updated = ''; Message = ''; Signature = ''; Pending = 0
       Done = @(); Marks = @{}; Checkpoints = @(); WasRunning = @(); Warnings = @(); Steps = @() }
}
function Load-State {
    $s = New-State
    if (Test-Path $StateFile) {
        $o = ConvertTo-Hash (Get-Content -Raw -Path $StateFile | ConvertFrom-Json)
        if ($o) { foreach ($k in @($o.Keys)) { $s[$k] = $o[$k] } }
    }
    if ($null -eq $s.Marks) { $s.Marks = @{} }
    $s.Done = @($s.Done | Where-Object { $_ })
    $s.Checkpoints = @($s.Checkpoints | Where-Object { $_ })
    $s.WasRunning = @($s.WasRunning | Where-Object { $_ })
    $s.Warnings = @($s.Warnings | Where-Object { $_ })
    $s.Steps = @($s.Steps | Where-Object { $_ })
    $s
}
function Save-State {
    if ($G.Dry) { return }
    $G.State.Updated = (Get-Date).ToString('s')
    $json = $G.State | ConvertTo-Json -Depth 8
    $tmp = "$StateFile.tmp"
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    Move-Item -Path $tmp -Destination $StateFile -Force
}
function Add-StateItem([string]$Key, [string]$Item) {
    $cur = @($G.State[$Key] | Where-Object { $_ })
    if ($cur -notcontains $Item) { $cur += $Item }
    $G.State[$Key] = $cur
    Save-State
}
function Drop-StateItem([string]$Key, [string]$Item) {
    $G.State[$Key] = @($G.State[$Key] | Where-Object { $_ -and ($_ -ne $Item) })
    Save-State
}
function Set-Msg([string]$m) { $G.State.Message = $m; Save-State }
function Step([string]$Name, [scriptblock]$Do) {
    $key = "$($G.Phase):$Name"
    if (@($G.State.Done) -contains $key) { Log "skip (already done): $key"; return }
    Set-Msg $key
    Log "== $key"
    # Every step can be run again safely (that is what Resume does), so a transient error is retried here twice before the cycle counts as stopped.
    $attempt = 1
    $t0 = Get-Date
    while ($true) {
        try { & $Do; break }
        catch {
            $err = $_.Exception.Message
            if ($G.Dry -or ($attempt -ge 3) -or ($err -like 'Timed out*') -or ($err -like 'GATES*') -or ($err -like 'Refusing*')) { throw }
            Log "  $key failed: $err"
            Log "  Trying this step again in 60 seconds (attempt $($attempt + 1) of 3)."
            Start-Sleep -Seconds 60
            $attempt++
        }
    }
    $G.State.Done = @($G.State.Done) + $key
    $G.State.Steps = @($G.State.Steps) + ("$key|$($t0.ToString('s'))|$([int]((Get-Date) - $t0).TotalSeconds)")
    Save-State
}
function Set-Res([string]$Name, [string]$Key, [string]$Val) {
    if ($G.Dry) { return }
    $G.State.Marks["res:${Name}:$Key"] = $Val
    Save-State
}
function Warn([string]$m) { Log "WARNING: $m"; Add-StateItem 'Warnings' "$($G.Phase): $m" }
function Add-History([string]$Result) {
    if ($G.Dry) { return }
    $o = @{ Id = $G.State.Id; Started = $G.State.Started; Ended = (Get-Date).ToString('s'); Result = $Result; Message = $G.State.Message; Executor = $Self; Warnings = @($G.State.Warnings | Where-Object { $_ }).Count; Report = [string]$G.LastReport }
    Add-Content -Path (Join-Path $DataDir 'history.jsonl') -Value ($o | ConvertTo-Json -Compress) -Encoding UTF8
}

# ---------------------------------------------------------------- generic helpers
function Wait-Until([string]$What, [scriptblock]$Test, [int]$Minutes = 45) {
    Log "Waiting: $What"
    $end = (Get-Date).AddMinutes($Minutes)
    $last = ''
    do {
        try { if (& $Test) { return } } catch { if ($_.Exception.Message -ne $last) { $last = $_.Exception.Message; Log "  $last" } }
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $end)
    throw "Timed out: $What. Stopping here, check drained nodes by hand."
}
# One look can catch a busy moment (a replay queue of 20 that drains within a minute). Look again for a few minutes before calling it a stop.
# Returns $true or $false and never throws, so the first gates can collect every problem into one message.
function Settle([string]$What, [scriptblock]$Test, [int]$Minutes) {
    if (& $Test) { return $true }
    try { Wait-Until $What $Test $Minutes; return $true }
    catch { Log "  Still not right after $Minutes minute(s): $What"; return $false }
}
function Test-Port([string]$H, [int]$Port) {
    try {
        $c = New-Object Net.Sockets.TcpClient
        $a = $c.BeginConnect($H, $Port, $null, $null)
        $ok = $a.AsyncWaitHandle.WaitOne(4000, $false) -and $c.Connected
        $c.Close()
        return [bool]$ok
    } catch { return $false }
}
function Test-Win([string]$Name) { $Name -match '^[A-Za-z]{3}WIN' }

# ---------------------------------------------------------------- Action1
function Api($Method, $Path, $Body) {
    for ($try = 1; $try -le 3; $try++) {
        try {
            if ((Get-Date) -ge $G.Until) {
                $G.Token = (Invoke-RestMethod -Method Post -Uri "$Base/oauth2/token" -Body @{ client_id = $Cfg['A1Client']; client_secret = $Cfg['A1Secret'] }).access_token
                $G.Until = (Get-Date).AddMinutes(30)
            }
            $p = @{ Method = $Method; Uri = "$Base$Path"; Headers = @{ Authorization = "Bearer $($G.Token)" } }
            if ($Body) { $p.Body = ($Body | ConvertTo-Json -Depth 20); $p.ContentType = 'application/json' }
            return (Invoke-RestMethod @p)
        } catch {
            $G.Until = Get-Date
            # Only reads are retried here. Repeating a POST can create a second copy of the same order (it did: two patch runs seven seconds apart).
            if (($try -ge 3) -or ($Method -ne 'Get')) { throw }
            Start-Sleep -Seconds (5 * $try)
        }
    }
}
function Load-Action1 {
    $found = @((Api Get ("/policies/schedules/$Org" + '?limit=500')).items | Where-Object { $_.name -eq $Cfg['A1Template'] })
    if ($found.Count -ne 1) { throw "Expected one automation called $($Cfg['A1Template']), found $($found.Count)." }
    $full = Api Get "/policies/schedules/$Org/$($found[0].id)"
    $G.Actions = @($full.actions | Where-Object { $_ })
    if ($G.Actions.Count -eq 0) { throw 'The automation returned no actions.' }
    if (@($G.Actions | Where-Object { $_.template_id -ne 'deploy_update' }).Count -gt 0) { throw 'The automation must contain only Deploy Update.' }
    $G.Managed = @((Api Get ("/endpoints/managed/$Org" + '?limit=500')).items)
}
function Get-EndpointId([string]$Name) {
    # A resumed cycle skips the gates step, which is where Action1 used to be loaded. Load it here the first time it is needed.
    if (@($G.Managed).Count -eq 0) { try { Load-Action1 } catch { } }
    $m = @($G.Managed | Where-Object { ($_.name -split '\.')[0] -ieq $Name })
    if ($m.Count -eq 1) { return $m[0].id }
    return $null
}
# Returns @{ Failed = names; Unfinished = names }. A failure on one machine does not stop the cycle: the caller leaves that machine alone (no reboot).
function Patch-Action1([string[]]$Names) {
    $G.Shown = $false
    $ids = @{}
    foreach ($n in $Names) { $i = Get-EndpointId $n; if (-not $i) { throw "No unique Action1 endpoint for $n" }; $ids[$n] = $i }
    $req = @{
        name = "Orchestrated patch $($Names -join ' ')"
        retry_minutes = '180'
        endpoints = @(foreach ($n in $Names) { @{ id = $ids[$n]; type = 'Endpoint' } })
        actions = @(foreach ($a in $G.Actions) { @{ name = $a.name; template_id = $a.template_id; params = $a.params } })
    }
    $startedAt = [DateTimeOffset]::UtcNow
    $run = $null
    for ($att = 1; ($att -le 2) -and (-not $run); $att++) {
        try { $run = Api Post "/policies/instances/$Org" $req }
        catch {
            Log "  Action1 start call failed: $($_.Exception.Message)"
            Start-Sleep -Seconds 15
            # The order may have reached Action1 even though the reply did not come back. Look for it before sending it again.
            try {
                $cut = $startedAt.ToUnixTimeMilliseconds() - 60000
                $hit = @((Api Get "/policies/instances/${Org}?limit=30").items | Where-Object { $_ -and ([string]$_.name -eq $req.name) -and ([string]$_.id -match '_(\d{13})_') -and ([int64]$Matches[1] -ge $cut) } | Sort-Object -Property id -Descending)
                if ($hit.Count -gt 0) { $run = $hit[0]; Log "  Action1 already has the order: $($run.id)" }
            } catch { Log "  could not look for an existing order: $($_.Exception.Message)" }
        }
    }
    if (-not $run.id) { throw 'Action1 did not return an instance ID. Nothing rebooted.' }
    Log "Waiting: Action1 to patch $($Names -join ', ')"
    $bad = 'Error|Fail|Stopped|Cancel'
    $good = '^(Succe|Complet)'
    $final = @{}
    $desc = @{}
    $why = @{}
    $first = @{}
    $maxPct = @{}
    $t0 = Get-Date
    $stallMin = 20
    if ([int]$Cfg['StallMin'] -gt 0) { $stallMin = [int]$Cfg['StallMin'] }
    $lastLine = ''
    $end = (Get-Date).AddMinutes(90)
    do {
        try {
            $res = @((Api Get "/policies/instances/$Org/$($run.id)/endpoint_results").items | Where-Object { $_ })
            foreach ($r in $res) {
                $nm = (([string]$r.endpoint_name) -split '\.')[0]
                $final[$nm] = [string]$r.status
                $desc[$nm] = [string]$r.description
                $why[$nm] = [string]$r.details
                if (-not $first.ContainsKey($nm)) { $first[$nm] = Get-Date; $maxPct[$nm] = 0 }
                $pc = 0
                if ([int]::TryParse([string]$r.percent_completed, [ref]$pc) -and ($pc -gt $maxPct[$nm])) { $maxPct[$nm] = $pc }
            }
        } catch { Log "  Action1 status read failed: $($_.Exception.Message)" }
        $parts = @()
        foreach ($n in $Names) { $st = 'waiting'; if ($final.ContainsKey($n)) { $st = [string]$final[$n] }; $parts += "$n=$st" }
        $line = $parts -join ', '
        if ($line -ne $lastLine) { Log "  Action1: $line"; $lastLine = $line }
        # An endpoint that has not moved off 0 percent for $stallMin minutes was never picked up (agent offline or stuck). Stop waiting for it.
        $stalled = @($Names | Where-Object {
            $since = $t0; $pcMax = 0; $st = ''
            if ($first.ContainsKey($_)) { $since = $first[$_]; $pcMax = $maxPct[$_] }
            if ($final.ContainsKey($_)) { $st = [string]$final[$_] }
            ($pcMax -le 0) -and ($st -notmatch $good) -and ($st -notmatch $bad) -and (((Get-Date) - $since).TotalMinutes -ge $stallMin)
        })
        $open = @($Names | Where-Object { ($stalled -notcontains $_) -and ((-not $final.ContainsKey($_)) -or (([string]$final[$_] -notmatch $good) -and ([string]$final[$_] -notmatch $bad))) })
        if ($open.Count -eq 0) { break }
        Start-Sleep -Seconds 15
    } while ((Get-Date) -lt $end)
    $failed = @($Names | Where-Object { $final.ContainsKey($_) -and ([string]$final[$_] -match $bad) })
    $unfinished = @($Names | Where-Object { (-not $final.ContainsKey($_)) -or (([string]$final[$_] -notmatch $good) -and ([string]$final[$_] -notmatch $bad)) })
    foreach ($n in $unfinished) {
        if ((-not $final.ContainsKey($n)) -or ($final[$n] -match 'Running|Pending|Queue|Wait')) { Log "  Action1 never started on ${n} within $stallMin minute(s) or did not finish. Its agent may be offline." }
    }
    foreach ($n in $failed) {
        Log "  Action1 reported $($final[$n]) on ${n}: $($desc[$n])"
        if ($why[$n]) {
            try {
                $path = [string]$why[$n]
                if ($path.StartsWith($Base)) { $path = $path.Substring($Base.Length) }
                $txt = ConvertTo-Json -InputObject (Api Get $path) -Depth 6 -Compress
                if ($txt.Length -gt 1500) { $txt = $txt.Substring(0, 1500) + '...' }
                Log "  Action1 detail for ${n}: $txt"
            } catch { Log "  could not read the Action1 detail for ${n}: $($_.Exception.Message)" }
        }
    }
    foreach ($n in $Names) {
        $rs = 'Unknown'
        if ($unfinished -contains $n) { $rs = 'Unfinished' }
        elseif ($failed -contains $n) { $rs = "Failed: $([string]$final[$n])" }
        elseif ($final.ContainsKey($n)) { $rs = 'Success' }
        Set-Res $n 'patch' $rs
        Set-Res $n 'patch-secs' ([string][int]((Get-Date) - $t0).TotalSeconds)
        Set-Res $n 'side' ([string]$G.Phase)
    }
    @{ Failed = $failed; Unfinished = $unfinished }
}

# ---------------------------------------------------------------- Veeam (child pwsh 7 on the Veeam server)
function Invoke-Veeam([string]$VMode) {
    $body = Get-Content -Raw -Path (Join-Path $InstallDir 'veeam.ps1')
    $script = "`$Mode = '$VMode'`n" + $body
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    $res = Invoke-Command -ComputerName $VeeamServer -ArgumentList $enc -ScriptBlock {
        param($enc)
        $pw = 'C:\Program Files\PowerShell\7\pwsh.exe'
        if (-not (Test-Path $pw)) {
            $c = Get-Command pwsh -ErrorAction SilentlyContinue
            if ($c) { $pw = $c.Source } else { throw 'PowerShell 7 is not installed on the Veeam server.' }
        }
        $out = & $pw -NoProfile -NonInteractive -EncodedCommand $enc 2>&1
        New-Object PSObject -Property @{ Code = $LASTEXITCODE; Lines = @($out | ForEach-Object { [string]$_ }) }
    }
    foreach ($l in @($res.Lines)) { if ($l -like 'OUT|*') { $l.Substring(4) } }
    $errs = @($res.Lines | Where-Object { $_ -like 'ERR|*' })
    if ($errs.Count -gt 0) { throw $errs[0].Substring(4) }
    if ($res.Code -ne 0) { throw "Veeam helper exited with code $($res.Code): $(@($res.Lines) -join ' | ')" }
}
function Test-VeeamIdle {
    $b = @(Invoke-Veeam 'Busy')
    Show $b
    $b.Count -eq 0
}

# ---------------------------------------------------------------- Exchange, SQL, cluster (from the proven run)
function Connect-Ex($Server) {
    if ($global:OrchExMod) { Remove-Module $global:OrchExMod -Force -ErrorAction SilentlyContinue }
    Get-PSSession | Where-Object { $_.ConfigurationName -eq 'Microsoft.Exchange' } | Remove-PSSession
    $p = @{ ConfigurationName = 'Microsoft.Exchange'; ConnectionUri = "http://$Server.$Domain/PowerShell/"; Authentication = 'Kerberos' }
    if ([string]$Cfg['ExUser']) {
        if (-not [string]$Cfg['ExPass']) { throw 'Settings: Exchange account override is set but its password is empty.' }
        $sec = ConvertTo-SecureString ([string]$Cfg['ExPass']) -AsPlainText -Force
        $p['Credential'] = New-Object Management.Automation.PSCredential([string]$Cfg['ExUser'], $sec)
    }
    $s = New-PSSession @p
    $m = Import-PSSession $s -AllowClobber -DisableNameChecking -CommandName 'Get-MailboxDatabaseCopyStatus', 'Get-MailboxDatabase', 'Move-ActiveMailboxDatabase', 'Set-MailboxServer', 'Set-ServerComponentState', 'Redirect-Message'
    $global:OrchExMod = (Import-Module $m -Global -PassThru -DisableNameChecking).Name
}
function Sql($Node, $Query) {
    Invoke-Command -ComputerName $Node -ArgumentList $Query -ScriptBlock {
        param($q)
        $c = New-Object System.Data.SqlClient.SqlConnection 'Server=localhost;Integrated Security=True'
        $c.Open()
        try {
            $cmd = $c.CreateCommand(); $cmd.CommandText = $q; $cmd.CommandTimeout = 300
            $t = New-Object System.Data.DataTable
            $t.Load($cmd.ExecuteReader())
            foreach ($r in $t.Rows) { $h = @{}; foreach ($col in $t.Columns) { $h[$col.ColumnName] = $r[$col] }; New-Object PSObject -Property $h }
        } finally { $c.Close() }
    }
}
function Get-Mounted($Node) {
    @(Get-MailboxDatabaseCopyStatus -Server $Node -ErrorAction Stop | Where-Object { [string]$_.Status -eq 'Mounted' } | ForEach-Object { $_.DatabaseName })
}
function Test-Ex([switch]$Lenient, [string]$Drain = '') {
    $copies = @(foreach ($n in $ExNodes) { Get-MailboxDatabaseCopyStatus -Server $n -ErrorAction Stop })
    # A copy with a long replay queue cannot be activated (Exchange refuses the move), so replay counts as unhealthy too.
    # -Lenient ignores replay: used after failback, where a passive copy catching up harms nothing. The next failover gate is strict.
    # -Drain names the node about to be emptied: its own copies are never the ones a failover activates, so their queues do not hold the failover up.
    $bad = @($copies | Where-Object {
        $onDrain = ($Drain -ne '') -and ((([string]$_.Name) -split '\\')[-1] -ieq $Drain)
        (@('Mounted', 'Healthy') -notcontains [string]$_.Status) -or ((-not $onDrain) -and (($_.CopyQueueLength -gt 10) -or ((-not $Lenient) -and ($_.ReplayQueueLength -gt 10))))
    })
    $bad | ForEach-Object { Log "  $($_.Name) $($_.Status) copy queue $($_.CopyQueueLength), replay queue $($_.ReplayQueueLength)" }
    ($copies.Count -gt 0) -and ($bad.Count -eq 0)
}
function Test-Sql {
    $total = 0
    foreach ($n in $SqlNodes) {
        $total += (Sql $n 'SELECT (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states WHERE synchronization_state <> 2) + (SELECT COUNT(*) FROM sys.dm_hadr_availability_replica_states WHERE connected_state <> 1) AS n').n
    }
    $total -eq 0
}
function Test-Quorum {
    $ok = $true
    $clusters = @(@{ Name = 'Exchange DAG'; Node = $HomeEx }, @{ Name = 'SQL cluster'; Node = $HomeSql })
    foreach ($c in $clusters) {
        $r = Invoke-Command -ComputerName $c.Node -ScriptBlock {
            $q = Get-ClusterQuorum -ErrorAction Stop
            $wn = 'none'; $ws = 'none'
            if ($q.QuorumResource) { $wn = [string]$q.QuorumResource.Name; $ws = [string]$q.QuorumResource.State }
            $nodes = @(Get-ClusterNode -ErrorAction Stop | ForEach-Object { "$($_.Name)=$($_.State)" })
            New-Object PSObject -Property @{ Type = [string]$q.QuorumType; Witness = $wn; WitnessState = $ws; Nodes = ($nodes -join ' ') }
        }
        Log "  $($c.Name): $($r.Type), witness is $($r.WitnessState), nodes $($r.Nodes)"
        if ($r.WitnessState -ne 'Online') { $ok = $false }
        if ($r.Nodes -match '=(Down|Paused|Joining|Unknown)') { $ok = $false }
    }
    $ok
}
function Get-Primary($Node) {
    @(Sql $Node "SELECT g.name FROM sys.availability_groups g JOIN sys.dm_hadr_availability_replica_states s ON g.group_id = s.group_id WHERE s.is_local = 1 AND s.role_desc = 'PRIMARY'" | ForEach-Object { $_.name })
}
# Each database goes back to the server with its first activation preference. Not every database lives on the same node
# (one database may prefer the other site's node), so sending everything to one home node would be wrong. Falls back to the home node if unreadable.
function Get-HomeNode([string]$Db) {
    $dest = $HomeEx
    try {
        $best = 999
        foreach ($kv in @((Get-MailboxDatabase -Identity $Db -ErrorAction Stop).ActivationPreference)) {
            $m = [regex]::Match([string]$kv, '^\[?\s*([^,\]]+?)\s*,\s*(\d+)\s*\]?$')
            if ($m.Success) {
                $srv = ($m.Groups[1].Value -split '\.')[0]
                if (($ExNodes -contains $srv) -and ([int]$m.Groups[2].Value -lt $best)) { $best = [int]$m.Groups[2].Value; $dest = $srv }
            }
        }
    } catch { }
    $dest
}
function Send-Home {
    foreach ($n in $ExNodes) {
        foreach ($db in (Get-Mounted $n)) {
            $dest = Get-HomeNode $db
            if ($dest -ine $n) {
                Log "  moving $db from $n to its preferred server $dest"
                Move-ActiveMailboxDatabase $db -ActivateOnServer $dest -Confirm:$false -ErrorAction Stop | Out-Null
            }
        }
    }
    foreach ($n in @($SqlNodes | Where-Object { $_ -ne $HomeSql })) {
        foreach ($ag in (Get-Primary $n)) { Sql $HomeSql "ALTER AVAILABILITY GROUP [$ag] FAILOVER" | Out-Null }
    }
}
function Resume-Side($side) {
    $ex = $side.Ex
    Log "$($side.Name): resume and send home to $HomeEx / $HomeSql"
    Set-ServerComponentState $ex -Component ServerWideOffline -State Active -Requester Maintenance -ErrorAction Stop
    Invoke-Command -ComputerName $ex -ScriptBlock { Resume-ClusterNode -Name $env:COMPUTERNAME -ErrorAction Stop | Out-Null }
    Set-MailboxServer $ex -DatabaseCopyAutoActivationPolicy Unrestricted -ErrorAction Stop
    Set-ServerComponentState $ex -Component HubTransport -State Active -Requester Maintenance -ErrorAction Stop
    Wait-Until 'DAG and AG healthy' { (Test-Ex) -and (Test-Sql) }
    Send-Home
    Wait-Until 'DAG and AG healthy after failback' { (Test-Ex -Lenient) -and (Test-Sql) }
}

# ---------------------------------------------------------------- Hyper-V helpers (run on the host being patched, from the executor)
function Get-HostVms([string]$H) {
    @(Invoke-Command -ComputerName $H -ScriptBlock {
        Get-VM | ForEach-Object {
            $rep = $false
            try { if ([string]$_.ReplicationMode -eq 'Replica') { $rep = $true } } catch { $rep = $false }
            if ([string]$_.Name -match '_replica$') { $rep = $true }
            if (-not $rep) { New-Object PSObject -Property @{ Name = [string]$_.Name; State = [string]$_.State } }
        }
    } | ForEach-Object { New-Object PSObject -Property @{ Name = (([string]$_.Name) -split '\.')[0]; State = [string]$_.State } })
}
function Test-HostSpace([string]$H) {
    $r = Invoke-Command -ComputerName $H -ScriptBlock {
        $letters = @('C')
        foreach ($d in @(Get-VM | Get-VMHardDiskDrive)) { if ($d.Path -match '^([A-Za-z]):') { $letters += $Matches[1].ToUpper() } }
        foreach ($l in @($letters | Select-Object -Unique)) {
            $v = Get-Volume -DriveLetter $l -ErrorAction SilentlyContinue
            if ($v) { New-Object PSObject -Property @{ Drive = $l; FreeGB = [math]::Round($v.SizeRemaining / 1073741824, 1) } }
        }
    }
    $ok = $true
    foreach ($x in @($r)) {
        Log ('  {0} {1}: {2} GB free' -f $H, $x.Drive, $x.FreeGB)
        if ([double]$x.FreeGB -lt $MinFreeGB) { $ok = $false }
    }
    $ok
}
function Get-SidePlan($side) {
    $h = $Hosts[$side.Name]
    $vms = @(Get-HostVms $h)
    $crit = @($side.Ex, $side.Sql) + @($side.Other)
    $others = @($vms | Where-Object { ($NoCp -notcontains $_.Name) -and ($crit -notcontains $_.Name) })
    $patch = @($crit) + @($h)
    foreach ($o in $others) {
        if ((Test-Win $o.Name) -and ($o.Name -ne $Cfg['Canary']) -and (Get-EndpointId $o.Name)) { $patch += $o.Name }
    }
    $lin = @()
    foreach ($m in @(Get-LinuxList)) {
        if (@($vms | Where-Object { ($_.Name -ieq $m.Name) -and ($_.State -eq 'Running') }).Count -gt 0) { $lin += $m }
    }
    @{ Host = $h; Vms = $vms; Crit = $crit; Others = $others; Patch = $patch; Linux = $lin }
}
function Get-Boot([string]$C) {
    Invoke-Command -ComputerName $C -ScriptBlock { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o') }
}
function Reboot-And-Wait([string[]]$Names, [string]$Tag) {
    foreach ($n in $Names) {
        if ($n -ieq $Self) { throw "Refusing to reboot ${n}: this service runs on it." }
        $bk = "boot:${Tag}:$n"
        if (-not $G.State.Marks.ContainsKey($bk)) { $G.State.Marks[$bk] = (Get-Boot $n); Save-State }
    }
    foreach ($n in $Names) {
        $rk = "rb:${Tag}:$n"
        if (-not $G.State.Marks.ContainsKey($rk)) {
            $G.State.Marks[$rk] = (Get-Date).ToString('s'); Save-State
            Restart-Computer -ComputerName $n -Protocol WSMan -Force -ErrorAction Stop
            Log "  reboot issued to $n"
        }
    }
    Start-Sleep -Seconds 20
    Wait-Until "reboot of $($Names -join ', ')" {
        $all = $true
        foreach ($n in $Names) {
            $b = Get-Boot $n
            if ([datetime]$b -le [datetime]$G.State.Marks["boot:${Tag}:$n"]) { $all = $false }
        }
        $all
    } 60
    foreach ($n in $Names) { Set-Res $n 'rebooted' ((Get-Date).ToString('s')); Set-Res $n 'side' ([string]$G.Phase) }
}
function Send-Notice([string[]]$Names, [int]$Minutes) {
    $msg = "GBC maintenance: this server restarts in $Minutes minutes for patching. Save your work and sign out."
    $with = @()
    foreach ($n in $Names) {
        try {
            $r = Invoke-Command -ComputerName $n -ArgumentList $msg, ($Minutes * 60) -ScriptBlock {
                param($m, $secs)
                $q = @(& quser 2>$null | Select-Object -Skip 1 | Where-Object { $_ -match '\S' })
                if ($q.Count -gt 0) { & msg.exe * /TIME:$secs $m 2>$null }
                $q.Count
            }
            if ([int]$r -gt 0) { $with += $n; Log "  notice sent to $n ($r session(s))" }
        } catch { Log "  notice to $n failed: $($_.Exception.Message)" }
    }
    if (($with.Count -gt 0) -and ($Minutes -gt 0)) {
        Log "Signed-in users found on: $($with -join ', '). Waiting $Minutes minutes."
        Start-Sleep -Seconds ($Minutes * 60)
    }
}
function Test-PendingReboot([string]$N) {
    [bool](Invoke-Command -ComputerName $N -ScriptBlock {
        (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    })
}
function Start-Guests([string]$H, [string[]]$Order) {
    Wait-Until "Hyper-V on $H" { (Invoke-Command -ComputerName $H -ScriptBlock { (Get-Service vmms).Status.ToString() }) -eq 'Running' } 30
    foreach ($n in $Order) {
        Invoke-Command -ComputerName $H -ArgumentList $n -ScriptBlock {
            param($v)
            $x = Get-VM | Where-Object { (([string]$_.Name) -split '\.')[0] -ieq $v } | Select-Object -First 1
            if ($x -and ($x.State -ne 'Running')) { $x | Start-VM | Out-Null }
        }
        # A domain controller must be answering before the next guest starts, or Exchange fails to start its AD Topology service.
        if ($n -match 'WINDC') {
            try {
                Wait-Until "$n directory service" { Invoke-Command -ComputerName $n -ScriptBlock { @(Get-Service 'NTDS', 'Netlogon' | Where-Object { $_.Status -ne 'Running' }).Count -eq 0 } } 15
                Log "  $n directory service is up; settling for 60 seconds"
                Start-Sleep -Seconds 60
            } catch { Log "  $($_.Exception.Message) Carrying on." }
        }
    }
    Wait-Until "guests running on $H" {
        $vms = @(Get-HostVms $H)
        @($Order | Where-Object { $n = $_; @($vms | Where-Object { ($_.Name -eq $n) -and ($_.State -eq 'Running') }).Count -eq 0 }).Count -eq 0
    } 30
}
function Wait-Services($side) {
    Wait-Until "$($side.Ex) Exchange services" {
        Invoke-Command -ComputerName $side.Ex -ScriptBlock {
            $bad = @(Get-Service 'MSExchangeIS', 'MSExchangeRepl', 'MSExchangeTransport', 'ClusSvc' | Where-Object { $_.Status -ne 'Running' })
            if ($bad.Count -eq 0) { return $true }
            # Self-heal: if the server has been up a few minutes and the services are still down (AD Topology often loses the race with the DC at boot), start them.
            $up = ((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalMinutes
            if ($up -gt 5) {
                foreach ($n in @('MSExchangeADTopology', 'MSExchangeIS', 'MSExchangeRepl', 'MSExchangeTransport')) {
                    $sv = Get-Service -Name $n -ErrorAction SilentlyContinue
                    if ($sv -and ($sv.Status -ne 'Running')) { try { Start-Service -Name $n -ErrorAction Stop } catch { } }
                }
                foreach ($sv in @(Get-Service -Name 'MSExchange*' -ErrorAction SilentlyContinue | Where-Object { $_.StartType -eq 'Automatic' -and $_.Status -ne 'Running' })) { $null = & sc.exe start $sv.Name 2>&1 }
            }
            return $false
        }
    } 60
    Wait-Until "$($side.Sql) SQL answering" { (Sql $side.Sql 'SELECT 1 AS n').n -eq 1 } 30
    foreach ($dc in $side.Other) { Wait-Until "$dc SYSVOL" { Test-Path "\\$dc\SYSVOL" } 30 }
}

# ---------------------------------------------------------------- pending-update check
function Invoke-Check {
    Load-Action1
    $names = @($AllNodes) + @($Hosts.Values)
    foreach ($h in $Hosts.Values) {
        try { foreach ($v in @(Get-HostVms $h)) { if (Test-Win $v.Name) { $names += $v.Name } } } catch { Log "  could not list VMs on ${h}: $($_.Exception.Message)" }
    }
    $names = @($names | Select-Object -Unique)
    $ext = @((Api Get ("/endpoints/managed/$Org" + '?fields=*&limit=500')).items)
    $cnt = 0; $unknown = @(); $sig = @(); $rawShown = $false; $mach = @(); $crit = 0; $csig = @()
    foreach ($n in $names) {
        $m = @($ext | Where-Object { ($_.name -split '\.')[0] -ieq $n })
        if ($m.Count -ne 1) { $unknown += $n; continue }
        $c = $m[0].missing_critical_updates
        $o = $m[0].missing_other_updates
        if (($null -eq $c) -and ($null -eq $o)) {
            # Action1 returns the count as 'missing_updates'. Accept a number, a list, or an object of per-kind counts.
            $mu = $m[0].missing_updates
            if ($null -eq $mu) { $unknown += $n; continue }
            if (-not $rawShown) { Log ('Check: missing_updates as returned for ' + $n + ': ' + (ConvertTo-Json -InputObject $mu -Depth 4 -Compress)); $rawShown = $true }
            if (($mu -is [array]) -or ($mu -is [System.Collections.IList])) { $c = @($mu).Count; $o = 0 }
            elseif ($mu -is [ValueType] -or $mu -is [string]) { $c = [int]$mu; $o = 0 }
            else { $c = 0; $o = 0; foreach ($pp in $mu.PSObject.Properties) { $pv = 0; if ([int]::TryParse([string]$pp.Value, [ref]$pv)) { $c += $pv } } }
        }
        $t = [int]$c + [int]$o
        $cnt += $t
        $crit += [int]$c
        if ([int]$c -gt 0) { $csig += "$n=$([int]$c)" }
        $mach += @{ Name = $n; Critical = [int]$c; Other = [int]$o }
        $sig += "$n=$t"
    }
    $fields = ''
    if (($sig.Count -eq 0) -and ($ext.Count -gt 0)) { $fields = (($ext[0].PSObject.Properties | ForEach-Object { $_.Name }) -join ',') }
    $pending = $cnt
    $critOut = $crit
    if ($sig.Count -eq 0) { $pending = -1; $critOut = -1 }
    # Critical is what starts an automatic cycle; CritSignature is the set of machines that still had a critical update (used to avoid starting twice for the same ones)
    $o = @{ When = (Get-Date).ToString('s'); Pending = $pending; Critical = $critOut; Unknown = @($unknown); Signature = (($sig | Sort-Object) -join ';'); CritSignature = (($csig | Sort-Object) -join ';'); Fields = $fields; Machines = @($mach) }
    [IO.File]::WriteAllText((Join-Path $DataDir 'check.json'), ($o | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
    Log "Check: $pending missing update(s), $critOut of them critical, across $($sig.Count) machine(s); unreadable: $($unknown -join ', ')"
    if ($fields) { Log "Check: the endpoint fields returned were: $fields" }
    $o
}

# ---------------------------------------------------------------- gates and plan
function Test-Gates {
    $bad = @()
    try { Load-Action1; Log "Action1 automation OK. Check that reboot is OFF in it:"; $G.Actions | ForEach-Object { Log ('  ' + ($_.params | ConvertTo-Json -Depth 10 -Compress)) } } catch { $bad += "Action1: $($_.Exception.Message)" }
    foreach ($h in $Hosts.Values) {
        try {
            $r = Invoke-Command -ComputerName $h -ScriptBlock { (Get-Service vmms).Status.ToString() }
            Log "  $h Hyper-V management service: $r"
            if ($r -ne 'Running') { $bad += "$h Hyper-V is $r" }
            if (-not (Test-HostSpace $h)) { $bad += "$h has less than $MinFreeGB GB free" }
        } catch { $bad += "$h not reachable: $($_.Exception.Message)" }
    }
    foreach ($n in $AllNodes) {
        try { Invoke-Command -ComputerName $n -ScriptBlock { $env:COMPUTERNAME } | Out-Null } catch { $bad += "$n not reachable: $($_.Exception.Message)" }
        if ($G.Managed.Count -gt 0) { if (-not (Get-EndpointId $n)) { $bad += "$n has no unique Action1 endpoint" } }
    }
    foreach ($h in $Hosts.Values) { if ($G.Managed.Count -gt 0) { if (-not (Get-EndpointId $h)) { $bad += "$h has no unique Action1 endpoint" } } }
    if ($Cfg['Canary']) {
        if (-not (Get-EndpointId $Cfg['Canary'])) { $bad += "Canary $($Cfg['Canary']) has no unique Action1 endpoint" }
        try { Invoke-Command -ComputerName $Cfg['Canary'] -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop | Out-Null; Log "  Canary $($Cfg['Canary']) answers on WinRM" } catch { $bad += "Canary $($Cfg['Canary']) not reachable over WinRM: $($_.Exception.Message)" }
    }
    try { Show (Invoke-Veeam 'List'); foreach ($b in @(Invoke-Veeam 'Busy')) { Log "  Veeam busy now: $b" } } catch { $bad += "Veeam: $($_.Exception.Message)" }
    if ($Cfg['Witness']) {
        # The clusters report the witness state themselves (Test-Quorum, below). From the second site's host the witness may not be reachable on 445, so this is a note only.
        if (-not (Test-Port $Cfg['Witness'] 445)) { Log "  Note: this host cannot reach witness $($Cfg['Witness']) on 445; relying on the cluster's own view of it." }
    }
    try {
        Connect-Ex $HomeEx
        $exWho = 'the service account'
        if ([string]$Cfg['ExUser']) { $exWho = [string]$Cfg['ExUser'] }
        foreach ($c in 'Set-ServerComponentState', 'Redirect-Message', 'Move-ActiveMailboxDatabase', 'Set-MailboxServer', 'Get-MailboxDatabaseCopyStatus') {
            if (-not (Get-Command $c -ErrorAction SilentlyContinue)) { $bad += "Exchange command $c is not available to $exWho (add it to the Exchange Server Management role group)" }
        }
        if (-not (Settle 'Exchange copies to settle' { Test-Ex } 15)) { $bad += 'Exchange DAG is not healthy' }
        if (-not (Settle 'SQL AG to synchronise' { Test-Sql } 10)) { $bad += 'SQL AG is not synchronised' }
        if (-not (Settle 'cluster nodes and witness' { Test-Quorum } 5)) { $bad += 'A cluster has no online witness or a node is not Up' }
        foreach ($n in $ExNodes) { Log "  Mounted on ${n}: $((Get-Mounted $n) -join ', ')" }
        foreach ($n in $SqlNodes) { Log "  AG primary on ${n}: $((Get-Primary $n) -join ', ')" }
    } catch { $bad += "Exchange/SQL/cluster checks: $($_.Exception.Message)" }
    if ($bad.Count -gt 0) { throw ('GATES: ' + ($bad -join '; ')) }
    Log 'All gates passed.'
}
# ---------------------------------------------------------------- what a side needs (read-only), reboot decisions, soft helpers
function Read-Missing($m) {
    # Missing updates for one Action1 endpoint record, or -1 when the number cannot be read.
    $c = $m.missing_critical_updates
    $o = $m.missing_other_updates
    if (($null -ne $c) -or ($null -ne $o)) { return ([int]$c + [int]$o) }
    $mu = $m.missing_updates
    if ($null -eq $mu) { return -1 }
    if (($mu -is [array]) -or ($mu -is [System.Collections.IList])) { return @($mu).Count }
    if (($mu -is [ValueType]) -or ($mu -is [string])) {
        $n = 0
        if ([int]::TryParse([string]$mu, [ref]$n)) { return $n }
        return -1
    }
    $sum = 0
    foreach ($pp in $mu.PSObject.Properties) { $pv = 0; if ([int]::TryParse([string]$pp.Value, [ref]$pv)) { $sum += $pv } }
    return $sum
}
function Get-Mark([string]$Side, [string]$Key) { [string]$G.State.Marks["plan:${Side}:$Key"] }
function Set-Mark([string]$Side, [string]$Key, [string]$Val) { $G.State.Marks["plan:${Side}:$Key"] = $Val; Save-State }
function Get-SideNeeds($side) {
    $pl = Get-SidePlan $side
    $ext = @((Api Get ("/endpoints/managed/$Org" + '?fields=*&limit=500')).items)
    $running = @($pl.Vms | Where-Object { $_.State -eq 'Running' } | ForEach-Object { $_.Name })
    $patch = @(); $pend = @()
    foreach ($n in $pl.Patch) {
        if (($n -ine $pl.Host) -and ($running -notcontains $n)) { continue }
        $m = @($ext | Where-Object { ($_.name -split '\.')[0] -ieq $n })
        $c = -1
        if ($m.Count -eq 1) { $c = Read-Missing $m[0] }
        if ($c -ne 0) { $patch += $n }
        $pr = $false
        try { $pr = [bool](Test-PendingReboot $n) } catch { Log "  could not read the reboot state of ${n}: $($_.Exception.Message)" }
        if ($pr) { $pend += $n }
        $cText = 'an unknown number of'
        if ($c -ge 0) { $cText = [string]$c }
        $pText = ''
        if ($pr) { $pText = ', a reboot is already pending' }
        Log "  ${n}: $cText update(s) missing$pText"
    }
    $crit = @($pl.Crit) + @($pl.Host)
    $drain = (@($crit | Where-Object { ($patch -contains $_) -or ($pend -contains $_) }).Count -gt 0)
    $idle = (($patch.Count -eq 0) -and ($pend.Count -eq 0))
    @{ Pl = $pl; Patch = $patch; Pending = $pend; Drain = $drain; Idle = $idle }
}
function New-VmCheckpoint([string]$H, [string]$Name, [string]$Snap) {
    try {
        Invoke-Command -ComputerName $H -ArgumentList $Name, $Snap -ScriptBlock {
            param($n, $s)
            $x = Get-VM | Where-Object { (([string]$_.Name) -split '\.')[0] -ieq $n } | Select-Object -First 1
            if (-not $x) { throw "VM $n not found" }
            try { $x | Checkpoint-VM -SnapshotName $s -ErrorAction Stop }
            catch {
                # A production checkpoint can fail inside the guest (VSS). A standard checkpoint is an acceptable fallback.
                $was = $x.CheckpointType
                if ($was -eq 'Standard') { throw }
                Set-VM -VM $x -CheckpointType Standard -ErrorAction Stop
                try { $x | Checkpoint-VM -SnapshotName $s -ErrorAction Stop } finally { Set-VM -VM $x -CheckpointType $was -ErrorAction SilentlyContinue }
            }
        } | Out-Null
        return $true
    } catch {
        Log "  checkpoint of $Name failed: $($_.Exception.Message)"
        return $false
    }
}
function Stop-Guests([string]$H, [string[]]$Names) {
    if (@($Names).Count -eq 0) { return }
    foreach ($n in $Names) { Log "  shutting down $n" }
    Invoke-Command -ComputerName $H -ArgumentList (@($Names) -join ',') -ScriptBlock {
        param($csv)
        $jobs = @()
        foreach ($v in @($csv.Split(',') | Where-Object { $_ })) {
            $x = Get-VM | Where-Object { (([string]$_.Name) -split '\.')[0] -ieq $v } | Select-Object -First 1
            if (-not $x) { throw "VM $v not found" }
            if ($x.State -eq 'Running') { $jobs += (Stop-VM -VM $x -AsJob) }
        }
        if ($jobs.Count -gt 0) { $null = Wait-Job -Job $jobs -Timeout 1200 }
        foreach ($j in $jobs) {
            if ($j.State -eq 'Failed') {
                $e = ''
                try { $null = Receive-Job -Job $j -ErrorAction Stop } catch { $e = $_.Exception.Message }
                throw "Stop-VM failed: $e"
            }
        }
    }
    foreach ($n in $Names) { Wait-Until "$n to be Off" { @(Get-HostVms $H | Where-Object { ($_.Name -eq $n) -and ($_.State -eq 'Off') }).Count -eq 1 } 20 }
}
function Wait-DC([string]$n) {
    # A domain controller must be answering before the next machine starts.
    try {
        Wait-Until "$n directory service" { Invoke-Command -ComputerName $n -ScriptBlock { @(Get-Service 'NTDS', 'Netlogon' | Where-Object { $_.Status -ne 'Running' }).Count -eq 0 } } 15
        Log "  $n directory service is up; settling for 60 seconds"
        Start-Sleep -Seconds 60
    } catch { Log "  $($_.Exception.Message) Carrying on." }
}
# ---------------------------------------------------------------- Ubuntu machines (the gbc-patch-agent over SSH)
function Get-LinuxList {
    $out = @()
    foreach ($pair in @(([string]$Cfg['LinuxHosts']) -split ',')) {
        $p = @($pair.Trim() -split '=')
        if (($p.Count -eq 2) -and $p[0].Trim() -and $p[1].Trim()) { $out += (New-Object PSObject -Property @{ Name = $p[0].Trim(); Ip = $p[1].Trim() }) }
    }
    $out
}
function Start-Ssh([string]$Ip, [string]$Cmd) {
    $dir = Join-Path $DataDir 'ssh'
    $key = Join-Path $dir 'id_ed25519'
    if (-not (Test-Path $key)) { throw "There is no SSH key at $key on this host. Run the key script first." }
    $user = [string]$Cfg['LinuxUser']
    if (-not $user) { $user = 'gbcpatch' }
    $ssh = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
    if (-not (Test-Path $ssh)) { throw "ssh.exe was not found at $ssh on this host. Install the OpenSSH Client feature." }
    $known = Join-Path $dir 'known_hosts'
    $o = [IO.Path]::GetTempFileName()
    $e = [IO.Path]::GetTempFileName()
    $argLine = "-i $key -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$known -o ConnectTimeout=45 -o ServerAliveInterval=20 -o ServerAliveCountMax=9 ${user}@${Ip} $Cmd"
    $p = Start-Process -FilePath $ssh -ArgumentList $argLine -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
    $null = $p.Handle
    New-Object PSObject -Property @{ P = $p; Out = $o; Err = $e; Ip = $Ip }
}
# ssh prints UTF-8 (apt uses an ellipsis character). Read it as UTF-8 and keep plain ASCII so the log, the page and the report never show odd characters.
function Fix-Text([string]$s) {
    $s = $s.Replace([string][char]0x2026, '...').Replace([string][char]0x2018, "'").Replace([string][char]0x2019, "'").Replace([string][char]0x201C, '"').Replace([string][char]0x201D, '"')
    [regex]::Replace($s, '[^\x00-\x7F]', '?')
}
function Wait-Ssh($H, [int]$Minutes) {
    $done = $H.P.WaitForExit($Minutes * 60000)
    $code = -1
    if ($done) { $H.P.WaitForExit(); $code = $H.P.ExitCode } else { try { $H.P.Kill() } catch { } }
    $lines = @()
    $err = ''
    try { $lines = @(Get-Content -Path $H.Out -Encoding UTF8 -ErrorAction Stop | ForEach-Object { Fix-Text ([string]$_) }) } catch { }
    try { $err = ((Get-Content -Path $H.Err -Encoding UTF8 -ErrorAction Stop | Where-Object { ([string]$_ -notmatch '^@') -and ([string]$_ -notmatch 'Permanently added') } | ForEach-Object { Fix-Text ([string]$_) }) -join ' ') } catch { }
    if ($err.Length -gt 450) { $err = $err.Substring(0, 450) }
    Remove-Item -Path $H.Out, $H.Err -Force -ErrorAction SilentlyContinue
    @{ Code = $code; Lines = $lines; Err = $err; TimedOut = (-not $done) }
}
function Invoke-Ssh([string]$Ip, [string]$Cmd, [int]$Minutes = 5) { Wait-Ssh (Start-Ssh $Ip $Cmd) $Minutes }
function Get-AgentResult($Lines, [string]$Task) {
    foreach ($l in @($Lines)) { if ([string]$l -like "RESULT|${Task}|*") { return ([string]$l).Split('|') } }
    return @()
}
function Get-RunCount($Lines) {
    foreach ($l in @($Lines)) {
        $m = [regex]::Match([string]$l, 'docker: (\d+) running')
        if ($m.Success) { return [int]$m.Groups[1].Value }
    }
    return -1
}
function Restart-LinuxVm([string]$H, [string]$Name) {
    # A graceful shutdown through Hyper-V, then start. Containers stop cleanly with the guest.
    Stop-Guests $H @($Name)
    Start-Guests $H @($Name)
}
# After a restart: wait for SSH, then compare the number of running containers with what it had before.
function Check-LinuxBack([string]$Sn, [string[]]$Names) {
    foreach ($n in $Names) {
        $m = @(Get-LinuxList | Where-Object { $_.Name -ieq $n })
        if ($m.Count -ne 1) { continue }
        $ip = $m[0].Ip
        try { Wait-Until "$n answers SSH" { Test-Port $ip 22 } 10 } catch { Warn "$n did not answer SSH within 10 minutes after the restart."; continue }
        $was = -1
        $ws = Get-Mark $Sn "linrun-$n"
        if ($ws -ne '') { $was = [int]$ws }
        $now = -1
        for ($try = 1; $try -le 5; $try++) {
            Start-Sleep -Seconds 30
            try { $now = Get-RunCount ((Invoke-Ssh $ip 'sudo /usr/local/sbin/gbc-patch-agent status' 3).Lines) } catch { $now = -1 }
            if (($was -lt 0) -or ($now -ge $was)) { break }
        }
        if (($was -ge 0) -and ($now -ge 0) -and ($now -lt $was)) { Warn "$n has $now container(s) running, it had $was before the restart. Containers without a restart policy do not come back by themselves." }
        else { Log "  $n is back, $now container(s) running" }
    }
}
# ---------------------------------------------------------------- RollCall alert pausing (a problem here is only ever a warning, it never stops a cycle)
# RollCall serves its API over HTTPS with its own certificate. Trust that one certificate error for the RollCall host only, never for anything else.
function Initialize-RcTls {
    if ($G.RcTls) { return }
    if (-not ('GbcRcCert' -as [type])) {
        Add-Type -TypeDefinition 'using System; using System.Net; using System.Net.Security; using System.Security.Cryptography.X509Certificates; public static class GbcRcCert { public static string Host = ""; public static RemoteCertificateValidationCallback Callback = new RemoteCertificateValidationCallback(Check); public static bool Check(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) { if (errors == SslPolicyErrors.None) return true; HttpWebRequest r = sender as HttpWebRequest; if (r == null || Host.Length == 0) return false; return string.Equals(r.RequestUri.Host, Host, StringComparison.OrdinalIgnoreCase); } }'
    }
    $hn = ''
    if ([string]$Cfg['RcTrustCert'] -ne 'false') { try { $hn = ([uri][string]$Cfg['RcBase']).Host } catch { } }
    [GbcRcCert]::Host = $hn
    [Net.ServicePointManager]::ServerCertificateValidationCallback = [GbcRcCert]::Callback
    $G.RcTls = $true
}
function Rc-Call([string]$Method, [string]$Path, $Body) {
    try { Initialize-RcTls } catch { return @{ Ok = $false; Code = 0; Err = "TLS setup failed: $($_.Exception.Message)" } }
    $p = @{ Method = $Method; Uri = (([string]$Cfg['RcBase']).TrimEnd('/') + $Path); Headers = @{ Authorization = ('Bearer ' + [string]$Cfg['RcKey']) }; TimeoutSec = 20 }
    if ($Body) { $p.Body = ($Body | ConvertTo-Json); $p.ContentType = 'application/json' }
    try {
        $null = Invoke-RestMethod @p
        return @{ Ok = $true; Code = 200; Err = '' }
    } catch {
        $ex = $_
        $code = 0
        try { $code = [int]$ex.Exception.Response.StatusCode } catch { }
        return @{ Ok = $false; Code = $code; Err = $ex.Exception.Message }
    }
}
function Get-RcMinutes {
    $min = 240
    $t = 0
    if ([int]::TryParse([string]$Cfg['RcMinutes'], [ref]$t)) { $min = $t }
    if ($min -lt 1) { $min = 1 }
    if ($min -gt 1440) { $min = 1440 }
    $min
}
function Rc-Warn([string]$Cat, [string]$Msg) {
    if (-not $G.RcSeen) { $G.RcSeen = @{} }
    if ($G.RcSeen[$Cat]) { Log "  RollCall: $Msg" } else { $G.RcSeen[$Cat] = $true; Warn "RollCall: $Msg" }
}
function Get-RcSideNames($side) {
    $pl = Get-SidePlan $side
    $o = @($pl.Host)
    foreach ($v in $pl.Vms) { if ($v.State -eq 'Running') { $o += $v.Name } }
    $o
}
function Get-RcAllNames {
    $o = @()
    foreach ($sd in $Sides) {
        try { $o += @(Get-RcSideNames $sd) } catch { Log "  RollCall: could not list the machines on $($sd.Name): $($_.Exception.Message)" }
    }
    $o
}
function Get-RcPausedNames { @(([string]$G.State.Marks['rc:paused']) -split ',' | Where-Object { $_ }) }
# Pause (On) or resume (Off) the alerts of the named machines in RollCall. Only machines this cycle paused are ever resumed.
function Set-RcPause([bool]$On, [string[]]$Names) {
    if ([string]$Cfg['RcPause'] -eq 'false') { Log 'skipped: RollCall pausing is switched off in Settings'; return }
    $list = @($Names | Where-Object { $_ } | Sort-Object -Unique)
    if ($list.Count -eq 0) { Log '  RollCall: nothing to do'; return }
    if ((-not [string]$Cfg['RcKey']) -or (-not [string]$Cfg['RcBase'])) {
        if ($On) { Rc-Warn 'nokey' 'Alerts were not paused because no RollCall key is set. Add a Read and pause key under Settings.' }
        return
    }
    $min = Get-RcMinutes
    $verb = 'resume'
    if ($On) { $verb = 'pause' }
    $done = @(); $unknown = @(); $bad = @()
    $down = 0; $denied = $false; $why = ''
    foreach ($n in $list) {
        if ($denied -or ($down -ge 2)) { break }
        $body = $null
        if ($On) { $body = @{ minutes = $min; reason = "GBC patch cycle $($G.State.Id)"; hold = $true } }
        $uri = "/api/v1/devices/$([uri]::EscapeDataString($n))/$verb"
        $r = Rc-Call 'Post' $uri $body
        if ((-not $r.Ok) -and ($r.Code -eq 0)) { Start-Sleep -Seconds 3; $r = Rc-Call 'Post' $uri $body }
        if ($r.Ok) { $done += $n; $down = 0 }
        elseif ($r.Code -eq 404) { $unknown += $n; $down = 0 }
        elseif (($r.Code -eq 401) -or ($r.Code -eq 403)) { $denied = $true; $why = "HTTP $($r.Code)" }
        elseif ($r.Code -eq 0) { $down++; $why = $r.Err }
        else { $bad += "$n (HTTP $($r.Code))" }
    }
    $word = 'resumed'
    if ($On) { $word = 'paused' }
    if ($denied) { Rc-Warn 'denied' "$why. RollCall refused the key. It must be a Read and pause key, and API must be switched on in RollCall." }
    elseif ($down -ge 2) { Rc-Warn 'down' "Not reachable from this host at $($Cfg['RcBase']) ($why). Alerts were not ${word}." }
    if ($unknown.Count -gt 0) { Log "  RollCall has no device called: $($unknown -join ', '). Not monitored there, so left out." }
    if ($bad.Count -gt 0) { Rc-Warn 'bad' "Could not ${verb}: $($bad -join ', ')" }
    $tail = ''
    if ($On -and ($done.Count -gt 0)) { $tail = " for up to $min minutes (held through restarts)" }
    Log "  RollCall: $($done.Count) of $($list.Count) machine(s) ${word}${tail}"
    if ($On) {
        $G.State.Marks['rc:paused'] = ((@(Get-RcPausedNames) + $done) | Sort-Object -Unique) -join ','
        $G.State.Marks['rc:ever'] = ((@(([string]$G.State.Marks['rc:ever']) -split ',' | Where-Object { $_ }) + $done) | Sort-Object -Unique) -join ','
    } else {
        $left = @($list | Where-Object { ($done -notcontains $_) -and ($unknown -notcontains $_) })
        $G.State.Marks['rc:paused'] = ($left -join ',')
    }
    Save-State
}
function Keep-RcPause($side) {
    try { Set-RcPause $true @(Get-RcSideNames $side) } catch { Log "  RollCall: $($_.Exception.Message)" }
}
# ---------------------------------------------------------------- Cloudflare load balancing alerts (a problem here is only ever a warning, it never stops a cycle)
# While a cycle runs the origins go unhealthy on purpose, so Cloudflare would send "pool unhealthy" notifications. The notification policies of type
# load_balancing_health_alert are switched off in alerts-off and only the ones switched off here are switched back on in alerts-on.
function Cf-Call([string]$Method, [string]$Path, $Body) {
    $p = @{ Method = $Method; Uri = ('https://api.cloudflare.com/client/v4' + $Path); Headers = @{ Authorization = ('Bearer ' + [string]$Cfg['CfToken']) }; TimeoutSec = 30; ContentType = 'application/json' }
    if ($Body) { $p.Body = ($Body | ConvertTo-Json -Depth 10) }
    try {
        $r = Invoke-RestMethod @p
        if (($null -ne $r.success) -and (-not [bool]$r.success)) {
            return @{ Ok = $false; Code = 200; Err = (@($r.errors | ForEach-Object { [string]$_.message }) -join '; '); Data = $r }
        }
        return @{ Ok = $true; Code = 200; Err = ''; Data = $r }
    } catch {
        $ex = $_
        $code = 0
        $msg = $ex.Exception.Message
        try { $code = [int]$ex.Exception.Response.StatusCode } catch { }
        # Windows PowerShell 5.1 has already read the reply by now and keeps its text in ErrorDetails; the stream is only the fallback.
        $body = ''
        try { if ($ex.ErrorDetails -and $ex.ErrorDetails.Message) { $body = [string]$ex.ErrorDetails.Message } } catch { }
        if (-not $body) { try { $sr = New-Object IO.StreamReader($ex.Exception.Response.GetResponseStream()); $body = [string]$sr.ReadToEnd() } catch { } }
        if ($body) {
            try {
                $j = $body | ConvertFrom-Json
                if ($j.errors) { $msg = (@($j.errors | ForEach-Object { ('[' + [string]$_.code + '] ' + [string]$_.message).Trim() }) -join '; ') }
            } catch { if ($body.Length -le 300) { $msg = $body } else { $msg = $body.Substring(0, 300) } }
        }
        return @{ Ok = $false; Code = $code; Err = $msg; Data = $null }
    }
}
function Cf-Warn([string]$Cat, [string]$Msg) {
    if (-not $G.CfSeen) { $G.CfSeen = @{} }
    if ($G.CfSeen[$Cat]) { Log "  Cloudflare: $Msg" } else { $G.CfSeen[$Cat] = $true; Warn "Cloudflare: $Msg" }
}
function Get-CfBase { '/accounts/' + [uri]::EscapeDataString(([string]$Cfg['CfAccount']).Trim()) + '/alerting/v3/policies' }
# All load balancing health policies of the account (narrowed by the CfMatch text when one is set).
function Get-CfPolicies {
    $r = Cf-Call 'Get' (Get-CfBase) $null
    if (-not $r.Ok) { return @{ Ok = $false; Items = @(); Err = "HTTP $($r.Code) $($r.Err)"; Code = $r.Code } }
    $items = @(@($r.Data.result) | Where-Object { $_ -and ([string]$_.alert_type -eq 'load_balancing_health_alert') })
    $m = ([string]$Cfg['CfMatch']).Trim()
    if ($m) { $items = @($items | Where-Object { ([string]$_.name).IndexOf($m, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
    return @{ Ok = $true; Items = $items; Err = ''; Code = 200 }
}
# The whole policy is sent back with only "enabled" changed, so nothing else about it (who is notified, filters, interval) can be lost.
function Set-CfPolicyEnabled($p, [bool]$On) {
    $body = @{ name = [string]$p.name; enabled = $On; alert_type = [string]$p.alert_type; mechanisms = $p.mechanisms }
    if ($null -ne $p.description) { $body.description = [string]$p.description }
    if ($null -ne $p.alert_interval) { $body.alert_interval = [string]$p.alert_interval }
    if ($null -ne $p.filters) { $body.filters = $p.filters }
    Cf-Call 'Put' ((Get-CfBase) + '/' + [string]$p.id) $body
}
function Get-CfOffIds { @(([string]$G.State.Marks['cf:off']) -split ',' | Where-Object { $_ }) }
function Set-CfAlerts([bool]$Pause) {
    if ([string]$Cfg['CfPause'] -eq 'false') { Log 'skipped: Cloudflare alert pausing is switched off in Settings'; return }
    if ((-not [string]$Cfg['CfToken']) -or (-not [string]$Cfg['CfAccount'])) { Log '  Cloudflare: no account id or token is set, so its load balancing alerts are left as they are'; return }
    if ((-not $Pause) -and (@(Get-CfOffIds).Count -eq 0)) { Log '  Cloudflare: nothing was switched off in this cycle, so there is nothing to switch back on'; return }
    $pol = Get-CfPolicies
    if (-not $pol.Ok) {
        $hint = ''
        if (($pol.Code -eq 401) -or ($pol.Code -eq 403)) { $hint = ' The token needs Account > Notifications > Edit for this account, and the account id in Settings must be the account id (not a zone id).' }
        Cf-Warn 'read' "Could not read the notification policies ($($pol.Err)).$hint Alerts were not changed."
        return
    }
    $verb = 'on'
    if ($Pause) { $verb = 'off' }
    if ($Pause) { $todo = @($pol.Items | Where-Object { $_.enabled -eq $true }) }
    else {
        $mine = @(Get-CfOffIds)
        $todo = @($pol.Items | Where-Object { ($mine -contains [string]$_.id) -and ($_.enabled -ne $true) })
    }
    if ($pol.Items.Count -eq 0) { Log '  Cloudflare: the account has no load balancing health notification policy, nothing to do' }
    $done = @(); $failed = @(); $failedIds = @()
    foreach ($p in $todo) {
        $r = Set-CfPolicyEnabled $p (-not $Pause)
        if ((-not $r.Ok) -and ($r.Code -eq 0)) { Start-Sleep -Seconds 3; $r = Set-CfPolicyEnabled $p (-not $Pause) }
        if ($r.Ok) { $done += $p } else { $failed += "$([string]$p.name) (HTTP $($r.Code) $($r.Err))"; $failedIds += [string]$p.id }
    }
    if ($failed.Count -gt 0) { Cf-Warn 'put' "Could not switch ${verb}: $($failed -join '; ')" }
    # Read them back, so a policy that did not really change is reported rather than assumed. Cloudflare can lag behind its own write by a few seconds
    # (seen once: the read-back was stale although the change had worked), so wait, read again, send the change once more, and only then warn.
    if ($done.Count -gt 0) {
        $want = (-not $Pause)
        $wrong = @()
        for ($rd = 1; $rd -le 3; $rd++) {
            Start-Sleep -Seconds 5
            $chk = Get-CfPolicies
            if (-not $chk.Ok) { $wrong = @(); continue }
            $wrong = @($done | Where-Object { $id = [string]$_.id; @($chk.Items | Where-Object { ([string]$_.id -eq $id) -and ([bool]$_.enabled -ne $want) }).Count -gt 0 })
            if ($wrong.Count -eq 0) { break }
            if ($rd -eq 2) {
                Log "  Cloudflare still shows $(($wrong | ForEach-Object { [string]$_.name }) -join ', ') as unchanged. Sending the change once more."
                foreach ($wp in $wrong) { $null = Set-CfPolicyEnabled $wp $want }
            }
        }
        if ($wrong.Count -gt 0) { Cf-Warn 'verify' "Cloudflare still shows these as unchanged: $(($wrong | ForEach-Object { [string]$_.name }) -join ', ')" }
    }
    $names = @($done | ForEach-Object { [string]$_.name })
    $word = 'switched back on'
    if ($Pause) { $word = 'switched off' }
    Log "  Cloudflare: $($done.Count) load balancing health notification polic(ies) $word$(if ($names.Count -gt 0) { ': ' + ($names -join ', ') })"
    if ($Pause) {
        $G.State.Marks['cf:off'] = ((@(Get-CfOffIds) + @($done | ForEach-Object { [string]$_.id })) | Sort-Object -Unique) -join ','
        $G.State.Marks['cf:names'] = ((@(([string]$G.State.Marks['cf:names']) -split ' \| ' | Where-Object { $_ }) + $names) | Sort-Object -Unique) -join ' | '
    } else {
        # Whatever was switched back on, was switched on by someone else meanwhile, or no longer exists is forgotten. Only a failed one is kept for the next try.
        $G.State.Marks['cf:off'] = (@(Get-CfOffIds | Where-Object { $failedIds -contains $_ }) -join ',')
    }
    Save-State
}
function Invoke-CfAlerts([bool]$Pause) {
    try { Set-CfAlerts $Pause } catch { Cf-Warn 'error' $_.Exception.Message }
}
function Show-CfPlan {
    if ([string]$Cfg['CfPause'] -eq 'false') { Log 'Cloudflare: alert pausing is switched off in Settings'; return }
    if ((-not [string]$Cfg['CfToken']) -or (-not [string]$Cfg['CfAccount'])) { Log 'Cloudflare: no account id or token is set, so its load balancing alerts would NOT be paused (Settings > Cloudflare alerts).'; return }
    $pol = Get-CfPolicies
    if (-not $pol.Ok) { Log "Cloudflare: cannot read the notification policies from this host. $($pol.Err)"; return }
    $on = @($pol.Items | Where-Object { $_.enabled -eq $true })
    Log "Cloudflare: reachable and the token can read policies. A cycle would switch off $($on.Count) load balancing health policy(ies) and switch them back on at the end."
    foreach ($p in $pol.Items) { Log "  policy: $([string]$p.name) (enabled: $([string]$p.enabled))" }
    Log '  (edit permission itself is only proven by the first real switch-off)'
}
# ---------------------------------------------------------------- run report: a saved copy for the website and an HTML email (a problem here is only ever logged)
function He([string]$s) { [Net.WebUtility]::HtmlEncode($s) }
function Fmt-Secs([double]$s) {
    if ($s -lt 0) { return '-' }
    $t = [int][math]::Round($s)
    $h = [int][math]::Floor($t / 3600)
    $m = [int][math]::Floor(($t % 3600) / 60)
    $x = $t % 60
    if ($h -gt 0) { return "${h}h ${m}m" }
    if ($m -gt 0) { return "${m}m ${x}s" }
    "${x}s"
}
function Get-Role([string]$n) {
    if (@($Hosts.Values) -contains $n) { return 'Hyper-V host' }
    if ($ExNodes -contains $n) { return 'Exchange' }
    if ($SqlNodes -contains $n) { return 'SQL Server' }
    foreach ($sd in $Sides) { if (@($sd.Other) -contains $n) { return 'Domain controller' } }
    if (@(Get-LinuxList | ForEach-Object { $_.Name }) -contains $n) { return 'Ubuntu' }
    'Virtual machine'
}
function Get-Res([string]$n, [string]$k) { [string]$G.State.Marks["res:${n}:$k"] }
function Get-Unpatched {
    # machines Action1 did not finish on (timed out) or failed on in this cycle, from the per-machine results
    $o = @()
    foreach ($k in @($G.State.Marks.Keys | Sort-Object)) {
        if (([string]$k) -like 'res:*:patch') {
            $v = [string]$G.State.Marks[$k]
            if (($v -eq 'Unfinished') -or ($v -like 'Failed*')) { $o += (([string]$k) -split ':', 3)[1] }
        }
    }
    @($o | Select-Object -Unique)
}
function Get-ReportData([string]$Result) {
    $st = $G.State
    $d = @{ Result = $Result; Id = [string]$st.Id; Message = [string]$st.Message; Host = $Self }
    $t0 = $null; $t1 = $null
    try { if ([string]$st.Started) { $t0 = [datetime][string]$st.Started } } catch { }
    try { if ([string]$st.Ended) { $t1 = [datetime][string]$st.Ended } } catch { }
    if (-not $t1) { $t1 = Get-Date }
    $d.Start = $t0; $d.End = $t1
    $d.Secs = -1
    if ($t0) { $d.Secs = ($t1 - $t0).TotalSeconds }
    $d.Warnings = @(@($st.Warnings) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $d.Unpatched = @()
    if ($Result -eq 'Done') { $d.Unpatched = @(Get-Unpatched) }
    $d.Pending = -2
    if (@($st.Done) -contains 'FINAL:finish') { try { $d.Pending = [int]$st.Pending } catch { } }
    # time spent per phase, from the step timings
    $d.Phases = @()
    $names = @('PREP') + @($Sides | ForEach-Object { $_.Name }) + @('FINAL')
    foreach ($ph in $names) {
        $secs = 0; $cnt = 0; $long = ''; $ls = -1
        foreach ($r in @(@($st.Steps) | Where-Object { $_ -and ([string]$_).StartsWith("${ph}:") })) {
            $p = ([string]$r) -split '\|'
            $s = 0
            if ($p.Count -ge 3) { [void][int]::TryParse($p[2], [ref]$s) }
            $secs += $s; $cnt++
            if ($s -gt $ls) { $ls = $s; $long = ($p[0] -split ':', 2)[1] }
        }
        if ($cnt -gt 0) { $d.Phases += @{ Name = $ph; Secs = $secs; Steps = $cnt; Long = $long; LongSecs = $ls } }
    }
    # one row per machine that has a recorded result
    $set = @{}
    foreach ($k in @($st.Marks.Keys)) {
        if (([string]$k).StartsWith('res:')) { $set[(([string]$k) -split ':', 3)[1]] = $true }
    }
    $d.Machines = @()
    foreach ($n in @($set.Keys | Sort-Object)) {
        $d.Machines += @{
            Name = $n; Role = (Get-Role $n); Side = (Get-Res $n 'side'); Patch = (Get-Res $n 'patch'); PatchSecs = (Get-Res $n 'patch-secs')
            Rebooted = (Get-Res $n 'rebooted'); Apt = (Get-Res $n 'apt'); AptInfo = (Get-Res $n 'apt-info'); Docker = (Get-Res $n 'docker'); DockerInfo = (Get-Res $n 'docker-info')
        }
    }
    # what each side did, from the plan marks
    $d.Sides = @()
    foreach ($sd in $Sides) {
        $sn = $sd.Name
        $pm = { param($k) [string]$st.Marks["plan:${sn}:$k"] }
        if ((& $pm 'idle') -eq '1') { $d.Sides += "${sn}: nothing needed patching or rebooting."; continue }
        if (-not (& $pm 'patch') -and -not (& $pm 'host') -and -not (& $pm 'vms')) { if (@($st.Done) -notcontains "${sn}:complete") { continue } }
        $pl = @((& $pm 'patch') -split ',' | Where-Object { $_ })
        $line = "${sn}: patched $($pl.Count) machine(s)"
        if ((& $pm 'drain') -eq '1') { $line += '; Exchange and SQL were failed over to the other side first and brought home afterwards' }
        if ((& $pm 'host') -eq '1') { $line += "; the Hyper-V host rebooted (every guest on it restarted with it)" }
        else {
            $vm = @((& $pm 'vms') -split ',' | Where-Object { $_ })
            if ($vm.Count -gt 0) { $line += "; the host did not reboot, only $($vm -join ', ') restarted" } else { $line += '; no reboot was needed' }
        }
        $d.Sides += ($line + '.')
    }
    # integrations
    $d.Integ = @()
    $rc = @(([string]$st.Marks['rc:ever']) -split ',' | Where-Object { $_ })
    if ([string]$Cfg['RcPause'] -eq 'false') { $d.Integ += @{ Name = 'RollCall'; Text = 'Alert pausing is switched off in Settings.'; Kind = 'info' } }
    elseif ($rc.Count -gt 0) { $d.Integ += @{ Name = 'RollCall'; Text = "Alerts paused for $($rc.Count) machine(s) during the cycle and resumed at the end."; Kind = 'ok' } }
    else { $d.Integ += @{ Name = 'RollCall'; Text = 'No alerts were paused (see the warnings, if any).'; Kind = 'warn' } }
    $cf = [string]$st.Marks['cf:names']
    if ([string]$Cfg['CfPause'] -eq 'false') { $d.Integ += @{ Name = 'Cloudflare'; Text = 'Alert pausing is switched off in Settings.'; Kind = 'info' } }
    elseif ($cf) { $d.Integ += @{ Name = 'Cloudflare'; Text = "Load balancing health alerts switched off for the cycle and back on afterwards: $cf."; Kind = 'ok' } }
    elseif ([string]$Cfg['CfToken']) { $d.Integ += @{ Name = 'Cloudflare'; Text = 'No load balancing health alert was changed.'; Kind = 'info' } }
    else { $d.Integ += @{ Name = 'Cloudflare'; Text = 'Not set up, so its alerts were left as they are.'; Kind = 'info' } }
    if (@($st.Done) -contains 'FINAL:veeam-on') { $d.Integ += @{ Name = 'Veeam'; Text = 'Backup jobs were disabled for the cycle and are enabled again.'; Kind = 'ok' } }
    elseif (@($st.Done) -contains 'PREP:veeam-off') { $d.Integ += @{ Name = 'Veeam'; Text = 'Backup jobs were disabled and have NOT been re-enabled yet.'; Kind = 'warn' } }
    $cp = @($st.Checkpoints | Where-Object { $_ }).Count
    if ($cp -gt 0) { $d.Integ += @{ Name = 'Checkpoints'; Text = "$cp Hyper-V checkpoint(s) are still held and need removing."; Kind = 'warn' } }
    elseif (@($st.Done | Where-Object { $_ -like '*:checkpoints-remove' }).Count -gt 0) { $d.Integ += @{ Name = 'Checkpoints'; Text = 'Taken before patching and removed afterwards.'; Kind = 'ok' } }
    $d.Ring = @($G.Ring)
    $url = 'https://' + $Self + '.' + $Domain
    if ([string]$Cfg['Port']) { $url += ':' + [string]$Cfg['Port'] }
    $d.Url = $url + '/'
    $d
}
function Rp-Pill([string]$text, [string]$kind) {
    $bg = '#e2e8f0'; $fg = '#334155'
    if ($kind -eq 'ok') { $bg = '#d1fae5'; $fg = '#065f46' }
    elseif ($kind -eq 'warn') { $bg = '#fef3c7'; $fg = '#92400e' }
    elseif ($kind -eq 'bad') { $bg = '#fee2e2'; $fg = '#991b1b' }
    elseif ($kind -eq 'info') { $bg = '#dbeafe'; $fg = '#1e40af' }
    '<span style="display:inline-block;padding:2px 9px;border-radius:10px;background:' + $bg + ';color:' + $fg + ';font-size:12px;font-weight:600;white-space:nowrap;">' + (He $text) + '</span>'
}
function Rp-Head([string]$t) {
    '<tr><td style="padding:24px 28px 8px 28px;font-family:Segoe UI,Helvetica,Arial,sans-serif;font-size:11px;letter-spacing:1.6px;text-transform:uppercase;color:#64748b;font-weight:700;">' + (He $t) + '</td></tr>'
}
function Rp-Kpi([string]$k, [string]$v, [string]$color) {
    '<td width="25%" valign="top" style="padding:4px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" bgcolor="#f1f5f9" style="background:#f1f5f9;border-radius:10px;"><tr><td style="padding:12px 14px;font-family:Segoe UI,Helvetica,Arial,sans-serif;">' +
    '<div style="font-size:10px;letter-spacing:1px;text-transform:uppercase;color:#64748b;">' + (He $k) + '</div>' +
    '<div style="font-size:24px;font-weight:700;color:' + $color + ';margin-top:2px;">' + (He $v) + '</div></td></tr></table></td>'
}
function Get-MachineCells($m) {
    # returns the status pills for one machine
    $o = @()
    $p = [string]$m.Patch
    if ($p -eq 'Success') { $o += (Rp-Pill 'Patched' 'ok') }
    elseif ($p -like 'Failed*') { $o += (Rp-Pill $p 'bad') }
    elseif ($p -eq 'Unfinished') { $o += (Rp-Pill 'Not finished' 'warn') }
    elseif ($p) { $o += (Rp-Pill $p 'info') }
    if ($m.Apt) {
        if ($m.Apt -eq 'ok') { $t = 'apt ok'; if ($m.AptInfo) { $t = 'apt ' + [string]$m.AptInfo }; $o += (Rp-Pill $t 'ok') } else { $o += (Rp-Pill ('apt ' + [string]$m.Apt) 'bad') }
    }
    if ($m.Docker) {
        if ($m.Docker -eq 'ok') { $t = 'containers ok'; if ($m.DockerInfo) { $t = 'containers ' + [string]$m.DockerInfo }; $o += (Rp-Pill $t 'ok') }
        elseif ($m.Docker -eq 'rolledback') { $o += (Rp-Pill 'containers rolled back' 'warn') }
        elseif (($m.Docker -eq 'none') -or ($m.Docker -eq 'nocompose')) { $o += (Rp-Pill 'no containers' 'info') }
        else { $o += (Rp-Pill ('containers ' + [string]$m.Docker) 'bad') }
    }
    if ($m.Rebooted) { $o += (Rp-Pill 'Rebooted' 'info') }
    $o -join ' '
}
function Build-ReportHtml($d) {
    $font = 'font-family:Segoe UI,Helvetica,Arial,sans-serif;'
    $head = '#047857'; $accent = '#10b981'; $title = 'Patch cycle completed'
    $res = [string]$d.Result
    if ($res -eq 'Done') { if ($d.Warnings.Count -gt 0) { $title = 'Patch cycle done with warnings'; $head = '#0f766e'; $accent = '#f59e0b' } }
    elseif ($res -eq 'Failed') { $head = '#b91c1c'; $accent = '#fca5a5'; $title = 'Patch cycle stopped' }
    elseif ($res -eq 'Blocked') { $head = '#b45309'; $accent = '#fcd34d'; $title = 'Patch cycle did not start' }
    elseif ($res -eq 'Test') { $head = '#1d4ed8'; $accent = '#93c5fd'; $title = 'Test report' }
    $sub = ''
    if ($d.Id) { $sub = 'Cycle ' + $d.Id }
    if ($d.Start) { $sub += '  |  started ' + $d.Start.ToString('ddd d MMM HH:mm') }
    if ($d.Start -and ($res -eq 'Done')) { $sub += '  |  finished ' + $d.End.ToString('HH:mm') }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>' + (He $title) + '</title></head>')
    [void]$sb.Append('<body style="margin:0;padding:0;background:#0f172a;">')
    [void]$sb.Append('<table role="presentation" width="100%" cellpadding="0" cellspacing="0" bgcolor="#0f172a" style="background:#0f172a;"><tr><td align="center" style="padding:28px 12px;">')
    [void]$sb.Append('<table role="presentation" width="640" cellpadding="0" cellspacing="0" bgcolor="#ffffff" style="width:640px;max-width:100%;background:#ffffff;border-radius:14px;' + $font + '">')
    [void]$sb.Append('<tr><td height="6" bgcolor="' + $accent + '" style="height:6px;font-size:1px;line-height:6px;">&nbsp;</td></tr>')
    [void]$sb.Append('<tr><td bgcolor="' + $head + '" style="background:' + $head + ';padding:26px 28px 24px 28px;color:#ffffff;' + $font + '">')
    [void]$sb.Append('<div style="font-size:11px;letter-spacing:2px;text-transform:uppercase;color:#d1fae5;">GBC patch orchestration</div>')
    [void]$sb.Append('<div style="font-size:26px;font-weight:700;margin-top:6px;line-height:1.25;color:#ffffff;">' + (He $title) + '</div>')
    [void]$sb.Append('<div style="font-size:13px;margin-top:8px;color:#e2e8f0;">' + (He $sub) + '</div></td></tr>')
    # headline numbers
    $patched = @($d.Machines | Where-Object { ($_.Patch -eq 'Success') -or ($_.Apt -eq 'ok') }).Count
    $reb = @($d.Machines | Where-Object { $_.Rebooted }).Count
    $wc = '#047857'
    if ($d.Warnings.Count -gt 0) { $wc = '#b45309' }
    $miss = '-'
    if ($d.Pending -ge 0) { $miss = [string]$d.Pending }
    [void]$sb.Append('<tr><td style="padding:20px 24px 2px 24px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>')
    [void]$sb.Append((Rp-Kpi 'Duration' (Fmt-Secs $d.Secs) '#0f172a'))
    [void]$sb.Append((Rp-Kpi 'Machines patched' ([string]$patched) '#0f172a'))
    [void]$sb.Append((Rp-Kpi 'Reboots' ([string]$reb) '#0f172a'))
    if ($d.Pending -ge 0) { [void]$sb.Append((Rp-Kpi 'Missing after' $miss $wc)) } else { [void]$sb.Append((Rp-Kpi 'Warnings' ([string]$d.Warnings.Count) $wc)) }
    [void]$sb.Append('</tr></table></td></tr>')
    if ($d.Message) {
        [void]$sb.Append('<tr><td style="padding:14px 28px 0 28px;' + $font + 'font-size:14px;line-height:1.5;color:#334155;">' + (He $d.Message) + '</td></tr>')
    }
    if (($res -eq 'Done') -and ($d.Unpatched.Count -gt 0)) {
        [void]$sb.Append('<tr><td style="padding:16px 28px 0 28px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" bgcolor="#fffbeb" style="background:#fffbeb;border:1px solid #fde68a;border-radius:10px;"><tr><td style="padding:14px 16px;' + $font + 'font-size:13.5px;line-height:1.5;color:#78350f;">')
        [void]$sb.Append('<b>Not patched this cycle: ' + (He ($d.Unpatched -join ', ')) + '</b><br>Action1 did not finish on ' + $(if ($d.Unpatched.Count -eq 1) { 'this machine' } else { 'these machines' }) + ' in time (or reported a failure), so ' + $(if ($d.Unpatched.Count -eq 1) { 'it was' } else { 'they were' }) + ' left alone and not rebooted. ' + $(if ($d.Unpatched.Count -eq 1) { 'It still has' } else { 'They still have' }) + ' updates waiting; the next cycle tries again. Check the Action1 console for the stuck automation if it keeps happening.')
        [void]$sb.Append('</td></tr></table></td></tr>')
    }
    if (($res -eq 'Failed') -or ($res -eq 'Blocked')) {
        [void]$sb.Append('<tr><td style="padding:16px 28px 0 28px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" bgcolor="#fef2f2" style="background:#fef2f2;border:1px solid #fecaca;border-radius:10px;"><tr><td style="padding:14px 16px;' + $font + 'font-size:13px;line-height:1.55;color:#7f1d1d;">')
        [void]$sb.Append('<b>What happened next</b><br>')
        if ($res -eq 'Blocked') { [void]$sb.Append('A safety gate stopped the cycle before anything was changed. Fix what the message above says; the next check will try again.') }
        else {
            [void]$sb.Append('Nothing was rolled back automatically. Servers may still be drained, guests may be off and Veeam jobs may still be disabled. Open the dashboard and use <b>Resume</b> to carry on from the last finished step, or <b>Recover</b> to send everything home and re-enable Veeam.')
            if ([string]$Cfg['AutoCycle'] -eq 'true') { [void]$sb.Append(' Automatic cycles are on, so this host will also try to resume by itself (up to three times).') }
        }
        [void]$sb.Append('</td></tr></table></td></tr>')
        $tail = @($d.Ring | Select-Object -Last 22)
        if ($tail.Count -gt 0) {
            [void]$sb.Append((Rp-Head 'Last lines of the log on this host'))
            [void]$sb.Append('<tr><td style="padding:0 28px;"><div style="font-family:Consolas,Courier New,monospace;font-size:11.5px;line-height:1.5;background:#0f172a;color:#e2e8f0;padding:12px 14px;border-radius:8px;white-space:pre-wrap;word-break:break-word;">' + ((@($tail | ForEach-Object { He ([string]$_) })) -join '<br>') + '</div></td></tr>')
        }
    }
    # where the time went
    if ($d.Phases.Count -gt 0) {
        [void]$sb.Append((Rp-Head 'Where the time went'))
        $max = 1
        foreach ($ph in $d.Phases) { if ($ph.Secs -gt $max) { $max = $ph.Secs } }
        [void]$sb.Append('<tr><td style="padding:0 28px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0">')
        foreach ($ph in $d.Phases) {
            $pct = [int][math]::Round(100.0 * $ph.Secs / $max)
            if ($pct -lt 3) { $pct = 3 }
            $rest = 100 - $pct
            $hint = ''
            if ($ph.LongSecs -ge 60) { $hint = 'longest: ' + $ph.Long + ' ' + (Fmt-Secs $ph.LongSecs) }
            [void]$sb.Append('<tr><td width="70" style="padding:6px 0;' + $font + 'font-size:13px;font-weight:700;color:#0f172a;">' + (He $ph.Name) + '</td>')
            [void]$sb.Append('<td style="padding:6px 10px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td width="' + $pct + '%" height="9" bgcolor="#3b82f6" style="height:9px;font-size:1px;line-height:9px;background:#3b82f6;">&nbsp;</td>')
            if ($rest -gt 0) { [void]$sb.Append('<td width="' + $rest + '%" height="9" bgcolor="#e2e8f0" style="height:9px;font-size:1px;line-height:9px;background:#e2e8f0;">&nbsp;</td>') }
            [void]$sb.Append('</tr></table></td>')
            [void]$sb.Append('<td width="230" align="right" style="padding:6px 0;' + $font + 'font-size:12px;color:#475569;">' + (He (Fmt-Secs $ph.Secs)) + ' <span style="color:#94a3b8;">' + (He $hint) + '</span></td></tr>')
        }
        [void]$sb.Append('</table></td></tr>')
    }
    # what each side did
    if ($d.Sides.Count -gt 0) {
        [void]$sb.Append((Rp-Head 'What each side did'))
        foreach ($l in $d.Sides) { [void]$sb.Append('<tr><td style="padding:3px 28px;' + $font + 'font-size:13px;line-height:1.5;color:#334155;">&#8226;&nbsp; ' + (He $l) + '</td></tr>') }
    }
    # machines
    if ($d.Machines.Count -gt 0) {
        [void]$sb.Append((Rp-Head 'Machines'))
        [void]$sb.Append('<tr><td style="padding:0 28px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;">')
        [void]$sb.Append('<tr>')
        foreach ($h in 'Machine', 'Role', 'Result') { [void]$sb.Append('<td style="padding:7px 8px;border-bottom:2px solid #e2e8f0;' + $font + 'font-size:11px;letter-spacing:1px;text-transform:uppercase;color:#64748b;">' + $h + '</td>') }
        [void]$sb.Append('</tr>')
        $i = 0
        foreach ($m in $d.Machines) {
            $bg = '#ffffff'
            if (($i % 2) -eq 1) { $bg = '#f8fafc' }
            $i++
            $secs = ''
            if ($m.PatchSecs) { $secs = '<div style="font-size:11px;color:#94a3b8;margin-top:3px;">Action1 took ' + (He (Fmt-Secs ([double]$m.PatchSecs))) + '</div>' }
            [void]$sb.Append('<tr bgcolor="' + $bg + '"><td valign="top" style="padding:8px;border-bottom:1px solid #eef2f7;' + $font + 'font-size:13px;font-weight:600;color:#0f172a;">' + (He $m.Name) + '</td>')
            [void]$sb.Append('<td valign="top" style="padding:8px;border-bottom:1px solid #eef2f7;' + $font + 'font-size:12px;color:#475569;">' + (He $m.Role) + '</td>')
            [void]$sb.Append('<td valign="top" style="padding:8px;border-bottom:1px solid #eef2f7;' + $font + '">' + (Get-MachineCells $m) + $secs + '</td></tr>')
        }
        [void]$sb.Append('</table></td></tr>')
    }
    # warnings
    if ($d.Warnings.Count -gt 0) {
        [void]$sb.Append((Rp-Head ('Warnings (' + $d.Warnings.Count + ')')))
        [void]$sb.Append('<tr><td style="padding:0 28px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" bgcolor="#fffbeb" style="background:#fffbeb;border:1px solid #fde68a;border-radius:10px;"><tr><td style="padding:12px 16px;' + $font + 'font-size:13px;line-height:1.55;color:#78350f;">')
        foreach ($w in $d.Warnings) { [void]$sb.Append('&#9888;&nbsp; ' + (He $w) + '<br>') }
        [void]$sb.Append('</td></tr></table></td></tr>')
    }
    # integrations
    if ($d.Integ.Count -gt 0) {
        [void]$sb.Append((Rp-Head 'Alerts, backups and checkpoints'))
        [void]$sb.Append('<tr><td style="padding:0 28px;"><table role="presentation" width="100%" cellpadding="0" cellspacing="0">')
        foreach ($g in $d.Integ) {
            [void]$sb.Append('<tr><td width="110" valign="top" style="padding:5px 0;' + $font + 'font-size:13px;font-weight:600;color:#0f172a;">' + (He $g.Name) + '</td><td valign="top" style="padding:5px 0;' + $font + 'font-size:13px;color:#475569;line-height:1.45;">' + (Rp-Pill $(if ($g.Kind -eq 'ok') { 'done' } elseif ($g.Kind -eq 'warn') { 'check' } else { 'info' }) $g.Kind) + '&nbsp; ' + (He $g.Text) + '</td></tr>')
        }
        [void]$sb.Append('</table></td></tr>')
    }
    # footer
    [void]$sb.Append('<tr><td align="left" style="padding:26px 28px 8px 28px;"><table role="presentation" cellpadding="0" cellspacing="0"><tr><td bgcolor="#2563eb" style="background:#2563eb;border-radius:8px;"><a href="' + (He $d.Url) + '" style="display:inline-block;padding:11px 22px;' + $font + 'font-size:14px;font-weight:700;color:#ffffff;text-decoration:none;">Open the dashboard</a></td></tr></table></td></tr>')
    [void]$sb.Append('<tr><td style="padding:14px 28px 26px 28px;' + $font + 'font-size:11.5px;line-height:1.6;color:#94a3b8;border-top:1px solid #eef2f7;margin-top:14px;">Sent by the GBC patch service on ' + (He ([string]$d.Host)) + ' at ' + (Get-Date).ToString('ddd d MMM yyyy HH:mm') + '. The full log, the history and a saved copy of this report are on the dashboard.</td></tr>')
    [void]$sb.Append('</table></td></tr></table></body></html>')
    $sb.ToString()
}
function Build-ReportText($d) {
    $l = @()
    $l += "GBC patch orchestration - $($d.Result)"
    if ($d.Id) { $l += "Cycle $($d.Id)" }
    $l += "Duration: $(Fmt-Secs $d.Secs)"
    if ($d.Message) { $l += $d.Message }
    $l += ''
    foreach ($ph in $d.Phases) { $l += ('  {0,-8} {1}' -f $ph.Name, (Fmt-Secs $ph.Secs)) }
    if ($d.Sides.Count -gt 0) { $l += ''; $l += @($d.Sides) }
    if ($d.Machines.Count -gt 0) {
        $l += ''
        foreach ($m in $d.Machines) {
            $bits = @()
            if ($m.Patch) { $bits += $m.Patch }
            if ($m.Apt) { $bits += "apt $($m.Apt)" }
            if ($m.Docker) { $bits += "containers $($m.Docker)" }
            if ($m.Rebooted) { $bits += 'rebooted' }
            $l += ('  {0,-14} {1}' -f $m.Name, ($bits -join ', '))
        }
    }
    if ($d.Unpatched.Count -gt 0) { $l += ''; $l += "NOT PATCHED this cycle: $($d.Unpatched -join ', '). They still have updates waiting; the next cycle tries again." }
    if ($d.Warnings.Count -gt 0) { $l += ''; $l += 'Warnings:'; foreach ($w in $d.Warnings) { $l += "  $w" } }
    if (($d.Result -eq 'Failed') -or ($d.Result -eq 'Blocked')) { $l += ''; $l += 'Last log lines:'; foreach ($x in @($d.Ring | Select-Object -Last 22)) { $l += "  $x" } }
    $l += ''
    $l += "Dashboard: $($d.Url)"
    $l -join "`r`n"
}
function Send-Mail([string]$Subject, [string]$Html, [string]$Text, [bool]$Urgent) {
    $to = @(([string]$Cfg['MailTo']) -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $hs = @(([string]$Cfg['SmtpHost']) -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $from = ([string]$Cfg['MailFrom']).Trim()
    if (($to.Count -eq 0) -or ($hs.Count -eq 0) -or (-not $from)) { return @{ Ok = $false; Err = 'The email settings are incomplete (To, From and SMTP server are all needed).'; Host = '' } }
    $port = 25
    $pp = 0
    if ([int]::TryParse([string]$Cfg['SmtpPort'], [ref]$pp) -and ($pp -gt 0)) { $port = $pp }
    $trust = ([string]$Cfg['SmtpTrustCert'] -eq 'true')
    if (-not ('GbcMailCert' -as [type])) {
        Add-Type -TypeDefinition 'using System; using System.Net.Security; using System.Security.Cryptography.X509Certificates; public static class GbcMailCert { public static bool Trust = false; public static RemoteCertificateValidationCallback Callback = new RemoteCertificateValidationCallback(Check); public static bool Check(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) { return errors == SslPolicyErrors.None || Trust; } }'
    }
    $prev = [Net.ServicePointManager]::ServerCertificateValidationCallback
    $err = ''
    try {
        [GbcMailCert]::Trust = $trust
        if ($trust) { [Net.ServicePointManager]::ServerCertificateValidationCallback = [GbcMailCert]::Callback }
        foreach ($h in $hs) {
            for ($try = 1; $try -le 2; $try++) {
                $m = $null; $c = $null
                try {
                    $m = New-Object Net.Mail.MailMessage
                    $m.From = New-Object Net.Mail.MailAddress($from)
                    foreach ($t in $to) { $m.To.Add($t) }
                    $m.Subject = $Subject
                    $m.SubjectEncoding = [Text.Encoding]::UTF8
                    $m.BodyEncoding = [Text.Encoding]::UTF8
                    if ($Urgent) { $m.Priority = [Net.Mail.MailPriority]::High }
                    $m.AlternateViews.Add([Net.Mail.AlternateView]::CreateAlternateViewFromString($Text, [Text.Encoding]::UTF8, 'text/plain'))
                    $m.AlternateViews.Add([Net.Mail.AlternateView]::CreateAlternateViewFromString($Html, [Text.Encoding]::UTF8, 'text/html'))
                    $c = New-Object Net.Mail.SmtpClient($h, $port)
                    $c.EnableSsl = ([string]$Cfg['SmtpTls'] -eq 'true')
                    $c.Timeout = 30000
                    $u = ([string]$Cfg['SmtpUser']).Trim()
                    if ($u -eq 'integrated') { $c.UseDefaultCredentials = $true }
                    elseif ($u) { $c.Credentials = New-Object Net.NetworkCredential($u, [string]$Cfg['SmtpPass']) }
                    $c.Send($m)
                    return @{ Ok = $true; Err = ''; Host = $h }
                } catch {
                    $err = $_.Exception.Message
                    $in = $_.Exception.InnerException
                    while ($in) { $err += ' / ' + $in.Message; $in = $in.InnerException }
                    $err = "${h}:${port}: $err"
                    Start-Sleep -Seconds 10
                } finally {
                    if ($m) { $m.Dispose() }
                    if ($c) { $c.Dispose() }
                }
            }
        }
    } finally {
        [Net.ServicePointManager]::ServerCertificateValidationCallback = $prev
    }
    return @{ Ok = $false; Err = $err; Host = '' }
}
# Builds the report, keeps a copy under reports\ for the website, and emails it when email is set up. Test reports always try to send.
function Send-RunReport([string]$Result) {
    if ($G.Dry) { return }
    $d = Get-ReportData $Result
    $html = Build-ReportHtml $d
    $text = Build-ReportText $d
    $dir = Join-Path $DataDir 'reports'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $fid = [string]$d.Id
    if (-not $fid) { $fid = (Get-Date).ToString('yyyyMMdd-HHmm') }
    $name = "$fid-$Result-$((Get-Date).ToString('HHmmss')).html"
    [IO.File]::WriteAllText((Join-Path $dir $name), $html, (New-Object Text.UTF8Encoding($false)))
    $G.LastReport = $name
    try { Get-ChildItem -Path $dir -Filter '*.html' | Sort-Object LastWriteTime -Descending | Select-Object -Skip 60 | Remove-Item -Force -ErrorAction SilentlyContinue } catch { }
    Log "Run report saved: $name"
    $test = ($Result -eq 'Test')
    if ((-not $test) -and ($Result -eq 'Blocked')) { Log '  A blocked cycle is not emailed (nothing was changed).'; return }
    if ((-not $test) -and ([string]$Cfg['MailOn'] -eq 'false')) { Log '  Email is switched off in Settings.'; return }
    if ((-not [string]$Cfg['MailTo']) -or (-not [string]$Cfg['SmtpHost']) -or (-not [string]$Cfg['MailFrom'])) {
        Log '  Email is not set up (Settings > Email report), so the report was not sent.'
        return
    }
    if ($Result -eq 'Failed') {
        # An automatic resume that fails the same way again must not send the same email again.
        if ([string]$G.State.Marks['mail:failed'] -eq ($G.State.Id + '|' + $G.State.Message)) { Log '  This failure was already emailed.'; return }
    }
    $subject = '[GBC patch] '
    if ($Result -eq 'Done') {
        if ($d.Warnings.Count -gt 0) {
            $subject += "Cycle $($d.Id) done with warnings in $(Fmt-Secs $d.Secs)"
            if ($d.Unpatched.Count -gt 0) { $subject += ". NOT PATCHED: $($d.Unpatched -join ', ')" }
            $subject += " ($($d.Warnings.Count) warning(s))"
        }
        else { $subject += "Cycle $($d.Id) completed in $(Fmt-Secs $d.Secs)" }
    }
    elseif ($Result -eq 'Failed') { $subject += "FAILED: cycle $($d.Id) stopped. $($d.Message)" }
    else { $subject += "Test report ($($d.Id))" }
    if ($subject.Length -gt 180) { $subject = $subject.Substring(0, 180) }
    $r = Send-Mail $subject $html $text ($Result -eq 'Failed')
    if ($r.Ok) {
        Log "  Report emailed to $([string]$Cfg['MailTo']) via $($r.Host)."
        if ($Result -eq 'Failed') { $G.State.Marks['mail:failed'] = ($G.State.Id + '|' + $G.State.Message); Save-State }
    } else {
        Log "  The report could not be emailed: $($r.Err)"
    }
}
function Show-MailPlan {
    if ((-not [string]$Cfg['MailTo']) -or (-not [string]$Cfg['SmtpHost']) -or (-not [string]$Cfg['MailFrom'])) { Log 'Email report: not set up (Settings > Email report). The report is still saved on the website.'; return }
    if ([string]$Cfg['MailOn'] -eq 'false') { Log 'Email report: set up but switched off in Settings.'; return }
    $tls = 'no encryption'
    if ([string]$Cfg['SmtpTls'] -eq 'true') { $tls = 'STARTTLS' }
    Log "Email report: a cycle that completes or fails is emailed to $([string]$Cfg['MailTo']) from $([string]$Cfg['MailFrom']) via $([string]$Cfg['SmtpHost']):$([string]$Cfg['SmtpPort']) ($tls). Use Send test report to try it now."
}
# ---------------------------------------------------------------- health snapshot for the website (read-only; every part is separate, so one failure never hides the rest)
function Invoke-Health {
    $o = @{ When = (Get-Date).ToString('s'); By = $Self; Errors = @(); Hosts = @(); Copies = @(); Sql = @(); Quorum = @() }
    foreach ($h in $Hosts.Values) {
        try {
            $r = Invoke-Command -ComputerName $h -ErrorAction Stop -ScriptBlock {
                $os = Get-CimInstance Win32_OperatingSystem
                $letters = @('C')
                foreach ($dd in @(Get-VM | Get-VMHardDiskDrive)) { if ($dd.Path -match '^([A-Za-z]):') { $letters += $Matches[1].ToUpper() } }
                $vols = @()
                foreach ($l in @($letters | Select-Object -Unique)) {
                    $v = Get-Volume -DriveLetter $l -ErrorAction SilentlyContinue
                    if ($v) { $vols += ('{0}: {1} of {2} GB free' -f $l, [math]::Round($v.SizeRemaining / 1073741824, 1), [math]::Round($v.Size / 1073741824, 0)) }
                }
                $vms = @(Get-VM | ForEach-Object { '{0}={1}' -f (([string]$_.Name) -split '\.')[0], [string]$_.State })
                New-Object PSObject -Property @{ Boot = $os.LastBootUpTime.ToString('s'); Vmms = [string](Get-Service vmms).Status; Vols = ($vols -join '; '); Vms = ($vms -join '; ') }
            }
            $o.Hosts += @{ Name = [string]$h; Boot = [string]$r.Boot; Vmms = [string]$r.Vmms; Vols = [string]$r.Vols; Vms = [string]$r.Vms }
        } catch { $o.Errors += "Host ${h}: $($_.Exception.Message)" }
    }
    try {
        Connect-Ex $HomeEx
        foreach ($n in $ExNodes) {
            foreach ($c in @(Get-MailboxDatabaseCopyStatus -Server $n -ErrorAction Stop)) {
                $o.Copies += @{ Name = [string]$c.Name; Status = [string]$c.Status; Copy = [int]$c.CopyQueueLength; Replay = [int]$c.ReplayQueueLength; Index = [string]$c.ContentIndexState }
            }
        }
    } catch { $o.Errors += "Exchange: $($_.Exception.Message)" }
    foreach ($n in $SqlNodes) {
        try {
            $prim = @(Get-Primary $n)
            $bad = [int](Sql $n 'SELECT COUNT(*) AS n FROM sys.dm_hadr_database_replica_states WHERE synchronization_state <> 2').n
            $o.Sql += @{ Node = [string]$n; Primary = ($prim -join ', '); Unsynced = $bad }
        } catch { $o.Errors += "SQL ${n}: $($_.Exception.Message)" }
    }
    foreach ($c in @(@{ Name = 'Exchange DAG'; Node = $HomeEx }, @{ Name = 'SQL cluster'; Node = $HomeSql })) {
        try {
            $r = Invoke-Command -ComputerName $c.Node -ErrorAction Stop -ScriptBlock {
                $q = Get-ClusterQuorum -ErrorAction Stop
                $wn = 'none'; $ws = 'none'
                if ($q.QuorumResource) { $wn = [string]$q.QuorumResource.Name; $ws = [string]$q.QuorumResource.State }
                $nodes = @(Get-ClusterNode -ErrorAction Stop | ForEach-Object { "$($_.Name)=$($_.State)" })
                New-Object PSObject -Property @{ Type = [string]$q.QuorumType; Witness = $wn; WitnessState = $ws; Nodes = ($nodes -join ' ') }
            }
            $o.Quorum += @{ Name = [string]$c.Name; Type = [string]$r.Type; Witness = [string]$r.Witness; WitnessState = [string]$r.WitnessState; Nodes = [string]$r.Nodes }
        } catch { $o.Errors += "$($c.Name) cluster: $($_.Exception.Message)" }
    }
    [IO.File]::WriteAllText((Join-Path $DataDir 'health.json'), ($o | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
    Log "Health snapshot saved: $($o.Hosts.Count) host(s), $($o.Copies.Count) mailbox copies, $($o.Sql.Count) SQL node(s), $($o.Quorum.Count) cluster(s), $($o.Errors.Count) problem(s) reading."
    foreach ($e in $o.Errors) { Log "  $e" }
}
function Show-Plan {
    foreach ($side in $Sides) {
        $other = @($Sides | Where-Object { $_.Name -ne $side.Name })[0]
        Log "PLAN $($side.Name): run by $($Hosts[$other.Name]); host $($Hosts[$side.Name])"
        $nd = Get-SideNeeds $side
        if ($nd.Idle) {
            Log '  nothing is missing and no reboot is pending: this side would be skipped'
        } else {
            Log "  would patch: $($nd.Patch -join ', ')"
            $dText = 'no, only ordinary VMs are involved'
            if ($nd.Drain) { $dText = 'yes, a server, domain controller or the host is involved' }
            Log "  Exchange and SQL moved to the other side first: $dText"
            Log "  reboots are decided after patching: the host only if it needs one, otherwise only the VMs that need one"
        }
        $lx = @((Get-SidePlan $side).Linux)
        if (($lx.Count -gt 0) -and ($Hosts[$other.Name] -ine $Self)) {
            Log "  Ubuntu ($(($lx | ForEach-Object { $_.Name }) -join ', ')): this side is run by $($Hosts[$other.Name]), so the SSH path is tested by a Dry run started there."
            $lx = @()
        }
        foreach ($m in $lx) {
            try {
                $r = Invoke-Ssh $m.Ip 'sudo /usr/local/sbin/gbc-patch-agent status' 3
                $ro = @(Get-AgentResult $r.Lines 'status')
                if (($ro.Count -ge 3) -and ($ro[2] -eq 'ok')) { foreach ($l in $r.Lines) { if ($l -notlike 'RESULT|*') { Log "  Ubuntu $($m.Name): $l" } } }
                else { Log "  Ubuntu $($m.Name): cannot run the agent from this host. $($r.Err)" }
            } catch { Log "  Ubuntu $($m.Name): $($_.Exception.Message)" }
        }
    }
    if ([string]$Cfg['RcPause'] -eq 'false') { Log 'RollCall: pausing is switched off in Settings' }
    elseif (-not [string]$Cfg['RcKey']) { Log 'RollCall: no key is set, so alerts would NOT be paused. Add a Read and pause key under Settings.' }
    else {
        $t = Rc-Call 'Get' '/api/v1/alerts' $null
        if ($t.Ok) {
            $nm = @(Get-RcAllNames | Sort-Object -Unique)
            Log "RollCall: reachable from this host and the key was accepted. A cycle would pause $($nm.Count) machine(s) for up to $(Get-RcMinutes) minutes and resume them at the end."
            Log "  (pause permission itself is only proven by the first real pause) $($nm -join ', ')"
        }
        elseif (($t.Code -eq 401) -or ($t.Code -eq 403)) { Log "RollCall: HTTP $($t.Code), the key was refused." }
        else { Log "RollCall: cannot reach $($Cfg['RcBase']) from this host. $($t.Err)" }
    }
    Show-CfPlan
    Show-MailPlan
    Log "Canary: $($Cfg['Canary']) is patched first, and rebooted and baked only if it needs it. Reboot notice: $NoticeMin minute(s) if anyone is signed in."
}

# ---------------------------------------------------------------- one side (executor patches the OTHER host's side)
function Invoke-Failover($side) {
    $ex = $side.Ex; $sq = $side.Sql
    $exMate = @($ExNodes | Where-Object { $_ -ne $ex })[0]
    $sqMate = @($SqlNodes | Where-Object { $_ -ne $sq })[0]
    Connect-Ex $exMate
    Wait-Until 'DAG and AG healthy' { (Test-Ex -Drain $ex) -and (Test-Sql) } 30
    Set-ServerComponentState $ex -Component HubTransport -State Draining -Requester Maintenance -ErrorAction Stop
    # Draining makes the Transport worker restart for a few seconds, so the first Redirect-Message can find the service down. Retry.
    $redirected = $false
    for ($try = 1; ($try -le 8) -and (-not $redirected); $try++) {
        try { Redirect-Message -Server $ex -Target "$exMate.$Domain" -Confirm:$false -ErrorAction Stop; $redirected = $true }
        catch {
            if ($try -ge 8) { throw }
            Log "  Redirect-Message attempt $try failed (Transport on $ex is restarting after the drain). Trying again in 30 seconds."
            Start-Sleep -Seconds 30
        }
    }
    Set-MailboxServer $ex -DatabaseCopyAutoActivationPolicy Blocked -ErrorAction Stop
    foreach ($db in (Get-Mounted $ex)) { Move-ActiveMailboxDatabase $db -ActivateOnServer $exMate -Confirm:$false -ErrorAction Stop | Out-Null }
    Invoke-Command -ComputerName $ex -ArgumentList $exMate -ScriptBlock {
        param($mate)
        $g = Get-ClusterGroup 'Cluster Group' -ErrorAction Stop
        if ($g.OwnerNode.Name -eq $env:COMPUTERNAME) { Move-ClusterGroup 'Cluster Group' -Node $mate -ErrorAction Stop | Out-Null }
        if ((Get-ClusterGroup 'Cluster Group' -ErrorAction Stop).OwnerNode.Name -eq $env:COMPUTERNAME) { throw 'Cluster group is still on this node.' }
        Suspend-ClusterNode -Name $env:COMPUTERNAME -ErrorAction Stop | Out-Null
    }
    Wait-Until "no active databases on $ex" { @(Get-Mounted $ex).Count -eq 0 } 15
    Set-ServerComponentState $ex -Component ServerWideOffline -State Inactive -Requester Maintenance -ErrorAction Stop
    foreach ($ag in (Get-Primary $sq)) { Sql $sqMate "ALTER AVAILABILITY GROUP [$ag] FAILOVER" | Out-Null }
    Wait-Until 'AG synchronised after failover' { Test-Sql } 15
}

function Run-Side($side) {
    $G.Phase = $side.Name
    $sn = $side.Name
    $h = $Hosts[$sn]
    $ex = $side.Ex; $sq = $side.Sql
    $exMate = @($ExNodes | Where-Object { $_ -ne $ex })[0]
    $nodeNames = @($ex, $sq) + @($side.Other)
    if ($h -ieq $Self) { throw "Side $sn is on $Self. This service cannot patch its own host." }

    # A side that the previous version of the engine started (gates done, no plan) finishes the old way: everything patched, drained and rebooted.
    if ((@($G.State.Done) -contains "${sn}:gates") -and (@($G.State.Done) -notcontains "${sn}:plan")) {
        Log 'Continuing a side that the previous version started. It keeps the old behaviour: everything is patched and the host reboots.'
        $pl0 = Get-SidePlan $side
        Set-Mark $sn 'patch' ($pl0.Patch -join ',')
        Set-Mark $sn 'pend' ''
        Set-Mark $sn 'drain' '1'
        Set-Mark $sn 'idle' '0'
        Set-Mark $sn 'host' '1'
        Set-Mark $sn 'vms' ''
        $G.State.Done = @($G.State.Done) + "${sn}:plan" + "${sn}:assess"
        Save-State
    }

    Step 'gates' {
        Connect-Ex $exMate
        Wait-Until 'DAG and AG healthy' { (Test-Ex -Drain $ex) -and (Test-Sql) } 30
        Wait-Until 'both clusters have quorum and an online witness' { Test-Quorum } 15
        Wait-Until 'Veeam idle' { Test-VeeamIdle } 120
        foreach ($x in $Hosts.Values) { if (-not (Test-HostSpace $x)) { throw "$x is low on free space" } }
    }
    Step 'plan' {
        Keep-RcPause $side
        $nd = Get-SideNeeds $side
        $dm = '0'
        if ($nd.Drain) { $dm = '1' }
        $im = '0'
        if ($nd.Idle) { $im = '1' }
        Set-Mark $sn 'patch' ($nd.Patch -join ',')
        Set-Mark $sn 'pend' ($nd.Pending -join ',')
        Set-Mark $sn 'drain' $dm
        Set-Mark $sn 'idle' $im
        if ($nd.Idle) { Log 'Nothing to patch and no reboot pending on this side. Only the canary (if any) is looked at.' }
        elseif ($nd.Drain) { Log "Plan: patch $($nd.Patch -join ', '). Exchange and SQL move to the other side first." }
        else { Log "Plan: patch $($nd.Patch -join ', '). Only ordinary VMs are involved, so nothing is failed over." }
    }
    Step 'checkpoint' {
        if ((Get-Mark $sn 'idle') -eq '1') { Log 'skipped: nothing to do on this side'; return }
        $pl = Get-SidePlan $side
        $want = @((Get-Mark $sn 'patch') -split ',' | Where-Object { $_ })
        $snap = 'GBC-Orch-' + $G.State.Id
        foreach ($v in $pl.Others) {
            if ($want -notcontains $v.Name) { continue }
            $tag = "$sn|$($v.Name)|$snap"
            if (@($G.State.Checkpoints) -contains $tag) { continue }
            if (New-VmCheckpoint $h $v.Name $snap) {
                Add-StateItem 'Checkpoints' $tag
                Log "  checkpoint taken: $($v.Name)"
            } else {
                Warn "no checkpoint for $($v.Name), so it is not patched this cycle"
                Set-Mark $sn "nocp-$($v.Name)" '1'
            }
        }
    }
    Step 'canary' {
        $c = [string]$Cfg['Canary']
        $pl = Get-SidePlan $side
        if (-not ($c -and (@($pl.Vms | Where-Object { $_.Name -eq $c }).Count -eq 1))) { Log 'No canary on this side.'; return }
        $ext = @((Api Get ("/endpoints/managed/$Org" + '?fields=*&limit=500')).items)
        $cm = @($ext | Where-Object { ($_.name -split '\.')[0] -ieq $c })
        $cnt = -1
        if ($cm.Count -eq 1) { $cnt = Read-Missing $cm[0] }
        $pr = $false
        try { $pr = [bool](Test-PendingReboot $c) } catch { }
        if (($cnt -eq 0) -and (-not $pr)) { Log "Canary $c has nothing to patch and no reboot pending."; return }
        Log "Canary $c"
        if ($cnt -ne 0) {
            $snap = 'GBC-Orch-' + $G.State.Id
            $tag = "$sn|$c|$snap"
            if (@($G.State.Checkpoints) -notcontains $tag) {
                if (New-VmCheckpoint $h $c $snap) { Add-StateItem 'Checkpoints' $tag; Log "  checkpoint taken: $c" }
                else { Warn "no checkpoint for the canary $c, so it is not patched this cycle"; return }
            }
            $r = Patch-Action1 @($c)
            if (@($r.Failed).Count -gt 0) { throw "The canary $c was not patched cleanly. Stopping before the real servers are touched." }
            if (@($r.Unfinished).Count -gt 0) { Warn "Action1 never started on the canary $c, so this cycle was not tested on it. Carrying on."; return }
        }
        $pr = [bool](Test-PendingReboot $c)
        if ($pr) {
            Send-Notice @($c) $NoticeMin
            Reboot-And-Wait @($c) 'canary'
            Invoke-Command -ComputerName $c -ScriptBlock { $env:COMPUTERNAME } | Out-Null
            $bake = [int]$Cfg['CanaryBake']
            if ($bake -gt 0) { Log "Canary is back. Bake time $bake minute(s)."; Start-Sleep -Seconds ($bake * 60) }
        } else { Log "Canary $c is patched and needs no reboot." }
        Invoke-Command -ComputerName $c -ScriptBlock { $env:COMPUTERNAME } | Out-Null
    }
    Step 'failover' {
        if ((Get-Mark $sn 'drain') -ne '1') { Log 'skipped: no server on this side needs to be drained'; return }
        Invoke-Failover $side
    }
    Step 'patch' {
        $names = @((Get-Mark $sn 'patch') -split ',' | Where-Object { $_ -and ((Get-Mark $sn "nocp-$_") -ne '1') })
        if ($names.Count -eq 0) { Log 'skipped: nothing to patch'; return }
        $r = Patch-Action1 $names
        if (@($r.Failed).Count -gt 0) {
            # One quick second go for anything Action1 reported as failed: a busy agent or a lost connection clears on its own.
            $again = @($r.Failed)
            Log "Retrying Action1 once on: $($again -join ', ')"
            Start-Sleep -Seconds 30
            $r2 = Patch-Action1 $again
            $r = @{ Failed = @($r2.Failed); Unfinished = @(@($r.Unfinished) + @($r2.Unfinished)) }
        }
        foreach ($n in @($r.Failed)) { Warn "Action1 could not patch $n. It is left alone this cycle."; Set-Mark $sn "norb-$n" '1' }
        foreach ($n in @($r.Unfinished)) { Warn "Action1 had not finished on $n in time. It is not rebooted this cycle."; Set-Mark $sn "norb-$n" '1' }
    }
    Step 'linux' {
        $lin = @((Get-SidePlan $side).Linux)
        if ($lin.Count -eq 0) { Log 'skipped: no Ubuntu machines on this side'; Set-Mark $sn 'linreb' ''; return }
        $verb = 'apt'
        if ([string]$Cfg['LinuxDocker'] -ne 'false') { $verb = 'all' }
        $jobs = @()
        foreach ($m in $lin) {
            try {
                # A login can stall for a moment (seen on two different machines in one day), so a failed status check is tried once more before the machine is skipped.
                $st = $null
                $so = @()
                for ($try = 1; $try -le 2; $try++) {
                    $st = Invoke-Ssh $m.Ip 'sudo /usr/local/sbin/gbc-patch-agent status' 3
                    $so = @(Get-AgentResult $st.Lines 'status')
                    if (($so.Count -ge 3) -and ($so[2] -eq 'ok')) { break }
                    if ($try -lt 2) { Log "  $($m.Name): the status check did not answer ($(@($st.Lines | Where-Object { $_ -like 'RESULT|*' }) -join ' ') $($st.Err)). Trying once more in 30 seconds."; Start-Sleep -Seconds 30 }
                }
                if (($so.Count -lt 3) -or ($so[2] -ne 'ok')) { Warn "Cannot run the patch agent on $($m.Name): $(@($st.Lines | Where-Object { $_ -like 'RESULT|*' }) -join ' ') $($st.Err) It is skipped this cycle."; continue }
                foreach ($l in $st.Lines) { if ($l -notlike 'RESULT|*') { Log "  $($m.Name): $l" } }
                # The agent is installed by hand on each machine, so an older one can still be there. Version 2 does full-upgrade (new kernels); version 1 only does a plain upgrade.
                $av = 0
                foreach ($f in @($so | Select-Object -Skip 3)) { if ($f -like 'version=*') { [void][int]::TryParse(($f -split '=', 2)[1], [ref]$av) } }
                if ($av -lt 2) { Log "  $($m.Name): the patch agent here is version $av. Version 2 also installs new kernels (apt full-upgrade); run gbc_ubuntu_agent_update.sh on this machine once to get it." }
                Set-Mark $sn "linrun-$($m.Name)" ([string](Get-RunCount $st.Lines))
                $jobs += (New-Object PSObject -Property @{ M = $m; H = (Start-Ssh $m.Ip "sudo /usr/local/sbin/gbc-patch-agent $verb") })
            } catch { Warn "Cannot reach $($m.Name): $($_.Exception.Message) It is skipped this cycle." }
        }
        $reb = @()
        foreach ($x in $jobs) {
            $n = $x.M.Name
            $r = Wait-Ssh $x.H 60
            foreach ($l in $r.Lines) { if ($l -notlike 'RESULT|*') { Log "  ${n}: $l" } }
            if ($r.TimedOut) { Warn "The patch agent on $n ran for over 60 minutes and was stopped."; continue }
            $a = @(Get-AgentResult $r.Lines 'apt')
            $d = @(Get-AgentResult $r.Lines 'docker')
            if ($a.Count -lt 3) { Warn "The patch agent on $n gave no result (exit code $($r.Code)). $($r.Err)"; continue }
            Set-Res $n 'side' $sn
            Set-Res $n 'apt' ([string]$a[2])
            Set-Res $n 'apt-info' ((@($a | Select-Object -Skip 3) | Where-Object { ($_ -like 'upgraded=*') -or (($_ -like 'held=*') -and ($_ -ne 'held=0')) }) -join ' ')
            if ($d.Count -ge 3) { Set-Res $n 'docker' ([string]$d[2]); Set-Res $n 'docker-info' ((@($d | Select-Object -Skip 3) | Where-Object { $_ -like 'updated=*' }) -join ' ') }
            if ($a[2] -ne 'ok') { Warn "apt upgrade on ${n}: $($a[2]) $($a | Select-Object -Skip 3)" }
            elseif ($a -contains 'reboot=yes') { $reb += $n }
            if (($a[2] -eq 'ok') -and ($a -contains 'mode=upgrade')) { Warn "apt full-upgrade on $n would have removed packages, so only a plain upgrade was run and a new kernel (if any) is still held back. A person needs to look at it (see the log)." }
            if ($d.Count -ge 3) {
                if ($d[2] -eq 'rolledback') { Warn "A Docker update on $n was not healthy and was rolled back to the old images ($($d | Select-Object -Skip 3))." }
                elseif ($d[2] -eq 'failed') { Warn "A Docker update on $n failed and the rollback did not recover it ($($d | Select-Object -Skip 3)). Needs a person." }
            }
        }
        Set-Mark $sn 'linreb' ($reb -join ',')
        if ($reb.Count -gt 0) { Log "Ubuntu machines that need a restart: $($reb -join ', ')" }
    }
    Step 'assess' {
        if ((Get-Mark $sn 'idle') -eq '1') {
            Set-Mark $sn 'host' '0'
            Set-Mark $sn 'vms' (Get-Mark $sn 'linreb')
            if ((Get-Mark $sn 'linreb') -eq '') { Log 'skipped: nothing to do on this side' } else { Log "Restart needed only on: $(Get-Mark $sn 'linreb')" }
            return
        }
        $cand = @(((Get-Mark $sn 'patch') -split ',') + ((Get-Mark $sn 'pend') -split ',') | Where-Object { $_ } | Select-Object -Unique)
        $hostNeeds = $false
        $vms = @()
        foreach ($n in $cand) {
            if ((Get-Mark $sn "norb-$n") -eq '1') { continue }
            $need = $false
            try { $need = [bool](Test-PendingReboot $n) } catch { Log "  could not read the reboot state of ${n}: $($_.Exception.Message). Leaving it for the next cycle." }
            if ($need) { if ($n -ieq $h) { $hostNeeds = $true } else { $vms += $n } }
        }
        $linReb = @((Get-Mark $sn 'linreb') -split ',' | Where-Object { $_ })
        if ((-not $hostNeeds) -and ($linReb.Count -gt 0)) { $vms += $linReb }
        $hm = '0'
        if ($hostNeeds) { $hm = '1' }
        Set-Mark $sn 'host' $hm
        Set-Mark $sn 'vms' ($vms -join ',')
        if ($hostNeeds) { Log "The host $h needs a reboot. Every guest on it restarts with it." }
        elseif ($vms.Count -gt 0) { Log "Reboot needed only on: $($vms -join ', '). The host is not rebooted." }
        else { Log 'No reboot is needed on this side.' }
        $critNeeds = ($hostNeeds -or (@($vms | Where-Object { $nodeNames -contains $_ }).Count -gt 0))
        if ($critNeeds -and ((Get-Mark $sn 'drain') -ne '1')) {
            Log 'A server that needs a reboot was not drained. Draining it now.'
            Invoke-Failover $side
            Set-Mark $sn 'drain' '1'
        }
    }
    Step 'notice' {
        $hostNeeds = ((Get-Mark $sn 'host') -eq '1')
        $vms = @((Get-Mark $sn 'vms') -split ',' | Where-Object { $_ })
        if ((-not $hostNeeds) -and ($vms.Count -eq 0)) { Log 'skipped: nothing is rebooting'; return }
        $who = @($vms | Where-Object { Test-Win $_ })
        if ($hostNeeds) {
            $pl = Get-SidePlan $side
            $who = @($nodeNames) + @($h)
            foreach ($o in $pl.Others) { if ((Test-Win $o.Name) -and ($o.State -eq 'Running')) { $who += $o.Name } }
        }
        Send-Notice $who $NoticeMin
    }
    Step 'stop-guests' {
        if ((Get-Mark $sn 'host') -ne '1') { Log 'skipped: the host does not need a reboot'; return }
        $pl = Get-SidePlan $side
        foreach ($v in $pl.Vms) { if ($v.State -eq 'Running') { Add-StateItem 'WasRunning' "$sn|$($v.Name)" } }
        $running = @($pl.Vms | Where-Object { $_.State -eq 'Running' } | ForEach-Object { $_.Name })
        $first = @($pl.Others | ForEach-Object { $_.Name }) + @($sq, $ex)
        # Everything except the domain controllers goes down together; the domain controllers go last.
        Stop-Guests $h @($first | Where-Object { $running -contains $_ })
        Stop-Guests $h @(@($side.Other) | Where-Object { $running -contains $_ })
    }
    Step 'reboot-host' {
        if ((Get-Mark $sn 'host') -ne '1') { Log 'skipped: the host does not need a reboot'; return }
        Reboot-And-Wait @($h) 'host'
    }
    Step 'start-guests' {
        if ((Get-Mark $sn 'host') -ne '1') { Log 'skipped: the host was not rebooted'; return }
        $running = @($G.State.WasRunning | Where-Object { $_ -like "$sn|*" } | ForEach-Object { ($_ -split '\|')[1] })
        $first = @($side.Other) + @($sq, $ex)
        $order = @($first | Where-Object { $running -contains $_ }) + @($running | Where-Object { $first -notcontains $_ })
        Start-Guests $h $order
        $linBack = @(@(Get-LinuxList | ForEach-Object { $_.Name }) | Where-Object { $running -contains $_ })
        if ($linBack.Count -gt 0) { Check-LinuxBack $sn $linBack }
    }
    Step 'reboot-vms' {
        $vms = @((Get-Mark $sn 'vms') -split ',' | Where-Object { $_ })
        if (((Get-Mark $sn 'host') -eq '1') -or ($vms.Count -eq 0)) { Log 'skipped: no separate VM reboot needed'; return }
        # Ordinary VMs first, then domain controllers, then SQL, then Exchange (the last two are already drained).
        $order = @($vms | Where-Object { $nodeNames -notcontains $_ }) + @($vms | Where-Object { @($side.Other) -contains $_ }) + @($vms | Where-Object { $_ -eq $sq }) + @($vms | Where-Object { $_ -eq $ex })
        $linNames = @(Get-LinuxList | ForEach-Object { $_.Name })
        foreach ($n in $order) {
            Log "  rebooting $n"
            if ($linNames -contains $n) { Restart-LinuxVm $h $n; Check-LinuxBack $sn @($n); continue }
            Reboot-And-Wait @($n) "vm-$sn"
            if (@($side.Other) -contains $n) { Wait-DC $n }
        }
    }
    Step 'post-boot' {
        if ((Get-Mark $sn 'idle') -eq '1') { Log 'skipped: nothing was done on this side'; return }
        if ((Get-Mark $sn 'drain') -eq '1') { Wait-Services $side }
        $rebooted = (((Get-Mark $sn 'host') -eq '1') -or ((Get-Mark $sn 'vms') -ne ''))
        if (-not $rebooted) { Log 'No reboot happened, so there is nothing to wait for.'; return }
        $chk = @(@($nodeNames) + @((Get-Mark $sn 'patch') -split ',' | Where-Object { $_ -and ($_ -ine $h) }) | Select-Object -Unique)
        $need = @($chk | Where-Object { try { Test-PendingReboot $_ } catch { $false } })
        if ($need.Count -gt 0) {
            Log "Reboot still pending on $($need -join ', '). One extra reboot."
            Reboot-And-Wait $need "post-$sn"
            if ((Get-Mark $sn 'drain') -eq '1') { Wait-Services $side }
        }
    }
    Step 'failback' {
        Keep-RcPause $side
        if ((Get-Mark $sn 'drain') -ne '1') { Log 'skipped: nothing was drained'; return }
        Connect-Ex $exMate
        Resume-Side $side
    }
    Step 'soak' {
        $rebooted = (((Get-Mark $sn 'host') -eq '1') -or ((Get-Mark $sn 'vms') -ne ''))
        if (((Get-Mark $sn 'drain') -ne '1') -or (-not $rebooted)) { Log 'skipped: no failback after a reboot, so nothing to soak'; return }
        $soak = [int]$Cfg['SoakMin']
        if ($soak -gt 0) { Log "Soak $soak minute(s) with everything back home."; Start-Sleep -Seconds ($soak * 60) }
        Connect-Ex $exMate
        Wait-Until 'DAG and AG healthy' { (Test-Ex -Lenient) -and (Test-Sql) } 30
    }
    Step 'checkpoints-remove' {
        $mine = @($G.State.Checkpoints | Where-Object { $_ -like "$sn|*" })
        foreach ($c in $mine) {
            $p = $c -split '\|'
            Invoke-Command -ComputerName $h -ArgumentList $p[1], $p[2] -ScriptBlock { param($v, $s) Get-VM | Where-Object { (([string]$_.Name) -split '\.')[0] -ieq $v } | Get-VMSnapshot -Name $s -ErrorAction SilentlyContinue | Remove-VMSnapshot }
            Drop-StateItem 'Checkpoints' $c
            Log "  checkpoint removed: $($p[1])"
        }
        if ($mine.Count -gt 0) { Wait-Until 'checkpoint merges' { @(Invoke-Command -ComputerName $h -ScriptBlock { Get-VM | Where-Object { $_.Status -match 'Merg' } }).Count -eq 0 } 90 }
    }
    Step 'complete' { Log "$sn side complete." }
}

function Run-Final {
    $G.Phase = 'FINAL'
    Step 'health' {
        Connect-Ex $HomeEx
        Wait-Until 'final health check' { (Test-Ex -Lenient) -and (Test-Sql) } 30
        foreach ($n in $ExNodes) { Log "  Mounted on ${n}: $((Get-Mounted $n) -join ', ')" }
        foreach ($n in $SqlNodes) { Log "  AG primary on ${n}: $((Get-Primary $n) -join ', ')" }
    }
    Step 'veeam-on' {
        $ok = $false
        for ($t = 1; ($t -le 3) -and (-not $ok); $t++) {
            try { Show (Invoke-Veeam 'Enable'); Show (Invoke-Veeam 'List'); $ok = $true }
            catch { Log "  Veeam enable attempt $t failed: $($_.Exception.Message)"; if ($t -lt 3) { Start-Sleep -Seconds 30 } }
        }
        if (-not $ok) { Warn 'The Veeam jobs could not be re-enabled. Press Re-enable Veeam on the page.' }
    }
    Step 'alerts-on' { Set-RcPause $false @(Get-RcPausedNames); Invoke-CfAlerts $false }
    Step 'finish' {
        Start-Sleep -Seconds 120
        try {
            $c = Invoke-Check
            $G.State.Signature = $c.CritSignature
            $G.State.Pending = $c.Pending
        } catch { Warn "The final pending-update check failed: $($_.Exception.Message)" }
        $G.State.Ended = (Get-Date).ToString('s')
    }
}

function Run-Cycle {
    if (-not $Resume) {
        $old = $G.State.Status
        if (@('Running', 'Handoff', 'Hold', 'Interrupted') -contains $old) { throw "A cycle is already in progress ($old)." }
        $G.State = New-State
        $G.State.Id = (Get-Date).ToString('yyyyMMdd-HHmm')
        $G.State.Started = (Get-Date).ToString('s')
        $G.State.Phase = 'PREP'
    } else {
        if (@('Idle', 'Done') -contains $G.State.Status) { throw 'Nothing to resume.' }
        if ($G.State.Executor -and ($G.State.Executor -ine $Self)) { Log "State says $($G.State.Executor) is the executor, not $Self. Nothing to do."; return }
    }
    $G.State.Status = 'Running'
    $G.State.Executor = $Self
    Save-State
    $G.Phase = 'PREP'
    Step 'gates' { Test-Gates }
    Step 'veeam-off' {
        Show (Invoke-Veeam 'Disable')
        Show (Invoke-Veeam 'List')
        Wait-Until 'running Veeam sessions to finish' { Test-VeeamIdle } ([int]$Cfg['VeeamWait'])
    }
    Step 'alerts-off' { Set-RcPause $true @(Get-RcAllNames); Invoke-CfAlerts $true }
    foreach ($side in $Sides) {
        if (@($G.State.Done) -contains "$($side.Name):complete") { continue }
        $other = @($Sides | Where-Object { $_.Name -ne $side.Name })[0]
        $exec = $Hosts[$other.Name]
        if ($exec -ine $Self) {
            $G.State.Executor = $exec
            $G.State.Phase = $side.Name
            $G.State.Status = 'Handoff'
            Set-Msg "Handing over to $exec for the $($side.Name) phase."
            Log $G.State.Message
            return
        }
        $G.State.Phase = $side.Name
        $G.State.Status = 'Running'
        Save-State
        Run-Side $side
    }
    Run-Final
    $G.State.Status = 'Done'
    $nw = @($G.State.Warnings | Where-Object { $_ }).Count
    $un = @(Get-Unpatched)
    $G.State.Marks['unpatched'] = ($un -join ',')
    if ($un.Count -gt 0) { Set-Msg "Done with warnings: $($un -join ', ') not patched (Action1 did not finish or failed). $nw warning(s) in all, see the log. Everything is back home; the next cycle tries those machines again." }
    elseif ($nw -gt 0) { Set-Msg "Done with warnings: $nw warning(s). See the log. Everything is back home." }
    else { Set-Msg 'Cycle finished. Everything is back home and Veeam jobs are enabled.' }
    try { Send-RunReport 'Done' } catch { Log "Run report failed: $($_.Exception.Message)" }
    if ($nw -gt 0) { Add-History 'Done with warnings' } else { Add-History 'Done' }
    Log 'Cycle complete.'
}

function Run-Recover {
    $G.State.Message = 'Recovering'
    foreach ($h in $Hosts.Values) {
        $want = @($G.State.WasRunning | Where-Object { $_ } | ForEach-Object { ($_ -split '\|')[1] })
        if ($want.Count -gt 0) { Start-Guests $h @($want | Where-Object { @(Get-HostVms $h | ForEach-Object { $_.Name }) -contains $_ }) }
    }
    $connected = $false
    foreach ($n in $ExNodes) { if (-not $connected) { try { Connect-Ex $n; $connected = $true } catch { Log "  could not connect Exchange via ${n}: $($_.Exception.Message)" } } }
    if (-not $connected) { throw 'Could not open an Exchange session to any node.' }
    foreach ($side in $Sides) { Resume-Side $side }
    try { Set-RcPause $false @(Get-RcPausedNames) } catch { Log "  RollCall resume failed: $($_.Exception.Message)" }
    Invoke-CfAlerts $false
    Show (Invoke-Veeam 'Enable')
    Show (Invoke-Veeam 'List')
    $G.State.Status = 'Idle'
    $G.State.Done = @()
    $G.State.WasRunning = @()
    Set-Msg 'Recovered: guests started, services resumed and sent home, Veeam jobs enabled. Any checkpoints are still listed for removal.'
    Add-History 'Recovered'
}

function Run-RemoveCheckpoints {
    foreach ($c in @($G.State.Checkpoints | Where-Object { $_ })) {
        $p = $c -split '\|'
        $h = $Hosts[$p[0]]
        Invoke-Command -ComputerName $h -ArgumentList $p[1], $p[2] -ScriptBlock { param($v, $s) Get-VM | Where-Object { (([string]$_.Name) -split '\.')[0] -ieq $v } | Get-VMSnapshot -Name $s -ErrorAction SilentlyContinue | Remove-VMSnapshot }
        Drop-StateItem 'Checkpoints' $c
        Log "checkpoint removed: $($p[1]) on $h"
    }
}

# ---------------------------------------------------------------- main
$G.State = Load-State
try {
    switch ($Mode) {
        'Check' { Invoke-Check | Out-Null }
        'DryRun' {
            $G.Dry = $true
            Test-Gates
            Show-Plan
            Log 'Dry run passed. Nothing was changed.'
        }
        'Cycle' { Run-Cycle }
        'Recover' { Run-Recover }
        'VeeamEnable' { Show (Invoke-Veeam 'Enable'); Show (Invoke-Veeam 'List') }
        'Checkpoints' { Run-RemoveCheckpoints }
        'Health' { Invoke-Health }
        'MailTest' { Send-RunReport 'Test' }
        default { throw "Unknown mode $Mode" }
    }
} catch {
    $msg = $_.Exception.Message
    if ($Mode -ne 'Cycle' -and $Mode -ne 'Recover') {
        Log "FAILED ($Mode): $msg"
    } elseif ($msg -eq 'HOLD') {
        Log 'Holding between sides.'
    } else {
        Log "STOPPED: $msg"
        if ($msg -like 'GATES:*' -and @($G.State.Done).Count -eq 0) {
            $G.State.Status = 'Blocked'
            $G.State.Message = $msg
        } else {
            $G.State.Status = 'Failed'
            $G.State.Message = "$($G.Phase): $msg"
            Log 'Nothing was rolled back automatically. Check the state, then use Resume, or Recover to send everything home and re-enable Veeam.'
        }
        Save-State
        try { Send-RunReport ([string]$G.State.Status) } catch { Log "Run report failed: $($_.Exception.Message)" }
        Add-History $G.State.Status
    }
}
