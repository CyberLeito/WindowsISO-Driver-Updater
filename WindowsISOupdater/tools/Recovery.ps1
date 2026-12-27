function Save-Recovery {
    # Record ownership before a mount can be left behind. Replace the record atomically.
    $state = [pscustomobject]@{
        RunId = $runId
        ProcessId = $PID
        StartedUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
        StageOwned = $stageCreated
        IsoPath = $OwnedIso
        DevicePath = $IsoDevice
    }
    $temp = "$RecoveryFile.tmp"
    [IO.File]::WriteAllText($temp, ($state | ConvertTo-Json), [Text.Encoding]::UTF8)
    if ([IO.File]::Exists($RecoveryFile)) {
        [IO.File]::Replace($temp,$RecoveryFile,[System.Management.Automation.Language.NullString]::Value)
    } else {
        [IO.File]::Move($temp,$RecoveryFile)
    }
}

function Get-PrivateMount {
    param([string]$Stage)
    $mount = Join-Path $Stage 'Mount'
    $expected = @((Join-Path $Stage 'Media\sources\boot.wim'),(Join-Path $Stage 'Media\sources\install.wim'))
    $mounted = @(Get-WindowsImage -Mounted | Where-Object {
        $_.Path.TrimEnd('\') -eq $mount -or $_.ImagePath -in $expected
    })
    if ($mounted.Count -gt 1 -or ($mounted.Count -eq 1 -and
        ($mounted[0].Path.TrimEnd('\') -ne $mount -or $mounted[0].ImagePath -notin $expected))) {
        throw "Unexpected WIM registration for $Stage. Leaving it in place."
    }
    return $mounted
}

function Clear-PrivateMount {
    param([string]$Stage)
    $mount = Join-Path $Stage 'Mount'
    foreach ($path in $stageParent,$Stage,$mount) {
        if ([IO.Directory]::Exists($path) -and ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Unexpected directory link at $path."
        }
    }
    $active = @(Get-CimInstance Win32_Process -Filter "Name='dism.exe' OR Name='robocopy.exe' OR Name='oscdimg.exe' OR Name='7z.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($Stage,[StringComparison]::OrdinalIgnoreCase) -ge 0 })
    if ($active.Count) { throw "A tool is still using $Stage. Restart after it finishes." }
    if ((Split-Path $Stage -Leaf) -like 'Pack-*') { return }
    $moduleDll = Join-Path (Split-Path -Parent $DismModule) 'Microsoft.Dism.PowerShell.dll'
    Assert-MicrosoftTool -Path $moduleDll
    Import-Module -Name $DismModule -Scope Local -Force -ErrorAction Stop
    if ((Get-Command Get-WindowsImage).ImplementingType.Assembly.Location -ne $moduleDll) {
        throw "Unable to load the bundled DISM recovery module at $DismModule."
    }
    $registration = Get-PrivateMount -Stage $Stage
    if ($registration) {
        Write-Status "Discarding the interrupted WIM mount at $mount"
        if ($registration.MountStatus -eq 'NeedsRemount') {
            Mount-WindowsImage -Path $mount -Remount | Out-Null
        }
        Dismount-WindowsImage -Path $mount -Discard | Out-Null
        if (Get-PrivateMount -Stage $Stage) { throw 'Windows still reports the WIM as mounted.' }
    }
}

function Clear-InterruptedRun {
    param([IO.FileInfo]$Record)
    $state = Get-Content -LiteralPath $Record.FullName -Raw | ConvertFrom-Json
    $id = $Record.Directory.Name
    if ($state.RunId -ne $id -or $state.StageOwned -isnot [bool]) { throw 'Invalid recovery record.' }
    $stage = Join-Path $stageParent "Stage-$id"
    $owner = Get-Process -Id $state.ProcessId -ErrorAction SilentlyContinue
    if ($owner -and $owner.StartTime.ToUniversalTime().ToString('o') -eq $state.StartedUtc) {
        throw 'The updater process is still running.'
    }
    if ($state.StageOwned) {
        Clear-PrivateMount -Stage $stage
    }
    if ($state.IsoPath) {
        $iso = [string]$state.IsoPath
        $source = [IO.Path]::GetFullPath($iso)
        if ($iso -ne $source -or [IO.Path]::GetExtension($iso) -ne '.iso') { throw 'Invalid ISO path in the recovery record.' }
        if ([IO.File]::Exists($iso)) {
            $disk = Get-DiskImage -ImagePath $iso
            if ($disk.Attached) {
                $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime()
                if ($boot -gt $Record.LastWriteTimeUtc -or ($state.DevicePath -and $state.DevicePath -ne $disk.DevicePath)) {
                    if ($iso.StartsWith("$stage\",[StringComparison]::OrdinalIgnoreCase)) {
                        throw 'The staged ISO is attached in another session. Eject it before retrying.'
                    }
                    Write-Status "Preserving a separately mounted source ISO $iso"
                } else {
                    Write-Status "Releasing the recorded ISO mount $iso"
                    Dismount-DiskImage -ImagePath $iso | Out-Null
                    if ((Get-DiskImage -ImagePath $iso).Attached) { throw 'The ISO is still attached.' }
                }
            }
        }
    }
    if ($state.StageOwned -and [IO.Directory]::Exists($stage)) {
        Write-Status "Removing the interrupted working copy $stage"
        Remove-PrivateStage -Stage $stage -StageParent $stageParent
    }
    [IO.File]::Delete($Record.FullName)
    Write-Status "Recovery completed for $id"
}

function Get-InterruptedRuns {
    $logRoot = Join-Path $Root 'logs'
    if (-not [IO.Directory]::Exists($logRoot)) { return }
    if ([IO.File]::GetAttributes($logRoot) -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected link in the logs folder.' }
    Get-ChildItem -LiteralPath $logRoot -Directory -Force | Where-Object {
        $_.Name -match '^\d{8}-\d{6}-[0-9a-f]{8}$' -and
        -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        [IO.File]::Exists((Join-Path $_.FullName 'Recovery.json'))
    }
}

function Test-RecoveryNeeded {
    if (Get-InterruptedRuns) { return $true }
    if ([IO.Directory]::Exists($stageParent)) {
        return [bool](Get-ChildItem -LiteralPath $stageParent -Directory -Force | Where-Object {
            $_.Name -match '^(Stage|Pack)-\d{8}-\d{6}-[0-9a-f]{8}$'
        })
    }
    return $false
}

function Invoke-Recovery {
    $runs = @(Get-InterruptedRuns)
    $failed = 0
    foreach ($run in $runs) {
        $record = Get-Item -LiteralPath (Join-Path $run.FullName 'Recovery.json')
        try {
            if ($record.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected recovery file link.' }
            Clear-InterruptedRun -Record $record
        } catch {
            $failed++
            Write-Status "Retained $($run.Name) for recovery. $($_.Exception.Message)"
        }
    }
    if ($failed) { throw "$failed interrupted run(s) still need attention." }
    if (-not [IO.Directory]::Exists($stageParent)) { return }
    $stages = @(Get-ChildItem -LiteralPath $stageParent -Directory -Force | Where-Object {
        $_.Name -match '^(Stage|Pack)-\d{8}-\d{6}-[0-9a-f]{8}$'
    })
    foreach ($orphan in $stages) {
        Write-Status "Recovering remaining work directory $($orphan.Name)"
        Clear-PrivateMount -Stage $orphan.FullName
        Remove-PrivateStage -Stage $orphan.FullName -StageParent $stageParent
    }
    if (-not $runs.Count -and -not $stages.Count) { Write-Status 'No interrupted runs found.' }
}
