function Write-Status {
    param([string]$Message)
    $line = '[{0:yyyy-MM-dd HH:mm:ss}] [+{1}] {2}' -f (Get-Date),$RunClock.Elapsed.ToString('hh\:mm\:ss'),$Message
    [IO.File]::AppendAllText($OperationLog, $line + [Environment]::NewLine, [Text.Encoding]::UTF8)
    if ($Events) { $Events.Enqueue(@{Kind='Log';Text=$line}) }
    else { Write-Host $line }
}

function Set-StepProgress {
    param([double]$Percent=-1,[string]$Description=$currentStep)
    if ($Percent -ge 0) {
        $Percent = [Math]::Min(100,$Percent)
        $script:overall = [Math]::Max($overall, $stepStart + ($stepEnd-$stepStart)*$Percent/100)
    }
    $rounded = [int][Math]::Floor($Percent)
    if ($Events -and ($rounded -ne $lastProgress -or $Description -ne $lastDescription)) {
        $Events.Enqueue(@{Kind='Progress';Overall=[int][Math]::Floor($overall);Percent=$rounded;Text=$Description})
        $script:lastProgress = $rounded
        $script:lastDescription = $Description
    }
}

function Invoke-Step {
    param([string]$StepTitle,[scriptblock]$Action,[double]$End=$overall)
    $script:stepStart = $overall
    $script:stepEnd = $End
    $script:currentStep = $StepTitle
    Set-StepProgress -Description $StepTitle
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Write-Status "Starting $StepTitle"
    try {
        & $Action
        Set-StepProgress -Percent 100
        Write-Status "Finished $StepTitle in $($clock.Elapsed.ToString('hh\:mm\:ss\.fff'))"
    } catch {
        Write-Status "Failed $StepTitle after $($clock.Elapsed.ToString('hh\:mm\:ss\.fff')): $($_.Exception.Message)"
        throw
    }
}

function Get-Sha256 {
    param([string]$Path)
    $file = [IO.FileInfo]::new($Path)
    $stream = $file.OpenRead()
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        if ($file.Length -lt 256MB) {
            return [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','')
        }
        $buffer = [byte[]]::new(4MB)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (($count = $stream.Read($buffer,0,$buffer.Length)) -gt 0) {
            $null = $hash.TransformBlock($buffer,0,$count,$buffer,0)
            Set-StepProgress -Percent (100*$stream.Position/$file.Length) -Description "$currentStep - $($file.Name)"
            if ($clock.Elapsed.TotalSeconds -ge 10) {
                Write-Status ('Hashing {0} ({1:P0})' -f $file.Name,($stream.Position / $file.Length))
                $clock.Restart()
            }
        }
        $null = $hash.TransformFinalBlock($buffer,0,0)
        return [BitConverter]::ToString($hash.Hash).Replace('-','')
    } finally {
        $stream.Dispose()
        $hash.Dispose()
    }
}

