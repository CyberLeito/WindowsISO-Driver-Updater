function Test-SetupStorageDriver {
    param([string]$Class,[string]$Name)
    # Intel's Ethernet FCoE miniport also declares SCSIAdapter.
    if ($Name -eq 'ifm63x64.inf' -or $Name -match 'FCoE') { return $false }
    if ($Class -in 'SCSIAdapter','HDC','Storage','SDHost','DiskDrive','StorageVolume') { return $true }
    # AMD RAID and Intel VMD include components registered under System.
    return ($Class -eq 'System' -and $Name -in 'rcbottom.inf','rcraid.inf','rccfg.inf','iaNullVMD.inf')
}

function Get-ApprovedDrivers {
    param([switch]$VerifyFiles)
    $manifest = Join-Path $driverRoot 'drivers\manifests'
    $planFile = Join-Path $manifest 'Driver-Plan.csv'
    if ($VerifyFiles -and (Get-Sha256 $planFile) -ne 'C8A531186A6185296296B8F9CF65098993518FD4C097886C3889C907CCBEB9C4') {
        throw 'The driver selection differs from the reviewed plan. Restore Driver-Plan.csv before servicing.'
    }
    $drivers = @(Import-Csv -LiteralPath $planFile)
    if ($VerifyFiles) { Assert-DriverFiles -Drivers $drivers -Manifest $manifest -Bundled }
    $importFolder = Join-Path $driverRoot 'drivers\Imported'
    if ([IO.Directory]::Exists($importFolder)) {
        foreach ($folder in Get-ChildItem -LiteralPath $importFolder -Directory) {
            $extra = @(Import-Csv -LiteralPath (Join-Path $folder.FullName 'Driver-Plan.csv'))
            if ($VerifyFiles) { Assert-DriverFiles -Drivers $extra -Manifest $folder.FullName }
            $drivers += $extra
        }
    }
    $models = @{}
    foreach ($row in Import-Csv -LiteralPath "$PSScriptRoot\DriverModels.csv") { $models[$row.Id] = $row.Model }
    foreach ($driver in $drivers) {
        if ($driver.Target -notin 'BootOnly','BootAndInstall') { continue }
        if (-not (Test-SetupStorageDriver -Class $driver.Class -Name ([IO.Path]::GetFileName($driver.InfPath)))) { continue }
        $family = Get-DriverFamily -Driver $driver -Model $models[$driver.Id]
        $driver | Add-Member -NotePropertyName Family -NotePropertyValue $family
        $driver | Add-Member -NotePropertyName SelectionKey -NotePropertyValue $family.Key
        foreach ($field in 'InfPath','CatalogPath') {
            $path = [IO.Path]::GetFullPath((Join-Path $driverRoot $driver.$field))
            if (-not $path.StartsWith("$driverRoot\drivers\",[StringComparison]::OrdinalIgnoreCase)) {
                throw "Invalid driver path $($driver.$field)"
            }
            $driver.$field = $path
        }
        $driver
    }
}

function Assert-DriverFiles {
    param([object[]]$Drivers,[string]$Manifest,[switch]$Bundled)
    $filesFile = Join-Path $manifest 'Driver-Files.csv'
    if ($Bundled -and (Get-Sha256 $filesFile) -ne '7F62917BB7ED6D9001309EB42CA23CF9FA79372DF33B65DC5AF0651B94B4D827') {
        throw 'The driver file manifest differs from the reviewed set. Restore Driver-Files.csv.'
    }
    $entries = @(Import-Csv -LiteralPath $filesFile)
    $verified = @{}
    $count = 0
    foreach ($entry in $entries) {
        $file = Join-Path $driverRoot $entry.Path
        if (-not [IO.File]::Exists($file) -or [IO.FileInfo]::new($file).Length -ne [long]$entry.Length -or
            (Get-Sha256 $file) -ne $entry.SHA256) {
            throw "Missing or changed driver package file: $($entry.Path)"
        }
        $verified[$entry.Path] = $entry.SHA256
        $count++
        Set-StepProgress -Percent (100*$count/$entries.Count) -Description "Verifying driver files ($count of $($entries.Count))"
        if ($count % 100 -eq 0 -or $count -eq $entries.Count) {
            Write-Status "Verified $count of $($entries.Count) driver files."
        }
    }
    foreach ($driver in $Drivers) {
        if ($verified[$driver.InfPath] -ne $driver.Hash -or -not $verified.ContainsKey($driver.CatalogPath)) {
            throw "Incomplete driver package: $($driver.InfPath)"
        }
    }
}

function Get-ImageDrivers {
    param([object[]]$Drivers, [int]$Build)
    $selected = foreach ($driver in $Drivers) {
        # The approved model decorations declare the minimum compatible Windows build.
        $matchesBuild = $false
        foreach ($decoration in ($driver.OSDecorations -split ';')) {
            if ($decoration -match '^NTamd64(?:\.(?:6\.[0-4]|10\.0)(?:\.\.\.(\d+))?)?$' -and
                ([int]$Matches[1] -le $Build)) {
                $matchesBuild = $true
                break
            }
        }
        if ($matchesBuild) {
            $driver
        } else {
            Write-Status "Skipping $([IO.Path]::GetFileName($driver.InfPath)) for boot.wim build $Build ($($driver.OSDecorations))."
        }
    }
    $raidGroups = @($selected | Where-Object AMDGroup | Group-Object AMDGroup)
    foreach ($group in $raidGroups) {
        $names = @($group.Group | ForEach-Object { [IO.Path]::GetFileName($_.InfPath) })
        if ('rcbottom.inf' -notin $names -or 'rcraid.inf' -notin $names -or 'rccfg.inf' -notin $names) {
            throw "Incomplete AMD RAID family: $($group.Name)"
        }
    }
    if (-not $selected) { throw "No approved storage drivers matched boot.wim build $Build." }
    # Keep all RAID families in order across three component passes.
    foreach ($name in 'rcbottom.inf','rcraid.inf','rccfg.inf') {
        foreach ($group in $raidGroups) {
            $group.Group | Where-Object { [IO.Path]::GetFileName($_.InfPath) -eq $name }
        }
    }
    $selected | Where-Object { -not $_.AMDGroup }
}

function Get-DriverBatches {
    param([object[]]$Drivers)
    $batch = @()
    $length = 0
    $pass = ''
    foreach ($driver in $Drivers) {
        $component = if ($driver.AMDGroup) { [IO.Path]::GetFileName($driver.InfPath) } else { 'Other drivers' }
        $argument = "/Driver:$($driver.InfPath)"
        # Leave space for the executable, quoted arguments, image and log paths.
        if ($batch.Count -and ($component -ne $pass -or ($length + $argument.Length + 3) -gt 30000)) {
            [pscustomobject]@{Pass=$pass;Drivers=$batch}
            $batch = @()
            $length = 0
        }
        $pass = $component
        $batch += $driver
        $length += $argument.Length + 3
    }
    if ($batch.Count) { [pscustomobject]@{Pass=$pass;Drivers=$batch} }
}

function Get-DriverDependencyError {
    param($Driver, [hashtable]$Sections)
    foreach ($path in $Driver.InfPath,$Driver.CatalogPath) {
        if (-not [IO.File]::Exists($path)) { return "Missing package file $path" }
    }
    foreach ($name in @($Driver.InboxFiles -split ';' | Where-Object { $_ })) {
        if (-not [IO.File]::Exists((Join-Path $MountPath "Windows\System32\drivers\$name"))) {
            return "The image is missing $name."
        }
    }
    foreach ($name in @($Driver.Include -split ';' | Where-Object { $_ })) {
        if (-not $Sections.ContainsKey($name)) {
            $path = Join-Path $MountPath "Windows\INF\$name"
            if (-not [IO.File]::Exists($path)) { return "The image is missing required Windows INF $name." }
            $Sections[$name] = @(Get-Content -LiteralPath $path | ForEach-Object {
                if ($_ -match '^\s*\[([^\]]+)\]') { $Matches[1].Trim() }
            })
        }
        foreach ($needed in @($Driver.Needs -split ';' | Where-Object { $_ })) {
            if ($needed -notin $Sections[$name]) { return "The image is missing section [$needed] in $name." }
        }
    }
}

