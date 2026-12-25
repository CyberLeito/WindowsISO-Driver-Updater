#Requires -Version 5.1
<#
.SYNOPSIS
    Adds the approved storage and input drivers to Windows 11 x64 Setup and optionally Pro.
.DESCRIPTION
    Place new sources in iso. The source ISO stays read-only.
    ReviewOnly checks input media and VerifyDrivers checks the local pack.
#>
[CmdletBinding(DefaultParameterSetName='Build')]
param(
    [Parameter(ParameterSetName='Build')]
    [Parameter(ParameterSetName='Review')][string]$IsoPath,
    [Parameter(ParameterSetName='Build')]
    [Parameter(ParameterSetName='Review')][string]$AnswerFile,
    [Parameter(ParameterSetName='Build')]
    [Parameter(ParameterSetName='Review')][switch]$IncludeWindowsDrivers,
    [Parameter(Mandatory,ParameterSetName='Review')][switch]$ReviewOnly,
    [Parameter(Mandatory,ParameterSetName='Drivers')][switch]$VerifyDrivers,
    [Parameter(Mandatory,ParameterSetName='Cleanup')][Alias('CompressDrivers')][switch]$Cleanup,
    [Parameter(Mandatory,ParameterSetName='Prepare')][switch]$Prepare,
    [ValidateRange(10,1800)][int]$MountTimeoutSeconds = 180,
    [object]$Events
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$overall = 0.0
$stepStart = 0.0
$stepEnd = 0.0
$currentStep = ''
$lastProgress = -1.0
$lastDescription = ''
$Root = Split-Path -Parent $PSScriptRoot
$RunClock = [Diagnostics.Stopwatch]::StartNew()
$project = Split-Path -Parent $Root
$isoFolder = Join-Path $project 'ISO'
$outputFolder = Join-Path $project 'Output'
$downloads = Join-Path $project 'DownloadedDrivers'
$driverFolder = Join-Path $Root 'drivers'
$driverRoot = Join-Path $driverFolder 'unpacked'
$archive = Join-Path $driverFolder 'drivers.7z'
$zip = Join-Path $PSScriptRoot '7-Zip\7z.exe'
$DismPath = Join-Path $PSScriptRoot 'DISM\dism.exe'
$DismModule = Join-Path $PSScriptRoot 'DISM\Dism.psd1'
$OscdimgPath = Join-Path $PSScriptRoot 'Oscdimg\oscdimg.exe'
$dirty = Join-Path $driverRoot 'Changed'
$stageParent = Join-Path $Root 'work'
$runId = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
$stage = Join-Path $stageParent "Stage-$runId"
$packStage = Join-Path $stageParent "Pack-$runId"
$MediaPath = Join-Path $stage 'Media'
$MountPath = Join-Path $stage 'Mount'
$ScratchPath = Join-Path $stage 'Scratch'
$RunLogPath = Join-Path $Root "logs\$runId"
$OperationLog = Join-Path $RunLogPath 'Timing.log'
$NativeLog = Join-Path $RunLogPath 'Native.log'
$DismLog = Join-Path $RunLogPath 'DISM.log'
$OwnedIso = $null
$IsoDevice = $null
$WimPending = $false
$stageCreated = $false
$toolStillRunning = $false
$RecoveryFile = Join-Path $RunLogPath 'Recovery.json'

. (Join-Path $Root 'tools\TimedOperations.ps1')
. (Join-Path $Root 'tools\ImageHelpers.ps1')
. (Join-Path $Root 'tools\DriverSet.ps1')
. (Join-Path $Root 'tools\DriverArchive.ps1')
. (Join-Path $Root 'tools\DriverCatalog.ps1')
. (Join-Path $Root 'tools\ImportDrivers.ps1')
. (Join-Path $Root 'tools\Recovery.ps1')

if ($IsoPath) { $source = Get-Item -LiteralPath $IsoPath }

$mutex = [Threading.Mutex]::new($false, 'Local\WinIsoDriverFix')
$locked = $false
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw 'An ISO update or verification is already running.' }
    $null = [IO.Directory]::CreateDirectory($RunLogPath)
    if ($Events) { $Events.Enqueue(@{Kind='Folder';Path=$RunLogPath}) }
    Write-Status "Run $runId. Log folder $RunLogPath"
    if ($Prepare -or $Cleanup -or $PSCmdlet.ParameterSetName -eq 'Build') {
        Invoke-Step 'Recover interrupted WIM mounts and working files' { Invoke-Recovery } -End $(if ($Prepare) { 10 } else { 0 })
    }
    if ($Cleanup) {
        if ([IO.Directory]::Exists($downloads) -and [IO.Directory]::GetFileSystemEntries($downloads).Count) {
            Invoke-Step 'Check downloaded drivers before compression' {
                Expand-DriverPack
                Import-DownloadedDrivers
                $catalog = @(Get-DriverCatalog -Drivers @(Get-ApprovedDrivers))
                Write-DriverList -Catalog $catalog -Path "$driverFolder\IncludedDrivers.txt" -SetupOnly
            } -End 8
        }
        Invoke-Step 'Compress drivers' { Compress-DriverPack } -End 99
        return
    }
    Invoke-Step 'Prepare the driver files' { Expand-DriverPack } -End $(if ($Prepare) { 35 } else { 0 })
    if ($Prepare -or $PSCmdlet.ParameterSetName -eq 'Build') {
        Invoke-Step 'Import downloaded drivers' { Import-DownloadedDrivers } -End $(if ($Prepare) { 80 } else { 0 })
    }
    if ($VerifyDrivers) {
        $drivers = @(Invoke-Step 'Verify approved driver files and manifests' { Get-ApprovedDrivers -VerifyFiles } -End 99)
        Write-Status "Verified all $($drivers.Count) approved packages."
        return
    }
    $drivers = @(Invoke-Step 'Load driver packages' { Get-ApprovedDrivers } -End $(if ($Prepare) { 95 } else { 1 }))
    $excluded = @(Get-ExcludedDrivers)
    $catalog = @(Get-DriverCatalog -Drivers $drivers)
    Write-DriverList -Catalog $catalog -Path "$driverFolder\IncludedDrivers.txt" -SetupOnly
    if ($Prepare) {
        $Events.Enqueue(@{Kind='Catalog';Items=$catalog;Excluded=$excluded})
        $setup = @($catalog | Where-Object Setup)
        $total = ($setup | Measure-Object SetupCount -Sum).Sum
        Write-Status "Available for Windows Setup. $total drivers in $($setup.Count) families."
        return
    }
    $drivers = @($drivers | Where-Object { $_.SelectionKey -notin $excluded })
    if (-not $drivers.Count) { throw 'Choose at least one driver before starting.' }
    Write-Status "Selected $($drivers.Count) driver packages for the build."
    Write-Status "Source ISO $IsoPath"
    if ($ReviewOnly) {
        $sourceHash = Invoke-Step 'Calculate source ISO SHA-256' { Get-Sha256 $IsoPath } -End 72
        if ([IO.File]::Exists("$IsoPath.sha256")) {
            $expectedHash = (Get-Content -LiteralPath "$IsoPath.sha256" -Raw).Trim().Split(' ')[0]
            if ($expectedHash -ne $sourceHash) { throw 'Source ISO does not match its SHA-256 sidecar.' }
        }
    }
    $sourceVolume = Invoke-Step 'Mount source ISO read-only' { Open-IsoVolume $IsoPath } -End $(if ($ReviewOnly) { 85 } else { 4 })
    $media = $sourceVolume.Root
    $bootSource = Join-Path $media 'sources\boot.wim'
    $installFiles = @(foreach ($name in 'install.wim','install.esd') {
        $file = Join-Path $media "sources\$name"
        if ([IO.File]::Exists($file)) { $file }
    })
    if (-not [IO.File]::Exists($bootSource) -or $installFiles.Count -ne 1) {
        throw 'The ISO must contain sources\boot.wim and one install.wim or install.esd. Split SWM media is unsupported.'
    }
    $installSource = $installFiles[0]
    $bootImages = @(Invoke-Step 'Inspect boot image indexes' { Get-WimMetadata $bootSource } -End $(if ($ReviewOnly) { 87 } else { 5 }))
    $installImages = @(Invoke-Step 'Inspect Windows editions' { Get-WimMetadata $installSource } -End $(if ($ReviewOnly) { 90 } else { 6 }))
    $pro = Get-ProImage $installImages
    if ($ReviewOnly) {
        $sourceCatalog = @(Invoke-Step 'Verify source BIOS and UEFI boot catalog' {
            & "$Root\tools\Test-IsoBootCatalog.ps1" -IsoPath $IsoPath -ReferenceDirectory $media
        } -End 97)
        $sourceCatalog | Export-Csv -LiteralPath "$RunLogPath\Source-Boot-Catalog.csv" -NoTypeInformation -Encoding UTF8
    } else {
        $uefi = Invoke-Step 'Select the source UEFI boot image' {
            & "$Root\tools\Test-IsoBootCatalog.ps1" -IsoPath $IsoPath -ReferenceDirectory $media -SelectUefi
        } -End 7
        Write-Status "UEFI boot image $uefi"
    }
    $bootImages | Export-Csv -LiteralPath "$RunLogPath\Boot-Images.csv" -NoTypeInformation -Encoding UTF8
    $installImages | Export-Csv -LiteralPath "$RunLogPath\Install-Images.csv" -NoTypeInformation -Encoding UTF8
    $plan = @(foreach ($image in $bootImages) {
        $selection = @(Get-ImageDrivers -Drivers $drivers -Image 'boot' -Build $image.Build)
        [pscustomobject]@{Image='boot';Index=$image.Index;Name=$image.Name;Build=$image.Build;Drivers=$selection}
    })
    if ($IncludeWindowsDrivers) {
        $proDrivers = @(Get-ImageDrivers -Drivers $drivers -Image 'install' -Build $pro.Build)
        $plan += [pscustomobject]@{Image='install';Index=$pro.Index;Name=$pro.Name;Build=$pro.Build;Drivers=$proDrivers}
    } else {
        Write-Status "Setup only. Preserving $([IO.Path]::GetFileName($installSource)) as supplied."
    }
    $included = foreach ($item in $plan) {
        $count = @($item.Drivers.Hash | Sort-Object -Unique).Count
        Write-Status "$($item.Image) index $($item.Index) $($item.Name), build $($item.Build), $($item.Drivers.Count) packages ($count distinct INFs)."
        "$($item.Image).wim index $($item.Index) - $($item.Name)"
        (Get-DriverCatalog -Drivers $item.Drivers).Label
        ''
    }
    [IO.File]::WriteAllLines("$RunLogPath\IncludedDrivers.txt",[string[]]$included,[Text.Encoding]::UTF8)
    $embeddedAnswer = [IO.File]::Exists((Join-Path $media 'autounattend.xml'))
    if (-not $AnswerFile -and -not $embeddedAnswer -and $source.DirectoryName -eq $isoFolder) {
        $localAnswer = Join-Path $isoFolder 'autounattend.xml'
        if ([IO.File]::Exists($localAnswer)) { $AnswerFile = $localAnswer }
    }
    if ($AnswerFile) {
        if ($embeddedAnswer) { throw 'The ISO already contains autounattend.xml. Omit -AnswerFile to preserve it.' }
        $xml = [xml]::new()
        $xml.XmlResolver = $null
        $xml.Load($AnswerFile)
        if ($xml.DocumentElement.LocalName -ne 'unattend') { throw 'Expected an unattended Windows Setup XML file.' }
        Write-Status "Using answer file $AnswerFile"
    } elseif ($embeddedAnswer) {
        Write-Status 'Preserving the source ISO answer file.'
    } else {
        Write-Status 'No external answer file selected.'
    }
    if ($ReviewOnly) {
        Write-Status "Review passed. Source SHA-256 $sourceHash"
        return
    }
    . "$Root\tools\Build-Image.ps1"
} catch {
    if ($locked -and [IO.Directory]::Exists($RunLogPath)) { Write-Status "ERROR $($_.Exception.Message)" }
    throw
} finally {
    if ($toolStillRunning) {
        Write-Status 'A native tool is still running. Restart the updater once it finishes.'
    }
    if ($locked -and -not $toolStillRunning -and [IO.Directory]::Exists($packStage)) {
        Remove-PrivateStage -Stage $packStage -StageParent $stageParent
    }
    if ($WimPending -and -not $toolStillRunning) {
        try {
            $null = Invoke-Dism -Arguments @('/Unmount-Image',"/MountDir:$MountPath",'/Discard')
            Wait-WimRelease
            $WimPending = $false
        } catch { Write-Status "Unable to confirm WIM release. Retained $stage for recovery at the next launch." }
    }
    if ($OwnedIso -and -not $toolStillRunning) {
        try { Invoke-Step 'Release ISO mount' { Close-IsoVolume } -End $(if ($ReviewOnly) { 99 } else { $overall }) }
        catch { Write-Status "The ISO may still be mounted: $OwnedIso" }
    }
    if ($stageCreated -and -not $WimPending -and -not $OwnedIso -and -not $toolStillRunning) {
        try {
            Invoke-Step 'Remove the private working copy' { Remove-PrivateStage -Stage $stage -StageParent $stageParent } -End 99
            $stageCreated = $false
        } catch { Write-Status "The working directory remains at $stage for recovery at the next launch." }
    }
    if ($locked) {
        try {
            if (-not $OwnedIso -and -not $stageCreated -and [IO.File]::Exists($RecoveryFile)) {
                [IO.File]::Delete($RecoveryFile)
            }
            if ([IO.Directory]::Exists($RunLogPath)) { Write-Status "Total elapsed time $($RunClock.Elapsed.ToString('hh\:mm\:ss\.fff'))" }
            if ($OwnedIso -or $stageCreated -or $toolStillRunning) {
                throw 'Recovery is incomplete. Restart the updater once the servicing tools finish.'
            }
        } finally {
            $mutex.ReleaseMutex()
        }
    }
    $mutex.Dispose()
}