function Invoke-Tool {
    param([string]$Executable,[string[]]$Arguments,[int[]]$AllowedExitCodes = @(0),
          [long]$CopyBytes=0,[int]$CompletedDrivers=0,[int]$TotalDrivers=0)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    $start.WorkingDirectory = (Get-Location).ProviderPath
    # Quote each Windows argument and double a final backslash, including drive roots.
    $start.Arguments = ($Arguments | ForEach-Object { '"' + ($_ -replace '(\\+)$','$1$1') + '"' }) -join ' '
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $tool = [IO.Path]::GetFileName($Executable)
    if ($tool -eq '7z.exe') {
        $start.StandardOutputEncoding = [Text.Encoding]::UTF8
        $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    }
    $verb = @($Arguments | Where-Object { $_ -match '^/(Mount-Image|Unmount-Image|Add-Driver|Export-Image)$' })
    $operation = "$tool $verb".Trim()
    $command = "$Executable $($start.Arguments)"
    $native = [IO.StreamWriter]::new($NativeLog,$true,[Text.UTF8Encoding]::new($false))
    $native.AutoFlush = $true
    $native.WriteLine("[$(Get-Date -Format o)] $command")
    Write-Status "$operation - $currentStep. Full command in Native.log."
    if ($TotalDrivers) {
        $count = @($Arguments | Where-Object { $_ -like '/Driver:*' }).Count
        $action = "staging $count packages in $($currentStep -replace '^Add drivers to ','')"
    } else {
        $action = $currentStep
    }
    $process = $null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $nextReport = 10
    $lastDetail = ''
    $output = [Collections.Generic.List[string]]::new()
    $copied = 0L
    $fileSize = 0L
    $currentFile = ''
    $fileCount = 0
    try {
        $process = [Diagnostics.Process]::Start($start)
        $readers = @($process.StandardOutput,$process.StandardError)
        $tasks = @($readers[0].ReadLineAsync(),$readers[1].ReadLineAsync())
        while ($tasks[0] -or $tasks[1]) {
            $ready = @($tasks | Where-Object { $_ })
            $index = [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$ready,500)
            if ($clock.Elapsed.TotalSeconds -ge $nextReport) {
                $detail = if ($lastDetail) { " Last update: $lastDetail" } else { ' Waiting for the tool to report progress.' }
                Write-Status "Waiting for $operation to finish $action ($($clock.Elapsed.ToString('hh\:mm\:ss'))).$detail"
                $nextReport = $clock.Elapsed.TotalSeconds + 10
            }
            if ($index -lt 0) { continue }
            $channel = if ($tasks[0] -eq $ready[$index]) { 0 } else { 1 }
            $line = $tasks[$channel].GetAwaiter().GetResult()
            if ($null -eq $line) { $tasks[$channel] = $null; continue }
            $tasks[$channel] = $readers[$channel].ReadLineAsync()
            if (-not $line.Trim()) { continue }
            $native.WriteLine($line)
            if ($channel -eq 1) {
                Write-Status "$tool - $line"
                if ($TotalDrivers) { $output.Add($line) }
                continue
            }
            $output.Add($line)
            if ($CopyBytes -and $line -match '\s(\d+)\s+([A-Za-z]:\\.+)$') {
                $copied += $fileSize
                $fileSize = [long]$Matches[1]
                $currentFile = [IO.Path]::GetFileName($Matches[2].Trim())
                $fileCount++
                $lastDetail = "Copying $currentFile"
                if ($fileSize -ge 10MB -or $fileCount % 100 -eq 0) { Write-Status "$lastDetail (file $fileCount)" }
                Set-StepProgress -Percent (100*$copied/$CopyBytes) -Description $lastDetail
            } elseif ($line -match 'Installing\s+(\d+)\s+of\s+\d+\s+-\s+(.+?\.inf)\s*:\s*(.*)$') {
                $done = $CompletedDrivers + [int]$Matches[1]
                $inf = [IO.Path]::GetFileName($Matches[2])
                $lastDetail = "$inf ($done of $TotalDrivers)"
                Write-Status "$currentStep - $lastDetail - $($Matches[3])"
                if ($TotalDrivers) { Set-StepProgress -Percent (100*$done/$TotalDrivers) -Description "$currentStep - $lastDetail" }
            } elseif ($line -match '(\d+(?:\.\d+)?)\s*%') {
                $percent = [double]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture)
                if ($CopyBytes -and $currentFile) {
                    Set-StepProgress -Percent ((100*$copied+$fileSize*$percent)/$CopyBytes) -Description "Copying $currentFile"
                } elseif (-not $TotalDrivers) {
                    $lastDetail = "$percent% reported by $tool"
                    Set-StepProgress -Percent $percent
                }
            } elseif ($line -match '(?i)error|failed|retry|waiting|warning|scanning source|writing .* files|creating image|completed successfully') {
                $lastDetail = $line.Trim()
                Write-Status "$tool - $lastDetail"
            }
        }
        $process.WaitForExit()
        $native.WriteLine("Exit code $($process.ExitCode) in $($clock.Elapsed)")
        $outcome = if ($process.ExitCode -in $AllowedExitCodes) { 'completed' } else { 'failed' }
        Write-Status "$operation $outcome (exit code $($process.ExitCode)) in $($clock.Elapsed.ToString('hh\:mm\:ss\.fff'))."
        if ($TotalDrivers -and $verb -eq '/Add-Driver') {
            # Only driver additions can have a mix of successful and failed packages.
            return [pscustomobject]@{ExitCode=$process.ExitCode;Lines=$output.ToArray()}
        }
        if ($process.ExitCode -notin $AllowedExitCodes) {
            throw "$operation returned $($process.ExitCode). See $NativeLog."
        }
        return $output.ToArray()
    } finally {
        if ($process) {
            if (-not $process.HasExited) { $script:toolStillRunning = $true }
            $process.Dispose()
        }
        $native.Dispose()
    }
}

function Invoke-Dism {
    param([string[]]$Arguments,[int]$CompletedDrivers=0,[int]$TotalDrivers=0)
    $options = @('/English',"/LogPath:$DismLog","/ScratchDir:$ScratchPath")
    Invoke-Tool -Executable $DismPath -Arguments ($options + $Arguments) -CompletedDrivers $CompletedDrivers -TotalDrivers $TotalDrivers
}

