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
