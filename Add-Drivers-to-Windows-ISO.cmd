@echo off
setlocal DisableDelayedExpansion
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules"
set "engine=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "updater=%~dp0WindowsISOupdater\tools\Update-ISO.ps1"

if exist "%updater%" goto installed

rem A standalone launcher installs the GitHub copy beside itself.
set "UPDATER_LAUNCHER=%~f0"
"%engine%" -NoProfile -STA -Command "$source = [IO.File]::ReadAllText($env:UPDATER_LAUNCHER); $offset = $source.LastIndexOf('# GitHub bootstrap'); if ($offset -lt 0) { exit 1 }; & ([scriptblock]::Create($source.Substring($offset)))"
if errorlevel 1 goto install_failed
if exist "%updater%" goto installed
if not exist "%~dp0WindowsISO-Driver-Updater\Add-Drivers-to-Windows-ISO.cmd" goto install_failed
if not exist "%~dp0WindowsISO-Driver-Updater\WindowsISOupdater\tools\Update-ISO.ps1" goto install_failed
call "%~dp0WindowsISO-Driver-Updater\Add-Drivers-to-Windows-ISO.cmd" %*
if errorlevel 1 goto launch_failed
rem Leave the batch context before deleting the standalone file.
(goto) 2>nul & del /f /q "%~f0"

:launch_failed
echo The project was downloaded. Run its launcher to retry.
exit /b 1

:install_failed
echo Installation stopped. The original launcher is still here.
exit /b 1

:installed
if /i "%~1"=="-Console" goto console
if "%~1"=="" goto gui
start "" "%engine%" -NoProfile -STA -WindowStyle Hidden -File "%updater%" %*
exit /b %errorlevel%

:gui
rem The desktop session owns the window. Only WIM servicing requests elevation.
set "UPDATER_ENTRY=%updater%"
start "" "%engine%" -NoProfile -STA -WindowStyle Hidden -Command "try { & $env:UPDATER_ENTRY } catch { Add-Type -AssemblyName System.Windows.Forms; [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Windows ISO updater', 'OK', 'Error'); exit 1 }"
exit /b %errorlevel%

:console
"%engine%" -NoProfile -STA -File "%updater%" %*
set "result=%errorlevel%"
if not "%result%"=="0" echo Check the error above and the latest run in "%~dp0WindowsISOupdater\logs".
exit /b %result%

# GitHub bootstrap
$ErrorActionPreference = 'Stop'
$projectName = 'WindowsISO-Driver-Updater'
$launcher = [IO.FileInfo]::new($env:UPDATER_LAUNCHER)
$parent = $launcher.Directory
$destination = Join-Path $parent.FullName $projectName
$staging = Join-Path $parent.FullName ('.' + $projectName + '-' + [guid]::NewGuid().ToString('N'))
$created = $false

function Expand-UpdaterTools {
    param([string]$Project)
    $data = Join-Path $Project 'WindowsISOupdater'
    $archive = Join-Path $data 'tools.7z'
    $zip = Join-Path $data 'tools\7-Zip\7z.exe'
    if (-not [IO.File]::Exists($archive) -or -not [IO.File]::Exists($zip)) {
        throw 'The tools archive or portable 7-Zip is missing.'
    }
    Write-Host 'Unpacking the updater tools...'
    $expanded = Join-Path $staging 'expanded'
    & $zip x -y -bsp0 -bso0 "-o$expanded" $archive
    if ($LASTEXITCODE -ne 0) { throw '7-Zip could not unpack the tools archive.' }
    $tools = Join-Path $expanded 'tools'
    foreach ($name in 'Update-ISO.ps1','Invoke-Update.ps1','ProgressWindow.ps1','DISM\dism.exe','Oscdimg\oscdimg.exe') {
        if (-not [IO.File]::Exists((Join-Path $tools $name))) { throw "Missing tool in the archive: $name" }
    }
    # Publish the entry point last so a partial extraction cannot start the app.
    $target = Join-Path $data 'tools'
    foreach ($item in Get-ChildItem -LiteralPath $tools -Force) {
        if ($item.Name -eq 'Update-ISO.ps1') { continue }
        Move-Item -LiteralPath $item.FullName -Destination $target
    }
    Move-Item -LiteralPath (Join-Path $tools 'Update-ISO.ps1') -Destination $target
}