function Wait-Ready {
    param([string]$Description,[scriptblock]$Probe)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $retryMs = 100
    $nextReport = 0
    do {
        $result = & $Probe
        if ($result) {
            Write-Status "$Description ready after $($clock.Elapsed.ToString('hh\:mm\:ss\.fff'))."
            return $result
        }
        if ($clock.Elapsed.TotalSeconds -ge $MountTimeoutSeconds) {
            throw "$Description was not ready after $MountTimeoutSeconds seconds."
        }
        if ($clock.Elapsed.TotalSeconds -ge $nextReport) {
            Write-Status "Waiting for $Description because Windows has not reported it ready ($([int]$clock.Elapsed.TotalSeconds)s of $($MountTimeoutSeconds)s)."
            Set-StepProgress -Description "Waiting for $Description"
            $nextReport = $clock.Elapsed.TotalSeconds + 10
        }
        # Only retry when Windows has not yet published the expected resource.
        Start-Sleep -Milliseconds $retryMs
        $retryMs = [Math]::Min(1000, $retryMs * 2)
    } while ($true)
}

function Open-IsoVolume {
    param([string]$Path)
    $disk = Get-DiskImage -ImagePath $Path
    if (-not $disk.Attached) {
        Write-Status "Waiting for Windows to attach $Path read-only and assign a drive letter."
        $script:OwnedIso = $Path
        $script:IsoDevice = $null
        Save-Recovery
        $disk = Mount-DiskImage -ImagePath $Path -Access ReadOnly -PassThru
        $script:IsoDevice = $disk.DevicePath
        Save-Recovery
    } else {
        Write-Status "Using the already attached ISO $Path."
    }
    $volume = Wait-Ready -Description 'readable ISO volume' -Probe {
        $volumes = @($disk | Get-Volume -ErrorAction SilentlyContinue | Where-Object DriveLetter)
        if ($volumes.Count -gt 1) { throw 'The ISO has multiple drive letters.' }
        if ($volumes.Count -eq 1) {
            $directory = "$($volumes[0].DriveLetter):\"
            if ([IO.Directory]::Exists($directory)) {
                return [pscustomobject]@{Root=$directory;Label=$volumes[0].FileSystemLabel}
            }
        }
    }
    if (-not [IO.File]::Exists((Join-Path $volume.Root 'sources\boot.wim'))) {
        throw 'The readable ISO lacks sources\boot.wim.'
    }
    return $volume
}

function Close-IsoVolume {
    if (-not $script:OwnedIso) { Write-Status 'No ISO mount owned by this run needs release.'; return }
    $path = $script:OwnedIso
    $disk = Get-DiskImage -ImagePath $path
    if ($disk.Attached) {
        if ($IsoDevice -and $disk.DevicePath -ne $IsoDevice) { throw 'The ISO mount changed during this run.' }
        Write-Status "Waiting for Windows to release $path."
        Dismount-DiskImage -ImagePath $path | Out-Null
        $null = Wait-Ready -Description 'ISO dismount' -Probe { -not (Get-DiskImage -ImagePath $path).Attached }
    }
    $script:OwnedIso = $null
    $script:IsoDevice = $null
    Save-Recovery
}

function Wait-WimRelease {
    $null = Wait-Ready -Description 'WIM mount directory release' -Probe {
        [IO.Directory]::GetFileSystemEntries($MountPath).Count -eq 0
    }
}

function Add-DriverFailure {
    param($Driver,[string]$ImageName,[string]$Reason,$Results)
    $Results.Skipped.Add([pscustomobject]@{Image=$ImageName;Inf=$Driver.InfPath;Reason=$Reason})
    Write-Status "WARNING $ImageName skipped $($Driver.InfPath). $Reason"
}

