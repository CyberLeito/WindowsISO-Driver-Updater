#Requires -Version 5.1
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
    [ValidateRange(10,1800)][int]$MountTimeoutSeconds = 180,
    [switch]$Console
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$project = Split-Path -Parent $Root
$worker = Join-Path $PSScriptRoot 'Invoke-Update.ps1'
$options = @{MountTimeoutSeconds=$MountTimeoutSeconds}
if (-not $Console) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()
}
try {
    if ($VerifyDrivers) { $options.VerifyDrivers = $true }
    elseif ($Cleanup) { $options.Cleanup = $true }
    else {
        if ($ReviewOnly) { $options.ReviewOnly = $true }
        if ($IncludeWindowsDrivers) { $options.IncludeWindowsDrivers = $true }
        if (-not $IsoPath) {
            $folder = Join-Path $project 'ISO'
            $choices = @(Get-ChildItem -LiteralPath $folder -File -Filter '*.iso' | Sort-Object Name)
            if ($choices.Count -eq 1) { $IsoPath = $choices[0].FullName }
            elseif ($Console) {
                if (-not $choices.Count) { throw "Place a Windows 11 x64 ISO in $folder." }
                for ($i = 0; $i -lt $choices.Count; $i++) { Write-Host "[$($i+1)] $($choices[$i].Name)" }
                $choice = 0
                if (-not [int]::TryParse((Read-Host 'Enter the source ISO number'),[ref]$choice) -or $choice -lt 1 -or $choice -gt $choices.Count) {
                    throw 'Invalid ISO selection.'
                }
                $IsoPath = $choices[$choice-1].FullName
            } elseif ($ReviewOnly) {
                $picker = [Windows.Forms.OpenFileDialog]::new()
                try {
                    $picker.Title = 'Select a Windows 11 x64 ISO'
                    $picker.Filter = 'Windows ISO (*.iso)|*.iso'
                    $picker.InitialDirectory = $folder
                    if ($picker.ShowDialog() -ne 'OK') { return }
                    $IsoPath = $picker.FileName
                } finally { $picker.Dispose() }
            }
        }
        if ($IsoPath) {
            $source = Get-Item -LiteralPath $IsoPath
            if ($source.PSIsContainer -or $source.Extension -ne '.iso') { throw 'Select a Windows ISO file.' }
            $options.IsoPath = $source.FullName
        }
        if ($AnswerFile) {
            $answer = Get-Item -LiteralPath $AnswerFile
            if ($answer.PSIsContainer -or $answer.Extension -ne '.xml') { throw 'The answer file must be an XML file.' }
            $options.AnswerFile = $answer.FullName
        }
    }
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $VerifyDrivers -and -not $ReviewOnly -and -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $engine = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = @('-NoProfile','-STA','-File',('"' + $PSCommandPath + '"'),'-MountTimeoutSeconds',$MountTimeoutSeconds)
        if ($Cleanup) { $arguments += '-Cleanup' }
        if ($IncludeWindowsDrivers) { $arguments += '-IncludeWindowsDrivers' }
        if ($options.ContainsKey('IsoPath')) { $arguments += @('-IsoPath',('"' + $options.IsoPath + '"')) }
        if ($options.ContainsKey('AnswerFile')) { $arguments += @('-AnswerFile',('"' + $options.AnswerFile + '"')) }
        $style = 'Hidden'
        if ($Console) { $arguments += '-Console'; $style = 'Normal' }
        Start-Process -FilePath $engine -Verb RunAs -ArgumentList $arguments -WorkingDirectory $project -WindowStyle $style
        return
    }
    if ($Console) { & $worker @options; return }
    . "$PSScriptRoot\DriverCatalog.ps1"
    . "$PSScriptRoot\DriverPicker.ps1"
    . "$PSScriptRoot\ProgressWindow.ps1"
    Show-UpdateWindow -Worker $worker -Options $options -Mode $PSCmdlet.ParameterSetName
} catch {
    if ($Console) { throw }
    [void][Windows.Forms.MessageBox]::Show($_.Exception.Message,'Windows ISO updater','OK','Error')
    exit 1
}
