function Assert-MicrosoftTool {
    param([string]$Path)
    if (-not [IO.File]::Exists($Path)) {
        throw "Missing bundled tool $Path. Restore the project's WindowsISOupdater\tools folder."
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "Invalid Microsoft tool signature: $Path"
    }
}

function Assert-CompatibleDism {
    param([version]$DismVersion, [int]$MaxBuild)
    # The patched 26100 tools service the shared Windows 11 24H2, 25H2 and 26H2 baseline.
    if ($MaxBuild -in @(26100,26200,26300)) {
        if ($DismVersion.Build -eq 26100 -and $DismVersion.Revision -ge 9457) { return }
        throw "Windows 11 build $MaxBuild requires the bundled DISM 10.0.26100.9457 or a later revision of that build. Found $DismVersion."
    }
    if ($DismVersion.Build -lt $MaxBuild) {
        throw "Bundled DISM build $($DismVersion.Build) is older than image build $MaxBuild."
    }
}

function Get-WimMetadata {
    param([string]$Path)
    # Read the WIM XML resource directly, including ESD images, without mounting a WIM.
    $stream = [IO.File]::OpenRead($Path)
    $reader = [IO.BinaryReader]::new($stream)
    try {
        $header = $reader.ReadBytes(148)
        if ($header.Length -ne 148 -or [Text.Encoding]::ASCII.GetString($header,0,5) -ne 'MSWIM') {
            throw "Invalid WIM header: $Path"
        }
        $packed = [BitConverter]::ToUInt64($header,72) -band 0x00FFFFFFFFFFFFFFL
        $offset = [BitConverter]::ToUInt64($header,80)
        $size = [BitConverter]::ToUInt64($header,88)
        if ($packed -ne $size -or $size -eq 0 -or $size -gt 16MB -or $offset + $size -gt $stream.Length) {
            throw "Invalid or unsupported WIM metadata: $Path"
        }
        $stream.Position = [long]$offset
        $bytes = $reader.ReadBytes([int]$size)
        if ($bytes.Length -ne $size) { throw "Incomplete image metadata: $Path" }
    } finally {
        $reader.Dispose()
    }
    $xml = [xml]::new()
    $xml.XmlResolver = $null
    $xml.LoadXml([Text.Encoding]::Unicode.GetString($bytes).Trim([char]0xFEFF,[char]0))
    $images = @($xml.WIM.IMAGE)
    if (-not $images.Count) { throw "No image indexes found in $Path." }
    foreach ($image in $images) {
        $windows = $image.WINDOWS
        $version = $windows.VERSION
        if ($windows.ARCH -ne '9' -or $version.MAJOR -ne '10' -or [int]$version.BUILD -lt 22000) {
            throw "Expected Windows 11 x64 media. Unsupported image $($image.INDEX) in $Path."
        }
        [pscustomobject]@{
            Index = [int]$image.INDEX
            Name = [string]$image.NAME
            Edition = [string]$windows.EDITIONID
            Architecture = 'amd64'
            Build = [int]$version.BUILD
            Version = "$($version.MAJOR).$($version.MINOR).$($version.BUILD).$($version.SPBUILD)"
        }
    }
}

function Clear-WritableFile {
    param([string]$Path)
    $file = Get-Item -LiteralPath $Path
    if ($file.IsReadOnly) { $file.IsReadOnly = $false }
}

function Remove-PrivateStage {
    param([string]$Stage,[string]$StageParent)
    $parentItem = Get-Item -LiteralPath $StageParent
    $stageItem = Get-Item -LiteralPath $Stage
    $base = $parentItem.FullName.TrimEnd('\') + '\'
    $resolved = $stageItem.FullName
    if (!$resolved.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path $resolved -Leaf) -notmatch '^(Stage|Pack)-\d{8}-\d{6}-[0-9a-f]{8}$' -or
        (Split-Path $resolved -Parent).TrimEnd('\') -ne $base.TrimEnd('\') -or
        ($parentItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -or ($stageItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing to remove an unexpected staging path: $resolved"
    }
    if (Get-ChildItem -LiteralPath $resolved -Recurse -Force -Attributes ReparsePoint -ErrorAction Stop) {
        throw "Unexpected link inside the staging directory $resolved."
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction Stop
    if ([IO.Directory]::Exists($resolved)) { throw "The staging directory remains at $resolved." }
}

function Remove-EmptyWorkFolder {
    param([string]$Path)
    if (-not [IO.Directory]::Exists($Path)) { return }
    $folder = Get-Item -LiteralPath $Path -Force
    if ($folder.FullName -ne (Join-Path $Root 'work') -or $folder.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Unexpected working directory $Path."
    }
    if ([IO.Directory]::GetFileSystemEntries($folder.FullName).Count) { return }
    # Non-recursive deletion also protects files created after the empty check.
    try {
        [IO.Directory]::Delete($folder.FullName,$false)
        Write-Status 'Removed the empty work folder.'
    } catch [IO.IOException] {
        Write-Status "The work folder could not be removed. $($_.Exception.Message)"
    }
}
