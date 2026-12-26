#Requires -Version 5.1
param(
    [Parameter(Mandatory)][ValidatePattern('^\d{8}-\d{6}-[0-9a-f]{8}$')][string]$RunId,
    [object]$Events,
    [Diagnostics.Process]$Process
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$run = Join-Path $root "logs\$RunId"
$timing = Join-Path $run 'Timing.log'
if (-not $Events -and -not $Process) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()
    . "$PSScriptRoot\ProgressWindow.ps1"
    $started = [datetime]::ParseExact($RunId.Substring(0,15),'yyyyMMdd-HHmmss',[Globalization.CultureInfo]::InvariantCulture)
    Show-UpdateWindow -Worker $PSCommandPath -Options @{RunId=$RunId} -Mode Monitor -ElapsedBefore ((Get-Date)-$started)
    return
}

# Follow the elevated worker from the original desktop, including its early startup errors.
while ($Process -and -not [IO.File]::Exists($timing)) {
    if ($Process.WaitForExit(250) -and -not [IO.File]::Exists($timing)) {
        throw "The administrator process exited before opening its log (exit $($Process.ExitCode)). Check that the administrator can access the project and that Windows permits its PowerShell scripts."
    }
}
if ($Events) { $Events.Enqueue(@{Kind='Folder';Path=$run}) }
$bootCount = 0
$serviceStart = 16
$setupOnly = $false
$overall = 0
$step = 'Reading the build log'
$percent = -1
$slot = 0
$finished = $false
$failure = ''
$reader = [IO.StreamReader]::new([IO.File]::Open($timing,'Open','Read','ReadWrite'))
try {
    while (-not $finished) {
        $line = $reader.ReadLine()
        if ($null -eq $line) {
            if ($Process) {
                if ($Process.WaitForExit(250) -and $reader.EndOfStream) {
                    throw "The administrator process stopped (exit $($Process.ExitCode)). See $timing."
                }
            } elseif (-not [IO.File]::Exists("$run\Recovery.json") -and -not [IO.File]::Exists("$run\Build-Result.json")) {
                throw 'The updater stopped. Check the log for the last completed step.'
            } else { Start-Sleep -Milliseconds 500 }
            continue
        }
        if ($Events) { $Events.Enqueue(@{Kind='Log';Text=$line}) } else { Write-Host $line }
        $text = $line -replace '^\[.*?\] \[\+.*?\] ', ''
        if ($text -match '^ERROR (.+)') { $failure = $Matches[1] }
        if ($text -like 'Setup only.*') { $setupOnly = $true }
        if ($text -match '^Total elapsed time (\d+:\d+:\d+)') {
            if ($Events) { $Events.Enqueue(@{Kind='Duration';Text=$Matches[1]}) }
            $finished = $true
            continue
        }
        if ($text -match '^Starting (.+)' -and $text -notmatch ' - batch ') {
            $step = $Matches[1]
            $percent = -1
            if ($step -like 'Copy installation media*') { $overall = 7 }
            elseif ($step -like 'Release source ISO*') { $overall = 15 }
            elseif ($step -like 'Export ESD index*') { $serviceStart = 28; $overall = 16 }
            elseif ($step -match '^Mount (boot|install)-index-') {
                if (-not $bootCount) {
                    $bootCount = @(Import-Csv -LiteralPath "$run\Boot-Images.csv").Count
                    $totalWeight = if ($setupOnly) { $bootCount } else { $bootCount + 2 }
                }
                $span = (90 - $serviceStart) / $totalWeight
                $overall = $serviceStart + $slot*$span
                if ($Matches[1] -eq 'install') { $span *= 2 }
                $slot++
                $mountStart = $overall
            } elseif ($step -like 'Add drivers to *') { $overall = $mountStart + 0.17*$span }
            elseif ($step -like 'Commit and unmount *') { $overall = $mountStart + 0.78*$span }
            elseif ($step -like 'Build the BIOS*') { $overall = 90 }
            elseif ($step -like 'Save the finished ISO*') { $overall = 97 }
            elseif ($step -like 'Remove the private*') { $overall = 98 }
        } elseif ($text -match '(?:\(|processed |verified )(\d+) of (\d+)') {
            $percent = [int][Math]::Floor(100*[int]$Matches[1]/[int]$Matches[2])
        } elseif ($text -match '(\d+)% reported by|Hashing .+ \((\d+)%\)') {
            $percent = [int]$Matches[1]+[int]$Matches[2]
        } elseif ($text -match '^Finished ') { $percent = 100 }
        if ($Events) { $Events.Enqueue(@{Kind='Progress';Overall=[int]$overall;Percent=$percent;Text=$step}) }
    }
    if ($Process) { $Process.WaitForExit() }
    if ($failure) {throw $failure}
    if ($Process -and $Process.ExitCode -ne 0) { throw "The administrator process failed. See $timing." }
    if (-not [IO.File]::Exists("$run\Build-Result.json")) {throw 'The build ended without a saved ISO.'}
    $result = Get-Content -LiteralPath "$run\Build-Result.json" -Raw | ConvertFrom-Json
    if ($Events) { $Events.Enqueue(@{Kind='Output';Path=$result.Output;Skipped=[int]$result.SkippedDrivers}) }
} finally { $reader.Dispose() }
