<#
.SYNOPSIS
    Generates app\data\pulse.json for PixelPerch's Pulse tab and graphical closed pill.
#>
param(
    [string]$OutputPath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'app\data\pulse.json'),
    [int]$IntervalSeconds = 30,
    [int]$UsageCacheSeconds = 180,
    [switch]$Once
)

$ErrorActionPreference = 'SilentlyContinue'

function Get-WslMemoryCapGb {
    $cfg = Join-Path $env:USERPROFILE '.wslconfig'
    if (Test-Path $cfg) {
        $m = Select-String -Path $cfg -Pattern '^\s*memory\s*=\s*(\d+)\s*GB' | Select-Object -First 1
        if ($m) { return [double]$m.Matches[0].Groups[1].Value }
    }
    return 44.0
}

function Test-HttpEndpoint($url, $timeoutMs = 1500) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Timeout = $timeoutMs
        $req.Method = 'HEAD'
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $resp.Close()
        $sw.Stop()
        return @{ Ok = ($code -ge 200 -and $code -lt 400); Ms = $sw.ElapsedMilliseconds; Code = $code }
    } catch [System.Net.WebException] {
        $sw.Stop()
        if ($_.Exception.Response) {
            $code = [int]$_.Exception.Response.StatusCode
            return @{ Ok = ($code -lt 500 -and $code -ne 404); Ms = $sw.ElapsedMilliseconds; Code = $code }
        }
        return @{ Ok = $false; Ms = $sw.ElapsedMilliseconds; Code = 0 }
    } catch {
        $sw.Stop()
        return @{ Ok = $false; Ms = 0; Code = 0 }
    }
}

function Format-ResetDelta($iso) {
    if (-not $iso) { return '' }
    try {
        $dt = [DateTimeOffset]::Parse($iso).ToLocalTime()
        $span = $dt - [DateTimeOffset]::Now
        if ($span.TotalMinutes -le 0) { return '0m' }
        if ($span.TotalHours -lt 1) { return "$([int][math]::Ceiling($span.TotalMinutes))m" }
        if ($span.TotalDays -lt 1) {
            $h = [int][math]::Floor($span.TotalHours)
            $m = $span.Minutes
            return "${h}h${m}m"
        }
        $d = [int][math]::Floor($span.TotalDays)
        $h = $span.Hours
        return "${d}j${h}h"
    } catch {
        return ''
    }
}

function Fetch-ClaudeOAuthUsage($dirName) {
    $credsPath = Join-Path (Join-Path $env:USERPROFILE $dirName) '.credentials.json'
    if (-not (Test-Path $credsPath)) { return $null }
    try {
        $creds = Get-Content $credsPath -Raw | ConvertFrom-Json
        $tok = $creds.claudeAiOauth.accessToken
        if (-not $tok) { return $null }
        $headers = @{
            'Authorization'  = "Bearer $tok"
            'anthropic-beta' = 'oauth-2025-04-20'
            'User-Agent'     = 'claude-code/2.0'
        }
        return Invoke-RestMethod -Uri 'https://api.anthropic.com/api/oauth/usage' -Headers $headers -TimeoutSec 4
    } catch {
        return $null
    }
}

