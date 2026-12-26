# Dot-sourced by Invoke-Update.ps1 so its cleanup can recover this run's private mounts.
Assert-MicrosoftTool -Path $DismPath
Assert-MicrosoftTool -Path $OscdimgPath
$dismVersion = [version](Get-Item -LiteralPath $DismPath).VersionInfo.FileVersion.Split(' ')[0]
$maxBuild = ($plan | Measure-Object Build -Maximum).Maximum
Assert-CompatibleDism -DismVersion $dismVersion -MaxBuild $maxBuild
Write-Status "Using bundled DISM $dismVersion at $DismPath"
Write-Status "Using bundled Oscdimg at $OscdimgPath"
foreach ($directory in $stageParent,$outputFolder) {
    $null = [IO.Directory]::CreateDirectory($directory)
    if ((Get-Item -LiteralPath $directory).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Use a local directory for $directory."
    }
}
$disk = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Root))
if ($disk.DriveFormat -ne 'NTFS') { throw 'Use an NTFS workspace for offline WIM servicing.' }
$required = 2 * $source.Length + 4GB
if ($IncludeWindowsDrivers -and $installSource -like '*.esd') { $required += 2 * $source.Length }
if ($disk.AvailableFreeSpace -lt $required) { throw "At least $([math]::Ceiling($required/1GB)) GiB free space is needed for temporary files." }
$null = New-Item -ItemType Directory -Path $stage
$stageCreated = $true
Save-Recovery
foreach ($directory in $MediaPath,$MountPath,$ScratchPath) { $null = [IO.Directory]::CreateDirectory($directory) }
Invoke-Step 'Copy installation media to the working folder' {
    $copySize = [long](Get-ChildItem -LiteralPath $media -Recurse -File -Force | Measure-Object Length -Sum).Sum
    $null = Invoke-Tool -Executable "$env:SystemRoot\System32\robocopy.exe" -Arguments @($media,$MediaPath,'/E','/COPY:DAT','/DCOPY:DAT','/R:2','/W:1','/XJ','/J','/FP','/BYTES','/NDL','/NJH','/NJS') -AllowedExitCodes @(0,1,2,3,4,5,6,7) -CopyBytes $copySize
} -End 15
Invoke-Step 'Release source ISO' { Close-IsoVolume } -End 16
$bootWim = Join-Path $MediaPath 'sources\boot.wim'
$installWim = Join-Path $MediaPath 'sources\install.wim'
$installEsd = Join-Path $MediaPath 'sources\install.esd'
Clear-WritableFile $bootWim
if ($IncludeWindowsDrivers -and [IO.File]::Exists($installEsd)) {
    $exported = 0
    foreach ($image in $installImages) {
        $exported++
        Invoke-Step "Export ESD index $($image.Index) to install.wim" {
            $null = Invoke-Dism -Arguments @('/Export-Image',"/SourceImageFile:$installEsd","/SourceIndex:$($image.Index)","/DestinationImageFile:$installWim",'/Compress:max','/CheckIntegrity')
        } -End (16+12*$exported/$installImages.Count)
    }
    Assert-ImageMetadata -Expected $installImages -Actual @(Get-WimMetadata $installWim)
    Clear-WritableFile $installEsd
    Remove-Item -LiteralPath $installEsd
}
if ($IncludeWindowsDrivers) { Clear-WritableFile $installWim }
if ($AnswerFile) {
    $stagedAnswer = Join-Path $MediaPath 'autounattend.xml'
    [IO.File]::Copy($AnswerFile,$stagedAnswer,$false)
}
$serviceStart = $overall
$weight = 0
$totalWeight = $plan.Count + [int]$IncludeWindowsDrivers.IsPresent
$addedCount = 0
$skipped = [Collections.Generic.List[object]]::new()
foreach ($item in $plan) {
    $weight++
    if ($item.Image -eq 'install') { $weight++ }
    $wim = if ($item.Image -eq 'boot') { $bootWim } else { $installWim }
    $target = $serviceStart + (90-$serviceStart)*$weight/$totalWeight
    $result = Service-WimIndex -WimFile $wim -Index $item.Index -Drivers $item.Drivers -End $target
    $item.Drivers = $result.Added.ToArray()
    $addedCount += $item.Drivers.Count
    $skipped.AddRange($result.Skipped)
}
if ($skipped.Count) {
    $skipped | Export-Csv -LiteralPath "$RunLogPath\SkippedDrivers.csv" -Encoding UTF8 -NoTypeInformation
    Write-Status "WARNING $($skipped.Count) driver additions skipped. See SkippedDrivers.csv for the image, INF and reason."
}
if (-not $addedCount) { throw 'No drivers were added to any image. See SkippedDrivers.csv for details.' }
Invoke-Step 'Add the driver report to the ISO root' {
    $included = @(Write-ImageDriverReport -Plan $plan)
    $report = Join-Path $MediaPath 'Drivers Added by iXploiD.txt'
    if ([IO.File]::Exists($report)) { Clear-WritableFile $report }
    $lines = @('Drivers Added by iXploiD', '') + $included
    [IO.File]::WriteAllLines($report,[string[]]$lines,[Text.Encoding]::UTF8)
} -End 91
$suffix = '_DriversAdded_iXploiD_.iso'
$outputIso = Join-Path $outputFolder ($source.BaseName + $suffix)
$copyNumber = 2
while ([IO.File]::Exists($outputIso)) {
    $outputIso = Join-Path $outputFolder "$($source.BaseName) ($copyNumber)$suffix"
    $copyNumber++
}
$pendingIso = Join-Path $stage 'pending.iso'
$bootFiles = 'bootmgr','bootmgr.efi','boot\bcd','boot\boot.sdi','boot\bootfix.bin','boot\bootsect.exe','boot\etfsboot.com','efi\boot\bootx64.efi','efi\microsoft\boot\bcd',$uefi,'sources\boot.wim'
$orderPath = Join-Path $stage 'BootOrder.txt'
$bootFiles | Where-Object { [IO.File]::Exists((Join-Path $MediaPath $_)) } | Set-Content -LiteralPath $orderPath -Encoding ASCII
$options = @('-m','-o','-h','-u2','-udfver102',"-yo$orderPath","-bootdata:2#p0,e,bboot\etfsboot.com#pEF,e,b$uefi")
if ($sourceVolume.Label) { $options += "-l$($sourceVolume.Label)" }
Push-Location -LiteralPath $MediaPath
try {
    Invoke-Step 'Build the BIOS and UEFI ISO' {
        $null = Invoke-Tool -Executable $OscdimgPath -Arguments ($options + @($MediaPath,$pendingIso))
    } -End 97
} finally { Pop-Location }
Invoke-Step 'Save the finished ISO' {
    if (-not [IO.File]::Exists($pendingIso) -or [IO.FileInfo]::new($pendingIso).Length -eq 0) {
        throw 'Oscdimg did not create a usable ISO file.'
    }
    [IO.File]::Move($pendingIso,$outputIso)
    [pscustomobject]@{
        Source = $IsoPath
        Output = $outputIso
        BootIndexes = $bootImages.Index
        WindowsDrivers = $IncludeWindowsDrivers.IsPresent
        AddedDrivers = $addedCount
        SkippedDrivers = $skipped.Count
        ProIndex = if ($IncludeWindowsDrivers) { $pro.Index } else { $null }
        ProVersion = $pro.Version
        Elapsed = $RunClock.Elapsed.ToString()
    } | ConvertTo-Json | Set-Content -LiteralPath "$RunLogPath\Build-Result.json" -Encoding UTF8
    Write-Status "Created ISO $outputIso"
    if ($Events) { $Events.Enqueue(@{Kind='Output';Path=$outputIso;Skipped=$skipped.Count}) }
} -End 98
