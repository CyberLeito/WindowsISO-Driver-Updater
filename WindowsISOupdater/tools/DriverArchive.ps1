function Invoke-7Zip {
    param([string[]]$Arguments)
    if (-not [IO.File]::Exists($zip)) { throw 'Missing portable 7-Zip in tools\7-Zip.' }
    Invoke-Tool -Executable $zip -Arguments ($Arguments + @('-sccUTF-8','-bsp1','-y'))
}

function Expand-DriverPack {
    if ([IO.Directory]::Exists($driverRoot)) {
        Write-Status 'Using the unpacked driver files.'
        return
    }
    if (-not [IO.File]::Exists($archive)) { throw "Missing driver archive $archive" }
    $null = [IO.Directory]::CreateDirectory($packStage)
    $target = Join-Path $packStage 'Unpack'
    $null = Invoke-7Zip @('x','-t7z',$archive,"-o$target")
    if (-not [IO.File]::Exists("$target\drivers\manifests\Driver-Plan.csv")) {
        throw 'The archive is missing its driver plan.'
    }
    # Publish the cache only after extraction succeeds.
    [IO.Directory]::Move($target,$driverRoot)
}

function New-MediaDriverFolder {
    param([string]$Parent,[string]$Name)
    $name = ($Name -replace '[\\/:*?"<>|\x00-\x1f]','-').Trim(' ','.')
    if ($name.Length -gt 70) { $name = ($name.Substring(0,70) -replace '\s+\S*$','').TrimEnd(' ','.','-') }
    $folder = Join-Path $Parent $name
    $number = 2
    while (Test-Path -LiteralPath $folder) {
        $folder = Join-Path $Parent "$name ($number)"
        $number++
    }
    [IO.Directory]::CreateDirectory($folder).FullName
}

function Copy-ComputeStickDrivers {
    param([string]$BootWim,[int]$Index,[string]$DriverFolder)
    # Use the source media's own x64 eMMC stack, including any supplied catalogs.
    $repository = "$Index\Windows\System32\DriverStore\FileRepository"
    $scratch = Join-Path $ScratchPath 'ComputeStick'
    $null = Invoke-7Zip @('e','-tWIM',$BootWim,"$repository\sdbus.inf_amd64_*\*",
        "$repository\sdstor.inf_amd64_*\*","-o$scratch",'-aos')
    foreach ($name in 'sdbus.inf','sdbus.sys','dumpsd.sys','sdstor.inf','sdstor.sys') {
        if (-not [IO.File]::Exists((Join-Path $scratch $name))) {
            Write-Status "The source WinPE image lacks $name. Skipping the built-in Compute Stick fallback."
            return
        }
    }
    $target = New-MediaDriverFolder -Parent $DriverFolder -Name 'Windows eMMC'
    foreach ($file in Get-ChildItem -LiteralPath $scratch -File) {
        [IO.File]::Copy($file.FullName,(Join-Path $target $file.Name))
    }
    Write-Status "Copied the source Windows SD host and MMC drivers to $target."
    $target
}