try {
    if ([IO.File]::Exists((Join-Path $parent.FullName 'WindowsISOupdater\tools.7z'))) {
        $null = [IO.Directory]::CreateDirectory($staging)
        $created = $true
        Expand-UpdaterTools -Project $parent.FullName
        exit 0
    }
    if ($parent.Name -eq $projectName -or [IO.Directory]::Exists((Join-Path $parent.FullName 'WindowsISOupdater'))) {
        throw 'This project is missing its updater script. Restore the project files before running it.'
    }
    if (Test-Path -LiteralPath $destination) {
        throw "A folder or file already exists at $destination. Use the launcher inside the existing project."
    }

    $null = [IO.Directory]::CreateDirectory($staging)
    $created = $true
    $archive = Join-Path $staging 'project.zip'
    $url = 'https://codeload.github.com/CyberLeito/WindowsISO-Driver-Updater/zip/refs/heads/main'
    Write-Host "Downloading $projectName from GitHub..."
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $client = [Net.WebClient]::new()
    try { $client.DownloadFile($url, $archive) }
    finally { $client.Dispose() }

    Write-Host 'Extracting the project and checking the required files...'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $staging)
    $project = Join-Path $staging "$projectName-main"
    if ([IO.File]::Exists((Join-Path $project 'WindowsISOupdater\tools.7z')) -and
        -not [IO.File]::Exists((Join-Path $project 'WindowsISOupdater\tools\Update-ISO.ps1'))) {
        Expand-UpdaterTools -Project $project
    }
    $required = @(
        'Add-Drivers-to-Windows-ISO.cmd'
        'WindowsISOupdater\drivers\drivers.7z'
        'WindowsISOupdater\tools\Update-ISO.ps1'
        'WindowsISOupdater\tools\Invoke-Update.ps1'
        'WindowsISOupdater\tools\ProgressWindow.ps1'
        'WindowsISOupdater\tools\Build-Image.ps1'
        'WindowsISOupdater\tools\DriverArchive.ps1'
        'WindowsISOupdater\tools\DriverCatalog.ps1'
        'WindowsISOupdater\tools\DriverModels.csv'
        'WindowsISOupdater\tools\DriverPicker.ps1'
        'WindowsISOupdater\tools\DriverSet.ps1'
        'WindowsISOupdater\tools\ImageHelpers.ps1'
        'WindowsISOupdater\tools\ImportDrivers.ps1'
        'WindowsISOupdater\tools\InfReader.ps1'
        'WindowsISOupdater\tools\Recovery.ps1'
        'WindowsISOupdater\tools\Test-IsoBootCatalog.ps1'
        'WindowsISOupdater\tools\TimedOperations.ps1'
        'WindowsISOupdater\tools\7-Zip\7z.exe'
        'WindowsISOupdater\tools\7-Zip\7z.dll'
        'WindowsISOupdater\tools\DISM\dism.exe'
        'WindowsISOupdater\tools\DISM\dismapi.dll'
        'WindowsISOupdater\tools\DISM\dismcore.dll'
        'WindowsISOupdater\tools\DISM\wimgapi.dll'
        'WindowsISOupdater\tools\DISM\wimprovider.dll'
        'WindowsISOupdater\tools\DISM\Dism.psd1'
        'WindowsISOupdater\tools\DISM\Dism.psm1'
        'WindowsISOupdater\tools\DISM\Microsoft.Dism.PowerShell.dll'
        'WindowsISOupdater\tools\DISM\en-us\dism.exe.mui'
        'WindowsISOupdater\tools\Oscdimg\oscdimg.exe'
    )
    foreach ($name in $required) {
        $file = [IO.FileInfo]::new((Join-Path $project $name))
        if (-not $file.Exists -or $file.Length -eq 0) { throw "Missing or empty file in the download: $name" }
    }

    foreach ($name in 'ISO','Output','DownloadedDrivers','WindowsISOupdater\logs','WindowsISOupdater\work','WindowsISOupdater\settings') {
        $null = [IO.Directory]::CreateDirectory((Join-Path $project $name))
    }

    # Publish only a complete project. Keep the launcher supplied by GitHub.
    [IO.Directory]::Move($project, $destination)
    Write-Host "Installed in $destination"
    Write-Host 'Opening the Windows ISO updater...'
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
} finally {
    if ($created -and [IO.Directory]::Exists($staging)) {
        $temp = [IO.DirectoryInfo]::new($staging)
        if ($temp.Parent.FullName -eq $parent.FullName -and $temp.Name -match '^\.WindowsISO-Driver-Updater-[a-f0-9]{32}$') {
            [IO.Directory]::Delete($temp.FullName, $true)
        }
    }
}
exit 0
