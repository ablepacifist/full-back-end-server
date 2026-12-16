# Checks that every ext4 media drive is mounted in WSL and can really be read, and mounts one that is not.
# Prints one line per thing that happened; lines starting with "PROBLEM:" mean a drive does not work.
#
# watchdog.ps1 runs this as a separate process with a time limit, because a read through \\wsl.localhost can
# hang forever and would take the watchdog down with it.

# Drives are found by GPT partition type instead of a fixed PHYSICALDRIVE number, so this survives Windows
# re-enumerating disks after the machine is moved (same approach as restart-all.ps1's mount step).
$linuxDataGuid = "{0fc63daf-8483-4772-8e79-3d69d8477de4}"  # GPT "Linux filesystem data" type
$partitions = @(Get-Disk | Where-Object { -not $_.IsSystem } | ForEach-Object {
    Get-Partition -DiskNumber $_.Number -ErrorAction SilentlyContinue | Where-Object { $_.GptType -eq $linuxDataGuid }
})
if (-not $partitions) { "PROBLEM: no media drive is connected" }

foreach ($partition in $partitions) {
    $drive = "PHYSICALDRIVE$($partition.DiskNumber)"
    $mountPath = "\\wsl.localhost\Ubuntu\mnt\wsl\${drive}p$($partition.PartitionNumber)"
    if (-not (Test-Path $mountPath)) {
        Start-Process -FilePath "wsl" -ArgumentList "--mount", "\\.\$drive", "--partition", "$($partition.PartitionNumber)", "--type", "ext4" -Wait -WindowStyle Hidden -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
        if (-not (Test-Path $mountPath)) {
            "PROBLEM: $mountPath is not mounted"
            continue
        }
        "Mounted $mountPath again"
    }

    # A random song, because the same one would soon come from memory instead of the drive
    $song = "original", "compressed", "lossless" | ForEach-Object { "$mountPath\lexicon-storage\music\$_" } |
        Where-Object { Test-Path $_ } | ForEach-Object { [IO.Directory]::GetFiles($_) } | Get-Random
    if (-not $song) { continue }
    try {
        $stream = [IO.File]::OpenRead($song)
        try { [void]$stream.Read((New-Object byte[] 65536), 0, 65536) } finally { $stream.Close() }
    } catch {
        "PROBLEM: could not read ${song}: $($_.Exception.Message)"
    }
}
