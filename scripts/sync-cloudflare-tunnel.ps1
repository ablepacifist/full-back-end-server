# Brings the Cloudflare tunnel service up to date with C:\Users\HP\.cloudflared\config.yml, and restarts it only when
# that is needed: the config changed, or the service isn't running. Restarting the servers never needs it, because the
# tunnel only forwards to their ports, and every restart of it takes the whole public site offline for a moment.
#
# Run elevated (restart-all does that): the service runs as LocalSystem and reads its config from the system profile,
# which only an administrator can read or write. What happened is written to -ResultFile, one line at a time, for
# restart-all to show.

param([Parameter(Mandatory)][string]$ResultFile)

$ErrorActionPreference = 'Stop'
$serviceName = 'Cloudflared'
$userConfig = 'C:\Users\HP\.cloudflared\config.yml'
$systemConfig = 'C:\Windows\System32\config\systemprofile\.cloudflared\config.yml'
# Told to stop, cloudflared drains connections for its grace period (60 s in config.yml) and refuses new requests
# meanwhile, so waiting for it would keep the site down that long. After this many seconds it is ended instead.
$drainSeconds = 15
$startSeconds = 30

function Write-Result([string]$text) { Add-Content -Path $ResultFile -Value $text }

function Wait-ForStatus($service, [string]$status, [int]$seconds) {
    try {
        $service.WaitForStatus($status, [TimeSpan]::FromSeconds($seconds))
        return $true
    } catch {
        # A timeout; PowerShell wraps it, so it is not caught by its own type
        return $false
    }
}

try {
    $configChanged = $false
    if (Test-Path $userConfig) {
        $same = (Test-Path $systemConfig) -and
            ((Get-FileHash $userConfig).Hash -eq (Get-FileHash $systemConfig).Hash)
        if (-not $same) {
            New-Item -ItemType Directory -Path (Split-Path $systemConfig) -Force | Out-Null
            Copy-Item $userConfig $systemConfig -Force
            $configChanged = $true
            Write-Result 'The tunnel config changed; copied it to the LocalSystem profile'
        }
    }

    $service = Get-Service -Name $serviceName
    if (-not $configChanged -and $service.Status -eq 'Running') {
        Write-Result 'Tunnel running and its config unchanged; left alone'
        exit 0
    }

    if ($service.Status -ne 'Stopped') {
        if ($service.Status -ne 'StopPending') { Stop-Service -Name $serviceName -NoWait }
        if (-not (Wait-ForStatus $service 'Stopped' $drainSeconds)) {
            $processId = (Get-CimInstance Win32_Service -Filter "Name='$serviceName'").ProcessId
            if ($processId) { Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue }
            Write-Result "The tunnel was still draining after $drainSeconds s; ended it"
            # Windows may start it again by itself (the service restarts on failure), which is just as good
            $deadline = (Get-Date).AddSeconds($startSeconds)
            do {
                Start-Sleep -Milliseconds 500
                $service.Refresh()
            } while ($service.Status -eq 'StopPending' -and (Get-Date) -lt $deadline)
        }
    }

    $service.Refresh()
    if ($service.Status -eq 'Stopped') { Start-Service -Name $serviceName }
    if (Wait-ForStatus $service 'Running' $startSeconds) {
        Write-Result 'Tunnel restarted and running'
    } else {
        $service.Refresh()
        Write-Result "WARNING: the tunnel is $($service.Status) after $startSeconds s"
        exit 1
    }
} catch {
    Write-Result "WARNING: tunnel update failed: $($_.Exception.Message)"
    exit 1
}
