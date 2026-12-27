function Get-SelectionPath {
    param([string]$Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    Join-Path $Root "settings\$sid.json"
}

function Get-ExcludedDrivers {
    param([string]$Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    $path = Get-SelectionPath -Sid $Sid
    if ([IO.File]::Exists($path)) {
        $settings = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $settings.Excluded
    }
}

function Save-ExcludedDrivers {
    param([string[]]$Excluded)
    $path = Get-SelectionPath
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $temp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    $json = @{Excluded = @($Excluded)} | ConvertTo-Json
    [IO.File]::WriteAllText($temp,$json,[Text.Encoding]::UTF8)
    if ([IO.File]::Exists($path)) {
        [IO.File]::Replace($temp,$path,[System.Management.Automation.Language.NullString]::Value)
    } else { [IO.File]::Move($temp,$path) }
}

function Get-DriverFamily {
    param($Driver,[string]$Model)
    $name = [IO.Path]::GetFileNameWithoutExtension($Driver.InfPath)
    $platform = if ($Model) { $Model } else { $Driver.Provider }
    $purpose = switch ($Driver.Class) {
        'SCSIAdapter' { 'storage controller' }
        'HDC' { 'SATA / AHCI' }
        'SDHost' { 'SD card controller' }
        'DiskDrive' { 'disk' }
        'StorageVolume' { 'storage volume' }
        default { $Driver.Class }
    }
    if ($Driver.AMDGroup) {
        $purpose = 'RAID'
        $platform = switch -Regex ($Driver.Id) {
            'am4' { 'AMD AM4'; break }
            '9-3-3-(245|291)' { 'AMD AM5 / Threadripper'; break }
            '9-3-2-255' { 'AMD Ryzen / Threadripper'; break }
            default { if ($Model) { $Model } else { 'AMD' } }
        }
    } elseif ($name -match '^iaStor(AC|VD(?:21)?)$|^iaAHCIC$') {
        $purpose = 'RST'
        $platform = switch -Regex ($Driver.DriverVersion) {
            '^17\.11\.' { 'Intel 8th/9th Gen'; break }
            '^18\.7\.' { 'Intel 11th Gen'; break }
            '^19\.5\.' { 'Intel 11th-13th Gen'; break }
            '^20\.2\.' { 'Intel 12th-15th Gen'; break }
            '^21\.' { 'Intel Core Ultra'; break }
            default { 'Intel' }
        }
    } elseif ($name -match '^ia(VROC|Stor[BEST]|AHCIB?)$') {
        $platform = 'Intel'
        $purpose = 'VROC / RAID'
    } elseif ($name -eq 'SmartPqi') {
        $purpose = 'SmartPQI RAID'
    } elseif ($name -eq 'bhtpcrdr') {
        $purpose = 'SD / MMC card reader'
    } elseif ($name -match 'NVMe|NVMExpress') {
        $purpose = 'NVMe storage'
    } elseif ($name -match 'RAID') {
        $purpose = 'RAID'
    } elseif ($name -match 'VMD|RST') {
        $purpose = 'RST / VMD'
    }
    if ($Driver.Id -in 'Dell-WinPE11-A11','OEM-HP-WINPE11-340') {
        $platform = if ($Driver.Id -like 'Dell*') { 'Dell PCs' } else { 'HP PCs' }
    }
    if (-not $platform) { $platform = 'Windows x64' }
    [pscustomobject]@{Platform=$platform; Purpose=$purpose; Key="$purpose for $platform"}
}

function Format-DriverFamily {
    param($Family,[int]$Count)
    $noun = if ($Count -eq 1) { 'driver' } else { 'drivers' }
    "$Count $($Family.Purpose) $noun for $($Family.Platform)"
}

function Get-DriverCatalog {
    param([object[]]$Drivers)
    $items = foreach ($group in $Drivers | Group-Object SelectionKey) {
        $family = $group.Group[0].Family
        $count = @($group.Group.Hash | Sort-Object -Unique).Count
        $label = Format-DriverFamily -Family $family -Count $count
        $search = "$label $($group.Group.Provider -join ' ') $($group.Group.DriverVersion -join ' ') $($group.Group.InfPath -join ' ')"
        if ($family.Purpose -eq 'RST') { $search += ' RAID AHCI VMD' }
        if ($family.Platform -eq 'Intel 8th/9th Gen') { $search += ' Intel 8th Gen Intel 9th Gen' }
        [pscustomobject]@{
            Key = $group.Name
            Label = $label
            Search = $search
        }
    }
    $items | Sort-Object Key
}

function Write-ImageDriverReport {
    param([object[]]$Plan)
    $included = foreach ($item in $Plan) {
        "$($item.Image).wim index $($item.Index) - $($item.Name)"
        if ($item.Drivers.Count) {
            foreach ($group in Get-DriverCatalog -Drivers $item.Drivers) { $group.Label }
        } else { 'No drivers added.' }
        ''
    }
    [IO.File]::WriteAllLines("$RunLogPath\IncludedDrivers.txt",[string[]]$included,[Text.Encoding]::UTF8)
    $included
}

function Write-DriverList {
    param([object[]]$Catalog,[string]$Path)
    [IO.File]::WriteAllLines($Path,[string[]]$Catalog.Label,[Text.Encoding]::UTF8)
}
