# Watchdog: monitors Lexicon services and auto-restarts if any go down
# Usage: Start in background via restart-all.ps1 or manually:
#   Start-Process powershell -ArgumentList "-ExecutionPolicy Bypass -File watchdog.ps1" -WindowStyle Hidden

$BASE_DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
$logsDir = Join-Path $BASE_DIR "logs"
$logFile = Join-Path $logsDir "watchdog.log"
$checkInterval = 30  # seconds between checks

# Destination registry (the ONE place ports/hosts come from) - see scripts/env.ps1.
. (Join-Path $BASE_DIR "scripts\env.ps1")
$env:MASTER_ENV_FILE = Join-Path $BASE_DIR ".env"

function Write-Log($msg) {
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    "$ts  $msg" | Out-File -Append -FilePath $logFile
}

function Test-Port($port) {
    return [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
}

# For ports WSL forwards to Windows (MySQL and the Mumble server): a connection test, since they may not
# show up in Get-NetTCPConnection.
function Test-TcpPort([int]$port, [string]$address = "127.0.0.1") {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect($address, $port, $null, $null)
        return ($ar.AsyncWaitHandle.WaitOne(500) -and $c.Connected)
    } catch { return $false } finally { $c.Close() }
}

# restart-all.ps1 keeps this file while it works. Everything is down then on purpose, and "repairing" it would start
# a second restart on top of the first. An older file is left over from a restart that was cut off.
$restartMarker = Join-Path $logsDir "restart-in-progress"
function Test-RestartInProgress {
    $marker = Get-Item $restartMarker -ErrorAction SilentlyContinue
    return [bool]($marker -and $marker.LastWriteTime -gt (Get-Date).AddMinutes(-10))
}

# Runs a program and returns its output lines, or $null when it is not done in time.
function Invoke-WithTimeLimit([string]$program, [string]$arguments, [int]$seconds) {
    $start = New-Object System.Diagnostics.ProcessStartInfo $program, $arguments
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $process = [System.Diagnostics.Process]::Start($start)
    $output = $process.StandardOutput.ReadToEndAsync()
    if (-not $output.Wait($seconds * 1000)) {
        try { $process.Kill() } catch {}
        return $null
    }
    return ,@($output.Result -split "\r?\n" | Where-Object { $_ })
}

# What is wrong with a web address, or nothing when it answers.
function Get-WebProblem([string]$url) {
    try {
        [void](Invoke-WebRequest $url -UseBasicParsing -TimeoutSec 15)
    } catch {
        return "$url - $($_.Exception.Message)"
    }
}

# A server can be listening and still not work, so these checks really use it. One slow answer is not an outage:
# something is only done about it after $maxFailures failures in a row.
$maxFailures = 3
$failures = @{}
function Test-StillFailing([string]$name, $problem) {
    if (-not $problem) {
        if ($failures[$name]) { Write-Log "$name works again after $($failures[$name]) failed checks" }
        $failures[$name] = 0
        return $false
    }
    $failures[$name]++
    if ($failures[$name] -le $maxFailures) { Write-Log "WARNING: $name failed check $($failures[$name]): $problem" }
    return $failures[$name] -ge $maxFailures
}

# When a restart does not help, the next one must wait, or the machine would do nothing but restart.
$lastRepair = Join-Path $logsDir "last-health-repair"
function Test-RepairAllowed {
    $last = Get-Item $lastRepair -ErrorAction SilentlyContinue
    if ($last -and $last.LastWriteTime -gt (Get-Date).AddMinutes(-30)) { return $false }
    Set-Content $lastRepair (Get-Date)
    return $true
}

New-Item -ItemType Directory -Path $logsDir -Force | Out-Null

# ----- Only ever one watchdog -----
# Two watchdogs means two concurrent restart-all runs: one stops a service while the other
# starts it, and whichever finishes last decides the outcome. That is how the Cloudflare
# tunnel ended up Stopped on 2026-11-19 while every log line said the restart had succeeded,
# and how a deploy running over that tunnel got cut off at an arbitrary point.
#
# They accumulated because a triggered restart hands off to restart-all *in-process*:
# restart-all kills every OTHER watchdog, never its own caller, then starts a fresh one, so
# each trigger left one more behind. This mutex stops copies from coexisting; exiting after
# the handoff (below) stops them from being created at all.
$watchdogMutex = New-Object System.Threading.Mutex($false, 'Global\LexiconWatchdog')
$haveLock = $false
try {
    $haveLock = $watchdogMutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    # The previous watchdog was force-killed rather than exiting - which is the normal path,
    # since restart-all stops the old one before starting this replacement. An abandoned
    # mutex is handed to the next waiter, so this means acquired, not failed. Without this
    # catch the exception would end the script and leave nothing watching at all.
    $haveLock = $true
}
if (-not $haveLock) {
    Write-Log "Another watchdog is already running - exiting (PID $PID)."
    exit 0
}
Write-Log "Watchdog started. Checking every ${checkInterval}s. (PID $PID)"