function Add-DriverBatch {
    param([object[]]$Drivers,[string]$ImageName,$Results,[int]$TotalDrivers)
    $arguments = @("/Image:$MountPath",'/Add-Driver') + @($Drivers | ForEach-Object { "/Driver:$($_.InfPath)" })
    $processed = $Results.Added.Count + $Results.Skipped.Count
    $response = Invoke-Dism -Arguments $arguments -CompletedDrivers $processed -TotalDrivers $TotalDrivers
    if ($response.ExitCode -in 112,740) { throw "DISM cannot service the image (exit $($response.ExitCode)). See $NativeLog." }

    # DISM may stop partway through a batch or report failures and keep going.
    $reported = @{}
    foreach ($line in $response.Lines) {
        if ($line -match 'Installing\s+(\d+)\s+of\s+\d+\s+-\s+(.+?\.inf)\s*:\s*(.*)$') {
            $index = [int]$Matches[1] - 1
            if ($index -ge 0 -and $index -lt $Drivers.Count) { $reported[$index] = $Matches[3].Trim() }
        }
    }
    $pending = @()
    for ($i = 0; $i -lt $Drivers.Count; $i++) {
        $status = $reported[$i]
        if ($status -match 'error|fail|could not|cannot|not installed|not applicable|skipped|invalid|not found|unable') {
            Add-DriverFailure -Driver $Drivers[$i] -ImageName $ImageName -Reason $status -Results $Results
        } elseif ($response.ExitCode -eq 0 -or $status -match 'successfully|already (installed|present|staged)') {
            $Results.Added.Add($Drivers[$i])
        } else { $pending += $Drivers[$i] }
    }
    if (-not $pending.Count) { return }
    if ($Drivers.Count -eq 1) {
        $detail = $response.Lines | Where-Object { $_ -match 'error|fail|cannot|could not|not found|unable' } | Select-Object -Last 1
        $reason = "DISM exit $($response.ExitCode). $detail".Trim()
        Add-DriverFailure -Driver $Drivers[0] -ImageName $ImageName -Reason $reason -Results $Results
        return
    }

    Write-Status "$ImageName retrying $($pending.Count) unresolved driver(s) after DISM exit $($response.ExitCode)."
    if ($pending.Count -lt $Drivers.Count) {
        Add-DriverBatch -Drivers $pending -ImageName $ImageName -Results $Results -TotalDrivers $TotalDrivers
    } else {
        # A failure before the first status line gives no package number. Bisect that batch only.
        $middle = [int][Math]::Floor($pending.Count / 2)
        Add-DriverBatch -Drivers $pending[0..($middle-1)] -ImageName $ImageName -Results $Results -TotalDrivers $TotalDrivers
        Add-DriverBatch -Drivers $pending[$middle..($pending.Count-1)] -ImageName $ImageName -Results $Results -TotalDrivers $TotalDrivers
    }
}

function Service-WimIndex {
    param([string]$WimFile,[int]$Index,[object[]]$Drivers,[double]$End)
    $name = "$([IO.Path]::GetFileNameWithoutExtension($WimFile))-index-$Index"
    $start = $overall
    $span = $End - $start
    $null = Invoke-Step "Mount $name" {
        Wait-WimRelease
        $script:WimPending = $true
        $null = Invoke-Dism -Arguments @('/Mount-Image',"/ImageFile:$WimFile","/Index:$Index","/MountDir:$MountPath",'/Optimize','/CheckIntegrity')
        Wait-Ready -Description "$name driver store" -Probe {
            [IO.Directory]::Exists((Join-Path $MountPath 'Windows\INF')) -and
            [IO.Directory]::Exists((Join-Path $MountPath 'Windows\System32\DriverStore\FileRepository'))
        }
    } -End ($start + 0.15*$span)
    $results = @{
        Added = [Collections.Generic.List[object]]::new()
        Skipped = [Collections.Generic.List[object]]::new()
    }
    $eligible = @(Invoke-Step "Check $name dependencies" {
        $sections = @{}
        foreach ($driver in $Drivers) {
            $reason = Get-DriverDependencyError -Driver $driver -Sections $sections
            if ($reason) {
                Add-DriverFailure -Driver $driver -ImageName $name -Reason $reason -Results $results
            } else { $driver }
        }
    } -End ($start + 0.17*$span))
    Invoke-Step "Add drivers to $name" {
        $batches = @(Get-DriverBatches -Drivers $eligible)
        $processed = $results.Skipped.Count
        $number = 0
        foreach ($batch in $batches) {
            $number++
            $amount = $batch.Drivers.Count
            $label = "$name - batch $number of $($batches.Count) - $($batch.Pass) ($amount packages)"
            Write-Status "Starting $label"
            Set-StepProgress -Percent (100*$processed/$Drivers.Count) -Description $label
            Add-DriverBatch -Drivers $batch.Drivers -ImageName $name -Results $results -TotalDrivers $Drivers.Count
            $processed = $results.Added.Count + $results.Skipped.Count
            Write-Status "$name processed $processed of $($Drivers.Count) packages."
            Set-StepProgress -Percent (100*$processed/$Drivers.Count) -Description $label
        }
    } -End ($start + 0.78*$span)
    Invoke-Step "Commit and unmount $name" {
        $null = Invoke-Dism -Arguments @('/Unmount-Image',"/MountDir:$MountPath",'/Commit','/CheckIntegrity')
        Wait-WimRelease
        $script:WimPending = $false
    } -End $End
    Write-Status "$name completed with $($results.Added.Count) packages added and $($results.Skipped.Count) skipped."
    return $results
}