function Copy-ManualDrivers {
    param([object[]]$Drivers,[string]$BootWim,[int]$Index)
    $destination = Join-Path $MediaPath 'Drivers'
    $null = [IO.Directory]::CreateDirectory($destination)
    $groups = @($Drivers | Group-Object SelectionKey)
    $guide = @(
        'Windows Setup storage drivers',
        'At the disk selection screen, choose Load driver, then Browse.',
        'Open Drivers on the Windows installation volume. With Ventoy, look for the mounted ISO.',
        'Select the folder for your controller and keep the compatible hardware filter enabled.',
        'For AMD RAID, use one matching set. Load rcbottom, then rcraid, then rccfg.',
        ''
    )
    $number = 0
    foreach ($group in $groups) {
        $first = $group.Group[0]
        $family = $first.Family
        $vendor = switch -Regex ($first.Id) {
            'Dell' { 'Dell'; break }
            'HP' { 'HP'; break }
            'ASUS' { 'ASUS'; break }
            'amd-raid' { 'AMD'; break }
            default {
                if ($first.Target -eq 'ManualOnly') { 'Intel Compute Stick' } else { 'Other' }
            }
        }
        $purpose = $family.Purpose.Replace('Intel RST / VMD','Intel VMD').Replace(' / ',' ')
        $name = "$purpose - $($family.Version)"
        if ($name.Length + $family.Platform.Length + 3 -le 70) { $name += " - $($family.Platform)" }
        $folder = New-MediaDriverFolder -Parent (Join-Path $destination $vendor) -Name $name
        $number++
        Set-StepProgress -Percent (100*$number/($groups.Count+1)) -Description "Copying $vendor $($family.Purpose) ($number of $($groups.Count))"
        foreach ($driver in $group.Group) {
            $inf = [IO.FileInfo]::new($driver.InfPath)
            $base = if ($driver.AMDGroup) { Join-Path $driverRoot $driver.AMDGroup } else { $inf.DirectoryName }
            $sections = Get-InfSections $inf.FullName
            $strings = Get-InfStrings $sections
            $files = @($inf.FullName,$driver.CatalogPath) + @(Get-DriverPayload -Inf $inf -Base $base -Sections $sections -Strings $strings)
            foreach ($path in $files) {
                if (-not $path.StartsWith("$base\",[StringComparison]::OrdinalIgnoreCase)) { throw "Invalid driver file $path" }
                $copy = Join-Path $folder $path.Substring($base.Length+1)
                $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($copy))
                if (-not [IO.File]::Exists($copy)) { [IO.File]::Copy($path,$copy) }
            }
        }
        $guide += $folder.Substring($MediaPath.Length+1)
        $guide += "  $($family.Platform)"
    }
    $stick = Copy-ComputeStickDrivers -BootWim $BootWim -Index $Index -DriverFolder (Join-Path $destination 'Intel Compute Stick')
    if ($stick) {
        $guide += $stick.Substring($MediaPath.Length+1)
        $guide += 'These are the built-in Windows SD host and eMMC drivers. Intel Compute Stick models require compatible x64 firmware and storage hardware.'
    }
    $instructions = Join-Path $destination 'Load drivers.txt'
    if (-not [IO.File]::Exists($instructions)) { [IO.File]::WriteAllLines($instructions,[string[]]$guide,[Text.Encoding]::UTF8) }
    Write-Status "Copied $($Drivers.Count) storage packages to $($groups.Count) folders under Drivers for manual loading."
}

function Get-CompressionOptions {
    param([long]$Bytes)
    $available = 1GB
    try {
        $memory = Get-CimInstance -ClassName Win32_OperatingSystem -Property FreePhysicalMemory
        $available = [long]$memory.FreePhysicalMemory * 1KB
    } catch {
        Write-Status 'Using a conservative memory limit because Windows could not report free RAM.'
    }
    # LZMA2 uses about eleven dictionary sizes per compression worker.
    $budget = [Math]::Max([long]128MB, [long]($available / 2))
    $dictionary = 8
    while ($dictionary -lt 256 -and $dictionary*2MB -le $Bytes -and $dictionary*2MB*12 -le $budget) {
        $dictionary *= 2
    }
    $workers = [Math]::Max(1,[Math]::Floor($budget / ($dictionary*1MB*12)))
    $threads = [int][Math]::Min([Environment]::ProcessorCount,[Math]::Min(8,2*$workers))
    Write-Status "7-Zip Ultra, $dictionary MiB dictionary, $threads threads, $([math]::Round($available/1GB,1)) GiB free RAM."
    @('-t7z','-m0=LZMA2','-mx=9','-ms=on','-mqs=on',"-md$($dictionary)m","-mmt=$threads")
}

function Compress-DriverPack {
    if (-not [IO.Directory]::Exists($driverRoot)) {
        if (-not [IO.File]::Exists($archive)) { throw 'The driver archive is missing.' }
        Write-Status 'The drivers are already compressed.'
        return
    }
    $files = @(Get-ChildItem -LiteralPath "$driverRoot\drivers" -File -Recurse -Force)
    $bytes = [long]($files | Measure-Object Length -Sum).Sum
    $rebuild = [IO.File]::Exists($dirty) -or -not [IO.File]::Exists($archive)
    if (-not $rebuild) {
        $listing = @(Invoke-7Zip @('l','-t7z','-slt','-ba',$archive))
        $archived = @{}
        foreach ($line in $listing) {
            if ($line -match '^Path = (.+)$') { $archived[$Matches[1]] = $true }
        }
        foreach ($file in $files) {
            if (-not $archived.ContainsKey($file.FullName.Substring($driverRoot.Length+1))) {
                $rebuild = $true
                break
            }
        }
    }
    if ($rebuild) {
        $null = [IO.Directory]::CreateDirectory($packStage)
        $pending = Join-Path $packStage 'Drivers.pending'
        $options = Get-CompressionOptions -Bytes $bytes
        Push-Location -LiteralPath $driverRoot
        try {
            $null = Invoke-7Zip (@('a',$pending,'drivers') + $options)
        } finally { Pop-Location }
        Write-Status 'Testing the updated archive before replacing the original.'
        $null = Invoke-7Zip @('t','-t7z',$pending)
        $listing = @(Invoke-7Zip @('l','-t7z','-slt','-ba',$pending))
        $sizes = @($listing | Where-Object { $_ -match '^Size = [1-9]\d*$' } | ForEach-Object { [long]$_.Substring(7) })
        $nonEmpty = @($files | Where-Object Length -gt 0)
        if ($sizes.Count -ne $nonEmpty.Count -or ($sizes | Measure-Object -Sum).Sum -ne $bytes) {
            throw 'The new archive is incomplete. The original archive and unpacked files are available.'
        }
        if ([IO.File]::Exists($archive)) {
            [IO.File]::Replace($pending,$archive,[System.Management.Automation.Language.NullString]::Value)
        } else { [IO.File]::Move($pending,$archive) }
        Write-Status "Updated drivers.7z with $($files.Count) files."
    } else {
        $null = Invoke-7Zip @('t','-t7z',$archive)
        Write-Status 'The driver archive is current.'
    }
    $cache = Get-Item -LiteralPath $driverRoot
    if ($cache.FullName -ne "$driverFolder\unpacked" -or $cache.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Unexpected driver cache location.'
    }
    Remove-Item -LiteralPath $cache.FullName -Recurse -Force
    Write-Status "Drivers stored in $archive ($([Math]::Round([IO.FileInfo]::new($archive).Length/1MB,2)) MiB)."
}
