. "$PSScriptRoot\InfReader.ps1"

function Get-DownloadDriver {
    param([IO.FileInfo]$Inf,[string]$Base)
    $sections = Get-InfSections $Inf.FullName
    $strings = Get-InfStrings $sections
    $version = @{}
    foreach ($line in $sections['Version']) {
        $pair = $line -split '=',2
        if ($pair.Count -eq 2) { $version[$pair[0].Trim()] = Resolve-InfString $pair[1].Trim() $strings }
    }
    if ($version.Signature -ne '$Windows NT$' -or -not $version.Class -or $version.DriverVer -notmatch ',\s*(\d+(?:\.\d+){1,3})$') {
        throw 'Missing Windows driver metadata.'
    }
    $driverVersion = $Matches[1]
    $class = $version.Class
    $storage = $class -in 'SCSIAdapter','HDC','Storage','SDHost','DiskDrive','StorageVolume'
    $inputDevice = $class -in 'Keyboard','Mouse' -or ($class -eq 'HIDClass' -and $Inf.BaseName -match 'keyboard|mouse|touch|digitizer|hidmini|hidi2c|hidspi|typecover|precision|elan|synaptics|trackpad')
    $controller = $class -in 'System','USB','USBDevice' -and $Inf.BaseName -match 'VMD|GPIO|I2C|I3C|SerialIO|LPSS|USB.*(host|hub|controller|xhci)|xhci|usbhub|USB4|NVMe|SATA|RAID'
    $raid = $Inf.Name -in 'rcbottom.inf','rcraid.inf','rccfg.inf'
    if (-not ($storage -or $inputDevice -or $controller -or $raid)) {
        throw "Outside the Windows Setup storage and input scope ($class)."
    }
    $decorations = foreach ($line in $sections['Manufacturer']) {
        $pair = $line -split '=',2
        if ($pair.Count -ne 2) { continue }
        $fields = @(Split-InfValues (Resolve-InfString $pair[1] $strings))
        foreach ($field in $fields) {
            if ($field -match '^NTamd64(?:\.(?:6\.[0-4]|10\.0)(?:\.\.\.\d+)?)?$' -and
                $sections["$($fields[0]).$field"] -match '=\s*[^,]+,\s*[^,;]+') { $field }
        }
    }
    if (-not $decorations) { throw 'No compatible Windows x64 hardware models.' }
    $catName = foreach ($key in 'CatalogFile.NTamd64','CatalogFile.NT','CatalogFile') {
        if ($version[$key]) { $version[$key]; break }
    }
    if (-not $catName -or [IO.Path]::GetFileName($catName) -ne $catName -or $catName -notlike '*.cat') {
        throw 'Missing driver catalog.'
    }
    $cat = Join-Path $Inf.DirectoryName $catName
    if (-not [IO.File]::Exists($cat)) { throw "Missing $catName." }
    $signature = Get-AuthenticodeSignature -LiteralPath $cat
    if ($signature.Status -ne 'Valid') { throw "Catalog signature status $($signature.Status)." }
    $files = @($Inf.FullName,$cat)
    $diskDirs = @{}
    foreach ($section in 'SourceDisksNames','SourceDisksNames.amd64','SourceDisksNames.NTamd64') {
        foreach ($line in $sections[$section]) {
            $pair = $line -split '=',2
            if ($pair.Count -ne 2) { continue }
            $fields = @(Split-InfValues (Resolve-InfString $pair[1] $strings))
            if ($fields.Count -gt 3) { $diskDirs[$pair[0].Trim()] = $fields[3].Trim('\') }
        }
    }
    foreach ($section in 'SourceDisksFiles','SourceDisksFiles.amd64','SourceDisksFiles.NTamd64') {
        foreach ($line in $sections[$section]) {
            $pair = $line -split '=',2
            if ($pair.Count -ne 2) { continue }
            $name = Resolve-InfString $pair[0].Trim() $strings
            $fields = @(Split-InfValues (Resolve-InfString $pair[1] $strings))
            $directory = $Inf.DirectoryName
            if ($fields.Count -and $diskDirs[$fields[0]]) { $directory = Join-Path $directory $diskDirs[$fields[0]] }
            if ($fields.Count -gt 1 -and $fields[1]) { $directory = Join-Path $directory $fields[1].Trim('\') }
            $file = [IO.Path]::GetFullPath((Join-Path $directory $name))
            if (-not $file.StartsWith("$Base\",[StringComparison]::OrdinalIgnoreCase) -or -not [IO.File]::Exists($file)) {
                throw "Missing or invalid package file $name."
            }
            $files += $file
        }
    }
    $amd = ''
    if ($raid) {
        $amd = $Inf.DirectoryName
        if ($Inf.Directory.Name -in 'rcbottom','rcraid','rcconfig','rccfg') { $amd = $Inf.Directory.Parent.FullName }
    }
    $hash = Get-Sha256 $Inf.FullName
    [pscustomobject]@{
        Inf = $Inf.FullName
        Catalog = $cat
        Files = @($files | Sort-Object -Unique)
        Hash = $hash
        Version = $driverVersion
        Class = $class
        Provider = $version.Provider
        Decorations = ($decorations | Sort-Object -Unique) -join ';'
        Target = 'BootOnly'
        AMD = $amd
    }
}

function Save-DownloadedPackage {
    param([object[]]$Packages,[string]$Base,[string]$Id,[hashtable]$Known,[string]$SourceName)
    $relative = "drivers\Imported\$Id"
    $destination = Join-Path $driverRoot $relative
    if ([IO.Directory]::Exists($destination)) { return }
    $prepared = Join-Path $packStage "Ready-$Id"
    $null = [IO.Directory]::CreateDirectory($prepared)
    $copied = @{}
    $rows = foreach ($item in $Packages) {
        foreach ($file in $item.Files) {
            if ($copied.ContainsKey($file)) { continue }
            $suffix = $file.Substring($Base.Length+1)
            $copy = Join-Path $prepared $suffix
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($copy))
            [IO.File]::Copy($file,$copy)
            $copied[$file] = [pscustomobject]@{Path="$relative\$suffix"; SHA256=Get-Sha256 $copy; Length=[IO.FileInfo]::new($copy).Length}
        }
        $family = if ($item.AMD) { $relative + $item.AMD.Substring($Base.Length) } else { '' }
        [pscustomobject]@{
            Id = $Id
            Category = 'Downloaded'
            Target = $item.Target
            InfPath = $copied[$item.Inf].Path
            CatalogPath = $copied[$item.Catalog].Path
            Hash = $item.Hash
            DriverVersion = $item.Version
            Class = $item.Class
            Provider = $item.Provider
            OSDecorations = $item.Decorations
            Include = ''
            Needs = ''
            InboxFiles = ''
            AMDGroup = $family
            ServiceDependencies = ''
            Services = ''
            PackageFingerprint = $item.Hash
        }
    }
    $rows | Export-Csv -LiteralPath "$prepared\Driver-Plan.csv" -NoTypeInformation -Encoding UTF8
    $copied.Values | Export-Csv -LiteralPath "$prepared\Driver-Files.csv" -NoTypeInformation -Encoding UTF8
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
    [IO.File]::WriteAllText($dirty,'New drivers')
    [IO.Directory]::Move($prepared,$destination)
    foreach ($item in $Packages) { $Known[$item.Hash] = $true }
    $families = foreach ($row in $rows) { Get-DriverFamily -Driver $row }
    foreach ($group in $families | Group-Object Key) {
        $label = Format-DriverFamily -Family $group.Group[0] -Count $group.Count
        $message = "Detected $label in $SourceName. Added to Windows Setup."
        Write-Status $message
        Set-StepProgress -Description $message
        if ($Events) { $Events.Enqueue(@{Kind='Detected';Text=$message}) }
    }
}

function Import-DriverTree {
    param([string]$Base,[IO.FileInfo[]]$Infs,[string]$ArchiveId,[hashtable]$Known,[string]$SourceName)
    $candidates = foreach ($inf in $Infs) {
        if ($Known.ContainsKey((Get-Sha256 $inf.FullName))) { continue }
        try { Get-DownloadDriver -Inf $inf -Base $Base }
        catch { Write-Status "Skipped $($inf.Name). $($_.Exception.Message)" }
    }
    $accepted = @{}
    foreach ($item in $candidates) {
        if ($item.AMD) { continue }
        $accepted[$item.Hash] = $item
    }
    foreach ($group in $candidates | Where-Object AMD | Group-Object AMD) {
        $names = @($group.Group.Inf | ForEach-Object { [IO.Path]::GetFileName($_) })
        if ('rcbottom.inf' -notin $names -or 'rcraid.inf' -notin $names -or 'rccfg.inf' -notin $names) {
            Write-Status "Skipped incomplete AMD RAID family in $($group.Name)."
            continue
        }
        foreach ($item in $group.Group) { $accepted[$item.Hash] = $item }
    }
    if (-not $accepted.Count) {
        Write-Status "Skipped $SourceName. No new eligible Windows Setup drivers."
        return
    }
    if ($ArchiveId) {
        Save-DownloadedPackage -Packages @($accepted.Values) -Base $Base -Id $ArchiveId -Known $Known -SourceName $SourceName
    } else {
        foreach ($group in $accepted.Values | Group-Object { if ($_.AMD) { $_.AMD } else { $_.Hash } }) {
            $id = ($group.Group.Hash | Sort-Object)[0]
            Save-DownloadedPackage -Packages $group.Group -Base $Base -Id $id -Known $Known -SourceName $SourceName
        }
    }
}

function Expand-DownloadedPackage {
    param([IO.FileInfo]$File,[string]$Destination)
    $listing = @(Invoke-7Zip @('l','-slt','-ba',$File.FullName))
    foreach ($line in $listing) {
        if ($line -match '^(Symbolic Link|Hard Link) = |^Path = (?:[/\\]|.*:|(?:.*[/\\])?\.\.(?:[/\\]|$))') {
            throw 'The archive contains an unsafe path or link.'
        }
    }
    $null = Invoke-7Zip @('x',$File.FullName,"-o$Destination",'-aos')
    if (Get-ChildItem -LiteralPath $Destination -Recurse -Force -Attributes ReparsePoint) {
        throw 'The archive contains a directory link.'
    }
}

function Import-DownloadedDrivers {
    if (-not [IO.Directory]::Exists($downloads)) { return }
    $files = @(Get-ChildItem -LiteralPath $downloads -Recurse -File -Force)
    if (-not $files.Count) { return }
    $known = @{}
    foreach ($item in Get-ApprovedDrivers) { $known[$item.Hash] = $true }
    $infs = @($files | Where-Object Extension -eq '.inf')
    if ($infs.Count) { Import-DriverTree -Base $downloads -Infs $infs -Known $known -SourceName 'DownloadedDrivers' }
    $archives = @($files | Where-Object { $_.Extension -in '.7z','.zip','.cab','.rar','.exe','.msi','.tar','.gz','.xz','.bz2','.zst','.tgz','.tbz2','.txz','.wim','.iso' })
    foreach ($file in $archives) {
        $id = Get-Sha256 $file.FullName
        if ([IO.Directory]::Exists("$driverRoot\drivers\Imported\$id")) { continue }
        $target = Join-Path $packStage "Download-$id"
        Write-Status "Inspecting $($file.Name) with 7-Zip."
        try {
            Expand-DownloadedPackage -File $file -Destination $target
            $nested = @(Get-ChildItem -LiteralPath $target -Recurse -File | Where-Object { $_.Extension -in '.cab','.zip','.7z','.tar','.rar' })
            foreach ($payload in $nested) {
                try { Expand-DownloadedPackage -File $payload -Destination ($payload.FullName + '.unpacked') }
                catch { Write-Status "Skipped nested $($payload.Name). $($_.Exception.Message)" }
            }
            $infs = @(Get-ChildItem -LiteralPath $target -Recurse -File -Filter '*.inf')
            if (-not $infs.Count) {
                Write-Status "Skipped $($file.Name). No extractable driver INF found."
                continue
            }
            Import-DriverTree -Base $target -Infs $infs -ArchiveId $id -Known $known -SourceName $file.Name
        } catch { Write-Status "Skipped $($file.Name). $($_.Exception.Message)" }
    }
}
