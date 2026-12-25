#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$IsoPath,
    [Parameter(Mandatory)][string]$ReferenceDirectory,
    [switch]$SelectUefi
)
$ErrorActionPreference = 'Stop'
if ($SelectUefi) {
    # Only the two-variant case needs the catalog to preserve the boot prompt.
    $candidates = @('efi\microsoft\boot\efisys.bin','efi\microsoft\boot\efisys_noprompt.bin' |
        Where-Object { [IO.File]::Exists((Join-Path $ReferenceDirectory $_)) })
    if (-not $candidates.Count) { throw 'Missing UEFI boot image.' }
    if ($candidates.Count -eq 1) { return $candidates[0] }
}
$iso = (Get-Item -LiteralPath $IsoPath).FullName
$stream = [IO.File]::OpenRead($iso)
function Read-ImageBytes([long]$Offset, [int]$Length) {
    if ($Offset -lt 0 -or $Length -le 0 -or $Offset + $Length -gt $stream.Length) { throw 'Boot record is outside the ISO.' }
    $stream.Position = $Offset
    $buffer = [byte[]]::new($Length)
    $read = 0
    while ($read -lt $Length) {
        $count = $stream.Read($buffer,$read,$Length-$read)
        if (-not $count) { throw 'Unexpected end of ISO while reading boot data.' }
        $read += $count
    }
    return ,$buffer
}
try {
    $catalogLba = 0
    foreach ($sector in 16..63) {
        $descriptor = Read-ImageBytes ($sector*2048) 2048
        if ([Text.Encoding]::ASCII.GetString($descriptor,1,5) -ne 'CD001') { continue }
        if ($descriptor[0] -eq 255) { break }
        if ($descriptor[0] -eq 0 -and [Text.Encoding]::ASCII.GetString($descriptor,7,23) -eq 'EL TORITO SPECIFICATION') {
            $catalogLba = [BitConverter]::ToUInt32($descriptor,71)
            break
        }
    }
    if (-not $catalogLba) { throw 'No El Torito boot catalog found.' }
    $catalog = Read-ImageBytes ([long]$catalogLba*2048) 2048
    $checksum = 0
    foreach ($offset in 0..15) { $checksum += [BitConverter]::ToUInt16($catalog,$offset*2) }
    if ($catalog[0] -ne 1 -or $catalog[1] -ne 0 -or $catalog[30] -ne 0x55 -or $catalog[31] -ne 0xAA -or ($checksum -band 0xFFFF) -ne 0) {
        throw 'Invalid BIOS validation entry or boot catalog checksum.'
    }
    $entries = @(@{Platform='BIOS';Offset=32;Reference='boot\etfsboot.com'})
    $position = 64
    while ($position -le 2016 -and $catalog[$position] -in 0x90,0x91) {
        $final = $catalog[$position] -eq 0x91
        $platform = $catalog[$position+1]
        $count = [BitConverter]::ToUInt16($catalog,$position+2)
        $position += 32
        if ($position + 32*$count -gt $catalog.Length) { throw 'Boot catalog section exceeds its available entries.' }
        for ($index=0;$index -lt $count;$index++) {
            if ($platform -eq 0xEF -and $catalog[$position] -eq 0x88) {
                $entries += @{Platform='UEFI';Offset=$position;Reference='efi\microsoft\boot\efisys.bin'}
            }
            $position += 32
        }
        if ($final) { break }
    }
    if (@($entries | Where-Object Platform -eq 'UEFI').Count -ne 1) { throw 'Expected one bootable UEFI entry.' }
    $results = foreach ($entry in $entries) {
        if ($SelectUefi -and $entry.Platform -eq 'BIOS') { continue }
        $offset = $entry.Offset
        if ($catalog[$offset] -ne 0x88 -or $catalog[$offset+1] -ne 0) { throw "Invalid $($entry.Platform) boot entry." }
        $lba = [BitConverter]::ToUInt32($catalog,$offset+8)
        $sectors = [BitConverter]::ToUInt16($catalog,$offset+6)
        if ($entry.Platform -eq 'UEFI' -and -not [IO.File]::Exists((Join-Path $ReferenceDirectory $entry.Reference))) {
            $entry.Reference = 'efi\microsoft\boot\efisys_noprompt.bin'
        }
        $reference = Get-Item -LiteralPath (Join-Path $ReferenceDirectory $entry.Reference)
        if ($entry.Platform -eq 'BIOS' -and $sectors*512 -ne $reference.Length) { throw 'BIOS boot image length differs from the original.' }
        # EFI entries can declare only the initial load sector, so hash the
        # entire FAT boot image using the reference file's actual length.
        $bytes = Read-ImageBytes ([long]$lba*2048) ([int]$reference.Length)
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $digest = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','') } finally { $sha.Dispose() }
        if ($entry.Platform -eq 'UEFI' -and $digest -ne (Get-FileHash -LiteralPath $reference.FullName).Hash) {
            $alternate = Join-Path $ReferenceDirectory 'efi\microsoft\boot\efisys_noprompt.bin'
            if (Test-Path -LiteralPath $alternate -PathType Leaf) {
                $reference = Get-Item -LiteralPath $alternate
                $entry.Reference = 'efi\microsoft\boot\efisys_noprompt.bin'
                $bytes = Read-ImageBytes ([long]$lba*2048) ([int]$reference.Length)
                $sha = [Security.Cryptography.SHA256]::Create()
                try { $digest = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-','') } finally { $sha.Dispose() }
            }
        }
        if ($digest -ne (Get-FileHash -LiteralPath $reference.FullName -Algorithm SHA256).Hash) { throw "$($entry.Platform) boot image differs from the original $($entry.Reference)." }
        if ($SelectUefi) { return $entry.Reference }
        [pscustomobject]@{Iso=$iso;Platform=$entry.Platform;BootFile=$entry.Reference;CatalogLBA=$catalogLba;ImageLBA=$lba;ImageBytes=$reference.Length;SHA256=$digest;Status='Verified'}
    }
    $results
} finally { $stream.Dispose() }
