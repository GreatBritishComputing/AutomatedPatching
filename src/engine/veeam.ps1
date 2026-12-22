$ErrorActionPreference = 'Stop'
$PSStyle.OutputRendering = 'PlainText'
$dir = 'C:\ProgramData\GBC_Orch'
$file = Join-Path $dir 'veeam-disabled.json'
function Say($t) { Write-Output "OUT|$t" }
try {
    Import-Module Veeam.Backup.PowerShell -DisableNameChecking -WarningAction SilentlyContinue
    try { $null = @(Get-VBRJob -WarningAction SilentlyContinue) }
    catch {
        $err = $_.Exception.Message
        $ok = $false
        $fq = [System.Net.Dns]::GetHostEntry([System.Net.Dns]::GetHostName()).HostName
        foreach ($t in @($fq, 'localhost')) {
            try { Connect-VBRServer -Server $t -ErrorAction Stop; $ok = $true; break } catch { $err = $_.Exception.Message }
        }
        if (-not $ok) { throw "Cannot connect to the Veeam service: $err" }
    }
    $all = @()
    foreach ($j in @(Get-VBRJob -WarningAction SilentlyContinue | Where-Object { [string]$_.JobType -notmatch 'Sync|EpAgent|Copy|Tape|Catalog' })) {
        $en = $j.IsScheduleEnabled
        if (($null -eq $en) -and $j.Info) { $en = $j.Info.IsScheduleEnabled }
        $all += [pscustomobject]@{ Kind='Job'; Name=[string]$j.Name; Id=[string]$j.Id; Type=[string]$j.JobType; Enabled=$en; State=$j.LastState; Obj=$j }
    }
    if (Get-Command Get-VBRComputerBackupJob -ErrorAction SilentlyContinue) {
        foreach ($j in @(Get-VBRComputerBackupJob)) {
            $all += [pscustomobject]@{ Kind='Agent'; Name=[string]$j.Name; Id=[string]$j.Id; Type='Agent'; Enabled=$j.JobEnabled; State=$j.LastState; Obj=$j }
        }
    }
    switch ($Mode) {
        'List' {
            foreach ($m in $all) {
                $en = 'UNKNOWN'
                if ($null -ne $m.Enabled) { $en = [string][bool]$m.Enabled }
                Say "$($m.Kind): $($m.Name) [$($m.Type)] enabled=$en"
            }
            if (Test-Path $file) {
                foreach ($x in @(Get-Content $file -Raw | ConvertFrom-Json)) { if ($x) { Say "disabled by the orchestration, not yet re-enabled: $($x.Kind) $($x.Name)" } }
            }
        }
        'Busy' {
            $states = @('Working','Starting','Stopping','Pausing','Resuming','Postprocessing','WaitingRepository','Pending')
            foreach ($m in $all) {
                if (($null -ne $m.State) -and ($states -contains [string]$m.State)) { Say "$($m.Name) is $($m.State)" }
            }
            if (@($all | Where-Object { $null -eq $_.State }).Count -gt 0) {
                $ids = @($all | ForEach-Object { $_.Id })
                $cut = (Get-Date).AddDays(-3)
                foreach ($s in @(Get-VBRBackupSession | Where-Object { ($_.CreationTime -gt $cut) -and ($states -contains [string]$_.State) })) {
                    if ($ids -contains [string]$s.JobId) { Say "$($s.JobName) is $($s.State)" }
                }
            }
        }
        'Disable' {
            $unk = @($all | Where-Object { $null -eq $_.Enabled })
            if ($unk.Count -gt 0) { throw "Cannot read the enabled state of: $(($unk | ForEach-Object { $_.Name }) -join ', ')" }
            $rec = @()
            if (Test-Path $file) {
                foreach ($x in @(Get-Content $file -Raw | ConvertFrom-Json)) { if ($x) { $rec += [pscustomobject]@{ Kind=[string]$x.Kind; Name=[string]$x.Name } } }
            }
            $todo = @($all | Where-Object { $_.Enabled })
            foreach ($m in $todo) {
                if (@($rec | Where-Object { ($_.Kind -eq $m.Kind) -and ($_.Name -eq $m.Name) }).Count -eq 0) { $rec += [pscustomobject]@{ Kind=$m.Kind; Name=$m.Name } }
            }
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
            ConvertTo-Json -InputObject @($rec) | Set-Content -Path $file -Encoding utf8
            foreach ($m in $todo) {
                if ($m.Kind -eq 'Agent') { Disable-VBRComputerBackupJob -Job $m.Obj | Out-Null } else { Disable-VBRJob -Job $m.Obj | Out-Null }
                Say "Disabled $($m.Kind): $($m.Name)"
            }
            if ($todo.Count -eq 0) { Say 'No enabled jobs found to disable.' }
        }
        'Enable' {
            if (-not (Test-Path $file)) { Say 'Nothing to re-enable: no jobs were disabled by this orchestration.' }
            else {
                $bad = 0
                foreach ($x in @(Get-Content $file -Raw | ConvertFrom-Json)) {
                    if (-not $x) { continue }
                    $m = @($all | Where-Object { ($_.Kind -eq $x.Kind) -and ($_.Name -eq $x.Name) })
                    if ($m.Count -ne 1) { Say "WARNING could not find $($x.Kind) $($x.Name)"; $bad++; continue }
                    if ($x.Kind -eq 'Agent') { Enable-VBRComputerBackupJob -Job $m[0].Obj | Out-Null } else { Enable-VBRJob -Job $m[0].Obj | Out-Null }
                    Say "Enabled $($x.Kind): $($x.Name)"
                }
                if ($bad -eq 0) { Remove-Item $file -Force } else { Say "State file kept: $bad job(s) were not enabled" }
            }
        }
        default { throw "Unknown Veeam mode $Mode" }
    }
} catch {
    Write-Output ("ERR|" + ($_.Exception.Message -replace '\s+', ' '))
    exit 1
}
