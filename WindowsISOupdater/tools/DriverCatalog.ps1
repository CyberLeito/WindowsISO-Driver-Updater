function Get-SelectionPath {
    param([string]$Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    Join-Path $Root "settings\$sid.json"
}

function Get-SelectedDriverKeys {
    param([object[]]$Catalog,[string]$Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    $path = Get-SelectionPath -Sid $Sid
    $settings = if ([IO.File]::Exists($path)) { Get-Content -LiteralPath $path -Raw | ConvertFrom-Json }
    if ($settings -and $settings.PSObject.Properties['Selected']) {
        $selected = @($Catalog | Where-Object { $_.Key -in $settings.Selected })
        if ($selected.Count) {
            foreach ($group in $selected | Group-Object Slot) {
                if ($group.Count -gt 1) { throw "Choose one driver package for $($group.Name)." }
            }
            return $selected.Key
        }
    }

    # Older settings listed exclusions from an all-selected catalog.
    $excluded = if ($settings -and $settings.PSObject.Properties['Excluded']) { $settings.Excluded }
    foreach ($item in $Catalog) {
        if ($item.Default -and $item.LegacyKey -notin $excluded) { $item.Key }
    }
}

function Save-SelectedDriverKeys {
    param([string[]]$Selected)
    $path = Get-SelectionPath
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $temp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    $json = @{Selected = @($Selected)} | ConvertTo-Json
    [IO.File]::WriteAllText($temp,$json,[Text.Encoding]::UTF8)
    if ([IO.File]::Exists($path)) {
        [IO.File]::Replace($temp,$path,[System.Management.Automation.Language.NullString]::Value)
    } else { [IO.File]::Move($temp,$path) }
}

function Get-DriverFamily {
    param($Driver,[string]$Model)
    $name = [IO.Path]::GetFileNameWithoutExtension($Driver.InfPath)
    $version = $Driver.DriverVersion
    $platform = if ($Model) { $Model } else { $Driver.Provider }
    $default = $false
    $legacyKey = ''
    $source = $Driver.Id
    if ($Driver.AMDGroup) {
        $slot = 'AMD RAID'
        $purpose = 'AMD RAID'
        if ($Driver.Id -eq 'amd-raid-am4-asus') { $purpose = 'AMD AM4 SATA RAID' }
        $source = $Driver.AMDGroup
    } elseif ($name -in 'iaStorVD','iaStorVD21') {
        $slot = if ($name -eq 'iaStorVD21') { 'Intel VMD 21' } else { 'Intel VMD' }
        $purpose = 'Intel RST / VMD'
        $generation = switch -Regex ($version) {
            '^18\.7\.' { '11th Gen' }
            '^19\.5\.' { '11th-13th Gen' }
            '^20\.2\.' { '12th-15th Gen' }
            '^21\.' { 'Core Ultra' }
        }
        if ($Driver.Id -eq 'OEM-HP-WINPE11-340' -and $version -eq '20.2.4.1019') {
            # This INF covers all six iaStorVD IDs in the reviewed pack, including 9A0B.
            $generation = '11th-15th Gen'
            $default = $true
            $legacyKey = 'RST for HP PCs'
        } elseif ($Driver.Id -eq 'OEM-DELL-RST2110' -and $version -eq '21.1.0.1006') {
            $default = $true
            $legacyKey = 'RST for Intel Core Ultra'
        }
        if ($generation) { $purpose += " $generation" }
    } elseif ($name -eq 'iaStorAC') {
        $slot = 'Intel RST RAID'
        $purpose = 'Intel RST RAID / NVMe'
    } elseif ($name -in 'iaVROC','iaStorB','iaStorT') {
        $slot = 'Intel VROC'
        $purpose = 'Intel VROC / RAID'
    } elseif ($name -eq 'iaStorS') {
        $slot = 'Intel SAS'
        $purpose = 'Intel SAS'
    } elseif ($name -eq 'SmartPqi') {
        $slot = 'SmartPQI'
        $purpose = 'SmartPQI RAID'
    } else {
        $slot = $name
        $purpose = "$name storage"
    }
    if ($Driver.Category -eq 'Downloaded') { $platform = "$($Driver.Provider) (download)" }
    if (-not $platform) { $platform = 'Windows x64' }
    [pscustomobject]@{
        Platform = $platform
        Purpose = $purpose
        Version = $version
        Slot = $slot
        Key = "$slot|$source|$version"
        Default = $default
        LegacyKey = $legacyKey
    }
}

function Format-DriverFamily {
    param($Family,[int]$Count)
    $noun = if ($Count -eq 1) { 'driver' } else { 'drivers' }
    "$Count $($Family.Purpose) $noun for $($Family.Platform) ($($Family.Version))"
}

function Get-DriverCatalog {
    param([object[]]$Drivers)
    $items = foreach ($group in $Drivers | Group-Object SelectionKey) {
        $family = $group.Group[0].Family
        $count = @($group.Group.Hash | Sort-Object -Unique).Count
        $label = Format-DriverFamily -Family $family -Count $count
        $search = "$label $($group.Group.Provider -join ' ') $($group.Group.InfPath -join ' ')"
        if ($family.Platform -like '*8th/9th Gen*') { $search += ' Intel 8th Gen Intel 9th Gen' }
        if ($family.Purpose -like '*11th-15th Gen*') { $search += ' Intel 11th Gen Intel 12th Gen Intel 13th Gen Intel 14th Gen Intel 15th Gen' }
        [pscustomobject]@{
            Key = $group.Name
            Slot = $family.Slot
            Default = $family.Default
            LegacyKey = $family.LegacyKey
            Label = $label
            Search = $search
        }
    }
    $items | Sort-Object @{Expression='Default';Descending=$true},Slot,Label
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
    $lines = foreach ($item in $Catalog) {
        $status = if ($item.Default) { 'Default' } else { 'Optional' }
        "[$status] $($item.Label)"
    }
    [IO.File]::WriteAllLines($Path,[string[]]$lines,[Text.Encoding]::UTF8)
}