try {

while ($true) {
    Start-Sleep -Seconds $checkInterval
    if (Test-RestartInProgress) { continue }

    # Re-read the registry each loop so an edit to .env takes effect on the
    # watchdog's own next check without needing a restart of the watchdog itself.
    $cfg = Get-RegistryConfig -BaseDir $BASE_DIR

    $needsRestart = $false

    # Check WSL is alive (Java needs it for UNC path resolution)
    $wslAnswer = Invoke-WithTimeLimit "wsl.exe" "-d Ubuntu -e echo OK" 30
    if ($wslAnswer -notcontains "OK" -and -not (Test-RestartInProgress)) {
        Write-Log "ALERT: WSL Ubuntu not running - restarting"
        wsl --shutdown 2>$null
        Start-Sleep 2
        Start-Process wsl -ArgumentList "-d","Ubuntu","--","sleep","infinity" -WindowStyle Hidden
        Start-Sleep -Seconds 3
        Write-Log "WSL Ubuntu restarted"
    }

    # Check the media drives (their mounts are lost when WSL restarts)
    $driveCheck = Join-Path $BASE_DIR "scripts\check-media-drives.ps1"
    $driveResult = Invoke-WithTimeLimit "powershell.exe" "-NoProfile -ExecutionPolicy Bypass -File `"$driveCheck`"" 60
    if ($null -eq $driveResult) { $driveResult = @("PROBLEM: no answer within 60 seconds") }
    $driveResult -notmatch "^PROBLEM:" | ForEach-Object { Write-Log $_ }

    # Check that the things people use really work
    $broken = @()
    if (Test-StillFailing "Media drives" ($driveResult -match "^PROBLEM:" -join "; ")) { $broken += "Media drives" }
    if (Test-StillFailing "LexiconServer" (Get-WebProblem "http://127.0.0.1:$($cfg.LEXICON_PORT)/api/health")) { $broken += "LexiconServer" }
    if (Test-StillFailing "Website" (Get-WebProblem "http://127.0.0.1:$($cfg.FRONTEND_PORT)/")) { $broken += "Website" }
    $publicProblem = @(Get-WebProblem "$($cfg.PUBLIC_FRONTEND_URL)/"; Get-WebProblem "$($cfg.PUBLIC_LEXICON_URL)/api/health") -join "; "
    $publicBroken = Test-StillFailing "Public site" $publicProblem

    if ($broken -and -not (Test-RestartInProgress) -and (Test-RepairAllowed)) {
        Write-Log "ALERT: $($broken -join ', ') not working - triggering full restart"
        $needsRestart = $true
    } elseif ($publicBroken -and -not $broken -and (Test-TcpPort 443 "1.1.1.1") -and (Test-RepairAllowed)) {
        # Everything works on this machine and the internet is up, so it is the tunnel
        Write-Log "ALERT: the site works here but not from the internet - restarting the Cloudflare tunnel"
        Restart-Service -Name "Cloudflared" -ErrorAction SilentlyContinue
    }

    # Check Cloudflare Tunnel (Windows Service)
    $cfService = Get-Service -Name "Cloudflared" -ErrorAction SilentlyContinue
    if ($cfService -and $cfService.Status -ne 'Running') {
        Write-Log "ALERT: Cloudflared service is $($cfService.Status) - restarting service"
        Start-Process sc.exe -ArgumentList "start","Cloudflared" -Wait -WindowStyle Hidden -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 5
        $cfService = Get-Service -Name "Cloudflared" -ErrorAction SilentlyContinue
        if ($cfService.Status -eq 'Running') {
            Write-Log "Cloudflared service restarted successfully"
        } else {
            Write-Log "WARNING: Cloudflared still not running after restart attempt"
        }
    }

    # Check critical ports
    $services = @(
        @{ Name = "HSQLDB";        Port = [int]$cfg.DB_PORT },
        @{ Name = "AlchemyServer"; Port = [int]$cfg.ALCHEMY_PORT },
        @{ Name = "LexiconServer"; Port = [int]$cfg.LEXICON_PORT },
        @{ Name = "PokemonServer"; Port = [int]$cfg.POKEMON_PORT },
        @{ Name = "Frontend";      Port = [int]$cfg.FRONTEND_PORT }
    )

    foreach ($svc in $services) {
        if (-not (Test-Port $svc.Port)) {
            Write-Log "ALERT: $($svc.Name) not listening on port $($svc.Port) - triggering full restart"
            $needsRestart = $true
        }
    }

    # Check Lexi (voice daemon).
    # Restarted on its own rather than added to the port list above: those trigger a full
    # restart-all, and taking the website, media server and tunnels down because a voice
    # daemon died would be a far worse outage than the one being fixed.
    $lexiPython = Join-Path $BASE_DIR "Lexi\.venv\Scripts\python.exe"
    if ((Test-Path $lexiPython) -and -not (Test-Port $cfg.LEXI_PORT)) {
        Write-Log "ALERT: Lexi not listening on port $($cfg.LEXI_PORT) - restarting it"
        $lexiDir = Join-Path $BASE_DIR "Lexi"
        $lexiLog = Join-Path $logsDir "lexi.log"
        Start-Process -FilePath "cmd.exe" `
            -ArgumentList "/c `"cd /d $lexiDir && `"$lexiPython`" -m lexi.server --stt --host $($cfg.LEXI_HOST) --port $($cfg.LEXI_PORT) >> `"$lexiLog`" 2>&1`"" `
            -WindowStyle Hidden -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 10
        if (Test-Port $cfg.LEXI_PORT) {
            Write-Log "Lexi restarted"
        } else {
            Write-Log "WARNING: Lexi still not listening after restart attempt (see logs\lexi.log)"
        }
    }

    # Check the voice bridge (only once BRIDGE_ENABLED=true). Restarted on its own for the same reason as Lexi:
    # a dead voice bridge must not take the website and media server down with a full restart. It is only started
    # while its MySQL and Mumble server (in WSL) answer, otherwise it would crash-loop.
    if ($cfg.BRIDGE_ENABLED -eq "true") {
        $bridgeDir = Join-Path $BASE_DIR "myMumble\mumble-bridge"
        if ((Test-Path (Join-Path $bridgeDir "src\index.js")) -and -not (Test-Port ([int]$cfg.BRIDGE_PORT))) {
            if ((Test-TcpPort ([int]$cfg.MYSQL_PORT)) -and (Test-TcpPort ([int]$cfg.MUMBLE_PORT))) {
                Write-Log "ALERT: voice bridge not listening on port $($cfg.BRIDGE_PORT) - restarting it"
                $bridgeLog = Join-Path $logsDir "bridge.log"
                Start-Process -FilePath "cmd.exe" `
                    -ArgumentList "/c `"cd /d $bridgeDir && node src\index.js >> `"$bridgeLog`" 2>&1`"" `
                    -WindowStyle Hidden -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 10
                if (Test-Port ([int]$cfg.BRIDGE_PORT)) {
                    Write-Log "Voice bridge restarted"
                } else {
                    Write-Log "WARNING: voice bridge still not listening after restart attempt (see logsridge.log)"
                }
            } else {
                Write-Log "WARNING: voice bridge is down and MySQL or the Mumble server in WSL is not answering - not starting it"
            }
        }
    }

    if ($needsRestart -and -not (Test-RestartInProgress)) {
        Write-Log "Running restart-all.ps1 ..."
        try {
            & "$BASE_DIR\restart-all.ps1" 2>&1 | Out-File -Append -FilePath $logFile
            Write-Log "restart-all.ps1 completed"
        } catch {
            Write-Log "ERROR running restart-all.ps1: $_"
        }
        # Exactly one watchdog must come out of this, and the lock is what decides which.
        #
        # restart-all starts a fresh watchdog as its last step, so simply carrying on here is
        # what produced a second one on every trigger. Simply exiting is wrong too: the
        # replacement starts while this process still holds the lock, so it would exit on
        # startup and leave nothing watching at all.
        #
        # So: drop the lock, give the replacement a moment to claim it, then try to reclaim
        # it. Whoever ends up holding it is the watchdog. If the replacement took it, this
        # process stands down; if it never started - script missing, Start-Process failed -
        # this one reclaims the lock and stays on duty instead of leaving the machine blind.
        try { $watchdogMutex.ReleaseMutex() } catch {}
        $watchdogMutex.Dispose()
        $watchdogMutex = $null
        Start-Sleep -Seconds 15

        $reclaim = New-Object System.Threading.Mutex($false, 'Global\LexiconWatchdog')
        $reclaimed = $false
        try {
            $reclaimed = $reclaim.WaitOne(0)
        } catch [System.Threading.AbandonedMutexException] {
            $reclaimed = $true
        }
        if ($reclaimed) {
            Write-Log "No replacement watchdog took over; staying on duty (PID $PID)."
            $watchdogMutex = $reclaim
            Start-Sleep -Seconds 60
        } else {
            $reclaim.Dispose()
            Write-Log "Replacement watchdog has taken over; exiting (PID $PID)."
            exit 0
        }
    }
}

} finally {
    # Reached on Ctrl-C or an unhandled error. A crashed watchdog must not leave the mutex
    # held, or restart-all's replacement would exit at once and nothing would be watching.
    if ($watchdogMutex) {
        try { $watchdogMutex.ReleaseMutex() } catch {}
        $watchdogMutex.Dispose()
    }
}