function Get-ClaudeUsageCached($cachePath) {
    if (Test-Path $cachePath) {
        $age = ((Get-Date) - (Get-Item $cachePath).LastWriteTime).TotalSeconds
        if ($age -lt $UsageCacheSeconds) {
            try { return (Get-Content $cachePath -Raw | ConvertFrom-Json) } catch {}
        }
    }

    $profiles = @(
        @{ label = 'Armand'; dir = '.claude-armand' },
        @{ label = 'Devops'; dir = '.claude-devops' },
        @{ label = 'Front';  dir = '.claude-front' }
    )
    $result = @{}
    foreach ($p in $profiles) {
        $u = Fetch-ClaudeOAuthUsage $p.dir
        if ($u) {
            $fhUsed = if ($null -ne $u.five_hour.utilization) { [double]$u.five_hour.utilization } else { 0.0 }
            $sdUsed = if ($null -ne $u.seven_day.utilization) { [double]$u.seven_day.utilization } else { 0.0 }
            $fhLeft = [math]::Max(0, [math]::Round(100.0 - $fhUsed, 0))
            $sdLeft = [math]::Max(0, [math]::Round(100.0 - $sdUsed, 0))
            $effLeft = [math]::Min($fhLeft, $sdLeft)
            $resetStr = if ($sdLeft -le $fhLeft) { Format-ResetDelta $u.seven_day.resets_at } else { Format-ResetDelta $u.five_hour.resets_at }
            $result[$p.label] = @{
                eff_left = $effLeft
                fh_left  = $fhLeft
                sd_left  = $sdLeft
                reset    = $resetStr
            }
        }
    }

    if ($result.Count -gt 0) {
        $tmp = "$cachePath.tmp"
        [System.IO.File]::WriteAllText($tmp, ($result | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
        Move-Item -Path $tmp -Destination $cachePath -Force
    }
    return $result
}

function Read-T3UsageWindows($cacheFileName) {
    $p = Join-Path (Join-Path $env:USERPROFILE '.t3\caches') $cacheFileName
    if (-not (Test-Path $p)) { return $null }
    try {
        $d = Get-Content $p -Raw | ConvertFrom-Json
        return $d.usageLimits.windows
    } catch {
        return $null
    }
}

function Build-PulseReport {
    $alerts = @()
    $worst = 'ok'
    $bumpWorst = {
        param($lvl, [ref]$cur)
        if ($lvl -eq 'crit') { $cur.Value = 'crit' }
        elseif ($lvl -eq 'warn' -and $cur.Value -eq 'ok') { $cur.Value = 'warn' }
    }

    $claudeColors = @{
        'Armand' = '#eb4325'
        'Front'  = '#3eeb25'
        'Devops' = '#7c3aed'
    }
    $claudeShort = @{
        'Armand' = 'DIR'
        'Front'  = 'FRO'
        'Devops' = 'DVP'
    }

    $cachePath = Join-Path (Split-Path $OutputPath -Parent) 'claude-usage-cache.json'
    $claudeData = Get-ClaudeUsageCached $cachePath

    $aiMetrics = @()
    $pills = @()

    # 1. Claude accounts (avec tes couleurs exactes)
    foreach ($name in @('Front', 'Armand', 'Devops')) {
        $col = $claudeColors[$name]
        $short = $claudeShort[$name]
        $entry = $claudeData.$name
        if ($null -eq $entry -and $claudeData -is [hashtable]) { $entry = $claudeData[$name] }
        if ($entry) {
            $eff = [double]$entry.eff_left
            $fh = [double]$entry.fh_left
            $sd = [double]$entry.sd_left
            $rst = [string]$entry.reset

            $lvl = if ($eff -le 5) { 'crit' } elseif ($eff -le 20) { 'warn' } else { 'ok' }
            $val = if ($eff -le 0 -and $rst) {
                "0% ($rst)"
            } elseif ($fh -lt $sd -and $rst) {
                "$([int]$fh)% ($rst)"
            } else {
                "5h:$([int]$fh)% S:$([int]$sd)%"
            }
            $aiMetrics += @{ label = $name; value = $val; percent = $eff; level = $lvl; color = $col }
            $pills += @{ label = $short; value = "$([int]$eff)%"; percent = $eff; color = $col; level = $lvl }
        } else {
            $aiMetrics += @{ label = $name; value = 'Auth KO'; percent = $null; level = 'warn'; color = $col }
            $pills += @{ label = $short; value = '?'; percent = $null; color = $col; level = 'warn' }
            & $bumpWorst 'warn' ([ref]$worst)
        }
    }

    # 2. Antigravity & Grok Build (depuis les caches T3)
    $agyWin = Read-T3UsageWindows 'antigravity.json'
    if ($agyWin) {
        $g5 = $agyWin | Where-Object { $_.id -eq 'gemini-5h' } | Select-Object -First 1
        $gw = $agyWin | Where-Object { $_.id -eq 'gemini-weekly' } | Select-Object -First 1
        $l5 = if ($g5) { [math]::Max(0, [math]::Round(100 - [double]$g5.usedPercent, 0)) } else { 100 }
        $lw = if ($gw) { [math]::Max(0, [math]::Round(100 - [double]$gw.usedPercent, 0)) } else { 100 }
        $agyLeft = [math]::Min($l5, $lw)
        $agyRst = if ($lw -le $l5 -and $gw.resetsAt) { Format-ResetDelta $gw.resetsAt } elseif ($g5.resetsAt) { Format-ResetDelta $g5.resetsAt } else { '' }
        $agyLvl = if ($agyLeft -le 5) { 'crit' } elseif ($agyLeft -le 20) { 'warn' } else { 'ok' }
        $agyVal = if ($agyRst) { "${agyLeft}% ($agyRst)" } else { "${agyLeft}%" }
        $aiMetrics += @{ label = 'Antigravity'; value = $agyVal; percent = [double]$agyLeft; level = $agyLvl; color = '#38BDF8' }
        $pills += @{ label = 'AGY'; value = "${agyLeft}%"; percent = [double]$agyLeft; color = '#38BDF8'; level = $agyLvl }
    }

    $curWin = Read-T3UsageWindows 'cursor.json'
    if ($curWin) {
        $autoW = $curWin | Where-Object { $_.id -eq 'autoPercentUsed' } | Select-Object -First 1
        $apiW = $curWin | Where-Object { $_.id -eq 'apiPercentUsed' } | Select-Object -First 1
        $grokLeft = if ($autoW) { [math]::Max(0, [math]::Round(100 - [double]$autoW.usedPercent, 0)) } else { 0 }
        $otherLeft = if ($apiW) { [math]::Max(0, [math]::Round(100 - [double]$apiW.usedPercent, 0)) } else { 0 }
        $grokLvl = if ($grokLeft -le 5) { 'crit' } elseif ($grokLeft -le 20) { 'warn' } else { 'ok' }
        $aiMetrics += @{ label = 'Grok Build'; value = "${grokLeft}% (3p:${otherLeft}%)"; percent = [double]$grokLeft; level = $grokLvl; color = '#F59E0B' }
        $pills += @{ label = 'Grok'; value = "${grokLeft}%"; percent = [double]$grokLeft; color = '#F59E0B'; level = $grokLvl }
    }

    # 3. T3 Code & WSL
    $t3 = Test-HttpEndpoint 'http://127.0.0.1:3780/' 1500
    $t3Val = if ($t3.Ok) { "OK ($($t3.Ms)ms)" } else { 'DOWN' }
    $t3Lvl = if ($t3.Ok) { 'ok' } else { 'crit' }
    if (-not $t3.Ok) {
        & $bumpWorst 'crit' ([ref]$worst)
        $alerts += @{
            id     = 't3-local-down'
            level  = 'crit'
            title  = 'T3 Code WSL inaccessible'
            detail = 'http://127.0.0.1:3780/ ne répond pas'
        }
    }

    $svcState = (wsl.exe -e systemctl --user is-active t3code.service 2>$null | Out-String).Trim()
    if (-not $svcState) { $svcState = 'inconnu' }
    $svcLvl = if ($svcState -eq 'active') { 'ok' } elseif ($svcState -eq 'inconnu') { 'warn' } else { 'crit' }
    if ($svcLvl -ne 'ok') { & $bumpWorst $svcLvl ([ref]$worst) }

    $relay = Test-HttpEndpoint 'https://prod-b217fdfb699446f7.t3coderelay.com/.well-known/t3/environment' 2000
    $relayVal = if ($relay.Ok) { "OK ($($relay.Ms)ms)" } elseif ($relay.Code -gt 0) { "HTTP $($relay.Code)" } else { 'Off' }
    $relayLvl = if ($relay.Ok) { 'ok' } else { 'warn' }
    if ($relayLvl -ne 'ok') { & $bumpWorst $relayLvl ([ref]$worst) }

    $t3Metrics = @(
        @{ label = 'Local :3780'; value = $t3Val; percent = $null; level = $t3Lvl; color = $null },
        @{ label = 't3code.svc'; value = $svcState; percent = $null; level = $svcLvl; color = $null },
        @{ label = 'T3 Relay'; value = $relayVal; percent = $null; level = $relayLvl; color = $null }
    )

    # 4. PC & WSL2
    $pcMetrics = @()
    $ramPct = 0
    $os = Get-CimInstance Win32_OperatingSystem
    if ($os) {
        $totalGb = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
        $freeGb = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
        $usedGb = [math]::Round($totalGb - $freeGb, 1)
        $ramPct = [math]::Round(($usedGb / [math]::Max(1, $totalGb)) * 100, 0)
        $ramLvl = if ($ramPct -ge 95) { 'crit' } elseif ($ramPct -ge 85) { 'warn' } else { 'ok' }
        if ($ramLvl -ne 'ok') { & $bumpWorst $ramLvl ([ref]$worst) }
        $pcMetrics += @{ label = 'RAM PC'; value = "$usedGb / $totalGb Go"; percent = [double]$ramPct; level = $ramLvl; color = $null }
    }

    $wslCap = Get-WslMemoryCapGb
    $wslGbInt = 0
    $wslPct = 0
    $wslLvl = 'ok'
    $vmmem = Get-Process -Name 'vmmemWSL' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($vmmem) {
        $wslGb = [math]::Round($vmmem.WorkingSet64 / 1GB, 1)
        $wslGbInt = [math]::Round($wslGb, 0)
        $wslPct = [math]::Min(100, [math]::Round(($wslGb / $wslCap) * 100, 0))
        $wslLvl = if ($wslPct -ge 93) { 'crit' } elseif ($wslPct -ge 82) { 'warn' } else { 'ok' }
        if ($wslLvl -ne 'ok') {
            & $bumpWorst $wslLvl ([ref]$worst)
            $alerts += @{
                id     = 'wsl-ram-high'
                level  = $wslLvl
                title  = "WSL RAM élevée ($wslPct%)"
                detail = "$wslGb / $wslCap Go (vmmemWSL)"
            }
        }
        $pcMetrics += @{ label = 'vmmemWSL'; value = "$wslGb / $wslCap Go"; percent = [double]$wslPct; level = $wslLvl; color = $null }
    } else {
        $pcMetrics += @{ label = 'vmmemWSL'; value = 'Arrêté'; percent = 0.0; level = 'ok'; color = $null }
    }

    foreach ($drv in @('C', 'E')) {
        $d = Get-PSDrive -Name $drv -PSProvider FileSystem -ErrorAction SilentlyContinue
        if ($d) {
            $used = $d.Used
            $free = $d.Free
            $tot = $used + $free
            if ($tot -gt 0) {
                $pct = [math]::Round(($used / $tot) * 100, 0)
                $freeGo = [math]::Round($free / 1GB, 0)
                $dLvl = if ($freeGo -lt 15) { 'crit' } elseif ($pct -ge 88) { 'warn' } else { 'ok' }
                if ($dLvl -ne 'ok') { & $bumpWorst $dLvl ([ref]$worst) }
                $pcMetrics += @{ label = "Disque ${drv}:"; value = "$freeGo Go libres"; percent = [double]$pct; level = $dLvl; color = $null }
            }
        }
    }

    $pills += @{ label = 'WSL'; value = "${wslGbInt}G"; percent = [double]$wslPct; color = $null; level = $wslLvl }
    $pills += @{ label = 'T3'; value = $(if ($t3.Ok) { '✓' } else { '✕' }); percent = $null; color = $null; level = $t3Lvl }

    $t3Exe = Join-Path $env:LOCALAPPDATA 'Programs\t3code\T3 Code (Nightly).exe'
    $t3Target = if (Test-Path $t3Exe) { $t3Exe } else { 'http://127.0.0.1:3780/' }
    $actions = @(
        @{ label = 'Ouvrir T3'; kind = 'open_url'; target = $t3Target; level = $t3Lvl },
        @{ label = 'Restart T3 WSL'; kind = 'run_command'; target = 'wsl.exe -e systemctl --user restart t3code.service'; level = $svcLvl },
        @{ label = 'claude-armand'; kind = 'copy'; target = 'claude-armand'; level = 'ok' },
        @{ label = 'claude-devops'; kind = 'copy'; target = 'claude-devops'; level = 'ok' },
        @{ label = 'claude-front'; kind = 'copy'; target = 'claude-front'; level = 'ok' }
    )

    return @{
        status      = $worst
        summary     = (Get-Date -Format 'HH:mm:ss')
        hide_clock  = $false
        strip_pills = $pills
        updated_at  = (Get-Date).ToString('o')
        sections    = @(
            @{ title = 'Quotas IA (restant)'; metrics = $aiMetrics },
            @{ title = 'T3 Code & WSL'; metrics = $t3Metrics },
            @{ title = 'PC & WSL2'; metrics = $pcMetrics }
        )
        actions     = $actions
        alerts      = $alerts
    }
}

$outDir = Split-Path $OutputPath -Parent
if (-not (Test-Path $outDir)) {
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
}

do {
    $report = Build-PulseReport
    $json = $report | ConvertTo-Json -Depth 6
    $tmp = "$OutputPath.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -Path $tmp -Destination $OutputPath -Force
    if ($Once) { break }
    Start-Sleep -Seconds $IntervalSeconds
} while ($true)
