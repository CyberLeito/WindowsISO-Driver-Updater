. "$PSScriptRoot\InfReader.ps1"

function Test-SetupStorageDriver {
    param([string]$Class,[string]$Name)
    # Intel's Ethernet FCoE miniport also declares SCSIAdapter.
    if ($Name -in 'ifm63x64.inf','bhtpcrdr.inf','SurfaceNVMExpressController.inf','iaNullVMD.inf','iaStorE.inf' -or
        $Name -match 'FCoE|^iaAHCI') { return $false }
    if ($Class -in 'SCSIAdapter','Storage') { return $true }
    # AMD RAID includes a configuration device registered under System.
    return ($Class -eq 'System' -and $Name -in 'rcbottom.inf','rcraid.inf','rccfg.inf')
}

function Get-StorageConflict {
    param([string]$Path)
    $raw = (Get-Content -LiteralPath $Path -Raw) -replace '\\\s*\r?\n',''
    $lines = @(Get-InfLines $raw)
    if ($lines -match 'PCI\\CC_010(?:8(?:02)?|6(?:01)?)(?:\b|")') {
        return 'Generic NVMe or AHCI match overlaps the built-in Windows controller driver.'
    }
    if ($lines -match 'iaStorF(?:\.sys|\b)|\\Control\\Class\\.*(?:UpperFilters|LowerFilters)') {
        return 'Storage class filter can affect other disks.'
    }
}

function Get-ApprovedDrivers {
    param([switch]$VerifyFiles)
    $manifest = Join-Path $driverRoot 'drivers\manifests'
    $planFile = Join-Path $manifest 'Driver-Plan.csv'
    if ($VerifyFiles -and (Get-Sha256 $planFile) -ne '81CF627F632490963E5F174189AAA4787FD8B168EBB886845803DC340110CE1A') {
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
    $blockedGroups = @{}
    $eligible = foreach ($driver in $drivers) {
        if ($driver.Target -notin 'BootOnly','BootAndInstall','ManualOnly') { continue }
        $name = [IO.Path]::GetFileName($driver.InfPath)
        if ($driver.Target -eq 'ManualOnly') {
            if ($driver.Category -ne 'Downloaded' -or $driver.Class -ne 'SDHost' -or $driver.Provider -notmatch 'Intel') { continue }
        } elseif (-not (Test-SetupStorageDriver -Class $driver.Class -Name $name)) { continue }
        foreach ($field in 'InfPath','CatalogPath') {
            $path = [IO.Path]::GetFullPath((Join-Path $driverRoot $driver.$field))
            if (-not $path.StartsWith("$driverRoot\drivers\",[StringComparison]::OrdinalIgnoreCase)) {
                throw "Invalid driver path $($driver.$field)"
            }
            $driver.$field = $path
        }
        if ($driver.Category -eq 'Downloaded' -or $name -eq 'rcbottom.inf' -or $driver.DriverVersion -eq '14.8.2.1044') {
            $reason = Get-StorageConflict -Path $driver.InfPath
            if ($reason) {
                Write-Status "Skipped $name. $reason"
                if ($driver.AMDGroup) { $blockedGroups[$driver.AMDGroup] = $true }
                continue
            }
        }
        $driver
    }
    foreach ($driver in $eligible) {
        if ($blockedGroups.ContainsKey($driver.AMDGroup)) { continue }
        $family = Get-DriverFamily -Driver $driver -Model $models[$driver.Id]
        $driver | Add-Member -NotePropertyName Family -NotePropertyValue $family
        $driver | Add-Member -NotePropertyName SelectionKey -NotePropertyValue $family.Key
        $driver
    }
}

function Assert-DriverFiles {
    param([object[]]$Drivers,[string]$Manifest,[switch]$Bundled)
    $filesFile = Join-Path $manifest 'Driver-Files.csv'
    if ($Bundled -and (Get-Sha256 $filesFile) -ne 'E2B68FD1F774E7F4A1F54F021272E83B3D6B4B99B1FC085FA9ECA12B4D7193CF') {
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
    if ($raidGroups.Count -gt 1) { throw 'Choose a single AMD RAID set for the target platform.' }
    foreach ($group in $raidGroups) {
        $names = @($group.Group | ForEach-Object { [IO.Path]::GetFileName($_.InfPath) })
        if ($names.Count -ne 3 -or 'rcbottom.inf' -notin $names -or 'rcraid.inf' -notin $names -or 'rccfg.inf' -notin $names -or
            @($group.Group.DriverVersion | Sort-Object -Unique).Count -ne 1) {
            throw "Incomplete AMD RAID family: $($group.Name)"
        }
    }
    if (-not $selected) { throw "No approved storage drivers matched boot.wim build $Build." }
    # Load the selected RAID set in dependency order.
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

