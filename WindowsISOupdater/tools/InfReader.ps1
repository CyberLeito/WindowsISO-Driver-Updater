function Get-InfLines([string]$Body, [switch]$DirectivesOnly) {
    # Use .NET's multiline scanner to avoid iterating thousands of irrelevant AddReg
    # entries and localization lines in large signed graphics/network INFs.
    $sourceLines = if ($DirectivesOnly) {
        [regex]::Matches($Body, '(?im)^[\t ]*(?:Include|Needs|CopyINF|AddService|Dependencies|ServiceBinary|CopyFiles|UmdfService|KmdfService|UmdfLibraryVersion|KmdfLibraryVersion|ComponentIDs|AddSoftware)[\t ]*=[^\r\n]*') | ForEach-Object Value
    } else { $Body -split '\r?\n' }
    foreach ($sourceLine in $sourceLines) {
        $line = $sourceLine.Trim()
        if (-not $line -or $line.StartsWith(';')) { continue }
        if ($line.Contains(';')) { $line = [regex]::Match($line, '^(?:"[^"]*"|[^";])*').Value.Trim() }
        if ($line) { $line }
    }
}

function Get-InfSections([string]$Path) {
    $sections = @{}
    $rawSections = @{}
    $fullSections = @{}
    $contents = Get-Content -LiteralPath $Path -Raw
    if (-not $contents) { return $sections }
    $contents = $contents -replace '\\[\t ]*\r?\n', ''
    $headers = [regex]::Matches($contents, '(?m)^[\t ]*\[([^\]\r\n]+)\][\t ]*(?:;[^\r\n]*)?\r?$')
    for ($index = 0; $index -lt $headers.Count; $index++) {
        $header = $headers[$index]
        $name = $header.Groups[1].Value.Trim()
        $start = $header.Index + $header.Length
        $end = if ($index + 1 -lt $headers.Count) { $headers[$index + 1].Index } else { $contents.Length }
        $body = $contents.Substring($start, $end - $start)
        if (-not $rawSections.ContainsKey($name)) {
            $rawSections[$name] = [System.Collections.Generic.List[string]]::new()
            $sections[$name] = [System.Collections.Generic.List[string]]::new()
        }
        $rawSections[$name].Add($body)
        $complete = $name -match '^(?i)(Version|Manufacturer|Strings(?:\.0409)?|SourceDisks(?:Names|Files)(?:\.(?:NT)?amd64)?)$'
        if ($complete) { $fullSections[$name] = $true }
        foreach ($line in @(Get-InfLines $body -DirectivesOnly:(-not $complete))) { $sections[$name].Add($line) }
    }

    # Manufacturer declares which sections contain hardware model mappings.
    # CopyFiles directives declare which other sections contain file-list entries.
    # Read those full sections after resolving the INF's string substitutions.
    $strings = Get-InfStrings $sections
    $requiredSections = @{}
    foreach ($line in $sections['Manufacturer']) {
        $pair = $line -split '=', 2
        if ($pair.Count -ne 2) { continue }
        $fields = @(Split-InfValues (Resolve-InfString $pair[1] $strings))
        if (-not $fields.Count) { continue }
        $requiredSections[$fields[0]] = $true
        if ($fields.Count -gt 1) {
            foreach ($decoration in $fields[1..($fields.Count - 1)]) { $requiredSections[($fields[0] + '.' + $decoration)] = $true }
        }
    }
    foreach ($section in $sections.Keys) {
        if (-not $sections[$section].Count) { continue }
        foreach ($value in @(Get-Assignments $sections $section 'CopyFiles')) {
            foreach ($field in @(Split-InfValues (Resolve-InfString $value $strings))) {
                if ($field -and -not $field.StartsWith('@')) { $requiredSections[$field] = $true }
            }
        }
    }
    foreach ($name in $requiredSections.Keys) {
        if ($fullSections.ContainsKey($name) -or -not $rawSections.ContainsKey($name)) { continue }
        $sections[$name].Clear()
        foreach ($body in $rawSections[$name]) {
            foreach ($line in @(Get-InfLines $body)) { $sections[$name].Add($line) }
        }
    }
    return $sections
}

function Get-Assignments($Sections, [string]$Section, [string]$Key) {
    foreach ($line in $Sections[$Section]) {
        $pair = $line -split '=', 2
        if ($pair.Count -eq 2 -and $pair[0].Trim() -ieq $Key) { $pair[1].Trim() }
    }
}

function Split-InfValues([string]$Value) {
    # INF field separators are commas outside quoted strings.
    if (-not $Value) { return }
    if ($Value.IndexOf('"') -lt 0) {
        foreach ($field in $Value.Split(',')) { $field.Trim() }
        return
    }
    foreach ($field in [regex]::Split($Value, ',(?=(?:[^"]*"[^"]*")*[^"]*$)')) {
        $field.Trim().Trim('"')
    }
}

function Resolve-InfString([string]$Value, $Strings) {
    if (-not $Value) { return '' }
    $Value = $Value.Trim('"')
    if ($Value.IndexOf('%') -lt 0) { return $Value }
    if ($Value[0] -eq '%' -and $Value[$Value.Length - 1] -eq '%' -and $Value.IndexOf('%', 1) -eq $Value.Length - 1) {
        $key = $Value.Substring(1, $Value.Length - 2)
        if ($Strings.ContainsKey($key)) { return $Strings[$key] }
        return $Value
    }
    [regex]::Replace($Value, '%([^%]+)%', {
        param($match)
        if ($Strings.ContainsKey($match.Groups[1].Value)) { $Strings[$match.Groups[1].Value] } else { $match.Value }
    })
}

function Get-InfStrings($Sections) {
    $strings = @{}
    foreach ($section in @('Strings', 'Strings.0409')) {
        foreach ($line in $Sections[$section]) {
            $pair = $line -split '=', 2
            if ($pair.Count -eq 2) { $strings[$pair[0].Trim()] = $pair[1].Trim().Trim('"') }
        }
    }
    return $strings
}
