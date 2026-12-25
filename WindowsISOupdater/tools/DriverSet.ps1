function Get-ApprovedDrivers {
    param([switch]$VerifyFiles)
    $manifest = Join-Path $driverRoot 'drivers\manifests'
    $planFile = Join-Path $manifest 'Driver-Plan.csv'
    if ($VerifyFiles -and (Get-Sha256 $planFile) -ne 'FF2E3D2D013F04C32CAE2E17E4E221157659ECCC9901F2507422F22F988C69B0') {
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
        if ($driver.Category -eq 'Downloaded') { $driver.Target = 'BootOnly' }
        $family = Get-DriverFamily -Driver $driver -Model $models[$driver.Id]
        $driver | Add-Member -NotePropertyName Family -NotePropertyValue $family
        $driver | Add-Member -NotePropertyName SelectionKey -NotePropertyValue $family.Key
        foreach ($field in 'InfPath','CatalogPath') {
            $path = [IO.Path]::GetFullPath((Join-Path $driverRoot $driver.$field))
            if (-not $path.StartsWith("$driverRoot\drivers\",[StringComparison]::OrdinalIgnoreCase) -or -not [IO.File]::Exists($path)) {
                throw "Missing or invalid driver file $($driver.$field)"
            }
            $driver.$field = $path
        }
    }
    return $drivers
}

function Assert-DriverFiles {
    param([object[]]$Drivers,[string]$Manifest,[switch]$Bundled)
    $filesFile = Join-Path $manifest 'Driver-Files.csv'
    if ($Bundled -and (Get-Sha256 $filesFile) -ne 'A85CBA81512811CC8DC873F913CD81DE45AEE0914A557AF4654036C50B9F6B9F') {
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
    param([object[]]$Drivers, [string]$Image, [int]$Build)
    $targets = if ($Image -eq 'boot') { 'BootOnly','BootAndInstall' } else { 'InstallOnly','BootAndInstall' }
    $selected = foreach ($driver in $Drivers) {
        if ($driver.Target -notin $targets) { continue }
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
            Write-Status "Skipping $([IO.Path]::GetFileName($driver.InfPath)) for $Image build $Build ($($driver.OSDecorations))."
        }
    }
    $raidGroups = @($selected | Where-Object AMDGroup | Group-Object AMDGroup)
    foreach ($group in $raidGroups) {
        $names = @($group.Group | ForEach-Object { [IO.Path]::GetFileName($_.InfPath) })
        if ('rcbottom.inf' -notin $names -or 'rcraid.inf' -notin $names -or 'rccfg.inf' -notin $names) {
            throw "Incomplete AMD RAID family: $($group.Name)"
        }
    }
    if (-not $selected) { throw "No approved drivers matched $Image build $Build." }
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
            [pscustomobject]@{Pass=$pass;Arguments=$batch}
            $batch = @()
            $length = 0
        }
        $pass = $component
        $batch += $argument
        $length += $argument.Length + 3
    }
    if ($batch.Count) { [pscustomobject]@{Pass=$pass;Arguments=$batch} }
}

function Assert-InboxDependencies {
    param([object[]]$Drivers, [string]$ImageName)
    $sections = @{}
    foreach ($driver in $Drivers) {
        foreach ($name in @($driver.InboxFiles -split ';' | Where-Object { $_ })) {
            if (-not [IO.File]::Exists((Join-Path $MountPath "Windows\System32\drivers\$name"))) {
                throw "$ImageName is missing $name required by $($driver.InfPath)."
            }
        }
        foreach ($name in @($driver.Include -split ';' | Where-Object { $_ })) {
            if (-not $sections.ContainsKey($name)) {
                $path = Join-Path $MountPath "Windows\INF\$name"
                if (-not [IO.File]::Exists($path)) { throw "$ImageName is missing required Windows INF $name." }
                $sections[$name] = @(Get-Content -LiteralPath $path | ForEach-Object {
                    if ($_ -match '^\s*\[([^\]]+)\]') { $Matches[1].Trim() }
                })
            }
            foreach ($needed in @($driver.Needs -split ';' | Where-Object { $_ })) {
                if ($needed -notin $sections[$name]) { throw "$ImageName is missing section [$needed] in $name." }
            }
        }
    }
}

