#Requires -Version 5.1
<#
.SYNOPSIS
    Verify every image in the portable Ventoy library.

.DESCRIPTION
    Recomputes hashes and compares them with the reference checksums stored in
    Checksums\, which download.ps1 fills from the official upstream checksum
    files. Manually supplied images (security and forensics labs) are verified
    the same way once a reference exists.

    All paths come from $PSScriptRoot, so the library can be moved to the
    Ventoy drive without edits.

.PARAMETER Only
    One or more item ids (or unique id / name fragments) from manifest.json.

.PARAMETER Quick
    Do not hash the images. Only report presence, size and whether a reference
    checksum exists.

.PARAMETER Record
    For images that have no reference checksum yet, compute a SHA-256 and store
    it in Checksums\<id>.sha256. Self-recorded values protect against later
    corruption but do not prove who published the file. Also rescans the
    Checksums folder for checksum files you dropped in by hand.

.EXAMPLE
    .\verify.ps1 -Quick

.EXAMPLE
    .\verify.ps1 -Only kali-linux-live -Record
#>
[CmdletBinding()]
param(
    [string[]]$Only,
    [switch]$Quick,
    [switch]$Record
)

$ErrorActionPreference = 'Stop'

$ScriptsDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptsDir)) { $ScriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$LibraryRoot = Split-Path -Parent $ScriptsDir
$ManifestPath = Join-Path $ScriptsDir 'manifest.json'
$ChecksumDir = Join-Path $LibraryRoot 'Checksums'
$LogDir = Join-Path $LibraryRoot 'Logs'
$LogPath = Join-Path $LogDir 'verify.log'

foreach ($dir in @($ChecksumDir, $LogDir)) {
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
}

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch { }
}

function Join-RootPath {
    param([string]$Root, [string]$Relative)
    $path = $Root
    foreach ($segment in ($Relative -split '[\\/]')) {
        if ($segment) { $path = Join-Path -Path $path -ChildPath $segment }
    }
    return $path
}

function Get-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Format-Bytes {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Read-ChecksumReference {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $hash = $null
    $fileName = $null
    $covers = $null
    foreach ($rawLine in (Get-Content -LiteralPath $Path)) {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0) { continue }
        if ($line -match '^#\s*covers:\s*(.+)$') { $covers = $Matches[1].Trim(); continue }
        if ($line.StartsWith('#')) { continue }
        if ($line -notmatch '^([0-9A-Fa-f]{32,128})\s+\*?\s*(.*)$') { continue }
        $hash = $Matches[1].ToLowerInvariant()
        $fileName = $Matches[2].Trim()
        break
    }
    if ([string]::IsNullOrEmpty($hash)) { return $null }
    $algorithm = 'SHA256'
    if ($hash.Length -eq 128) { $algorithm = 'SHA512' }
    elseif ($hash.Length -eq 40) { $algorithm = 'SHA1' }
    elseif ($hash.Length -eq 32) { $algorithm = 'MD5' }
    return [pscustomobject]@{ Hash = $hash; Algorithm = $algorithm; FileName = $fileName; Path = $Path; Covers = $covers }
}

function Get-ReferencePath {
    param([string]$Id)
    foreach ($extension in @('sha256', 'sha512', 'sha1', 'md5')) {
        $candidate = Join-Path $ChecksumDir ('{0}.{1}' -f $Id, $extension)
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

function Save-Reference {
    param($Item, [string]$Hash, [string]$Algorithm, [string]$Source)
    $extension = 'sha256'
    if ($Algorithm -eq 'SHA512') { $extension = 'sha512' }
    $path = Join-Path $ChecksumDir ('{0}.{1}' -f $Item.id, $extension)
    $fileName = [IO.Path]::GetFileName([string]$Item.isoPath)
    $lines = @(
        ('# id: {0}' -f $Item.id),
        ('# name: {0}' -f $Item.name),
        ('# source: {0}' -f $Source),
        ('# recorded: {0}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')),
        ('# algorithm: {0}' -f $Algorithm.ToLowerInvariant()),
        ('{0} *{1}' -f $Hash.ToLowerInvariant(), $fileName)
    )
    Set-Content -LiteralPath $path -Value $lines -Encoding UTF8
    Write-Log ('recorded self-computed {0} for {1} in {2}' -f $Algorithm, $Item.id, $path)
}

if (-not (Test-Path -LiteralPath $ManifestPath)) { throw ('manifest not found: {0}' -f $ManifestPath) }
$manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
$items = @($manifest.items)

if ($Only -and $Only.Count -gt 0) {
    $selected = @()
    foreach ($needle in $Only) {
        foreach ($candidate in ($needle -split ',')) {
            $term = $candidate.Trim()
            if ($term.Length -eq 0) { continue }
            $match = @($items | Where-Object { $_.id -eq $term })
            if ($match.Count -eq 0) {
                $match = @($items | Where-Object { $_.id -like ('*' + $term + '*') -or $_.name -like ('*' + $term + '*') })
            }
            foreach ($entry in $match) { $selected += $entry }
        }
    }
    $items = @($selected | Sort-Object id -Unique)
    if ($items.Count -eq 0) { throw 'no manifest items matched the given filters' }
}

Write-Host ''
Write-Host ('Verifying library: {0}' -f $LibraryRoot) -ForegroundColor Cyan
if ($Quick) { Write-Host 'Quick mode: images are not hashed.' -ForegroundColor DarkGray }
Write-Host ''

$results = @()
$pass = 0
$fail = 0
$missing = 0
$noref = 0

foreach ($item in $items) {
    $id = [string]$item.id
    $relative = [string]$item.isoPath
    $path = Join-RootPath -Root $LibraryRoot -Relative $relative
    $present = Test-Path -LiteralPath $path
    $size = [long]0
    if ($present) { $size = (Get-Item -LiteralPath $path).Length }

    $referencePath = Get-ReferencePath -Id $id
    $reference = $null
    if ($referencePath) { $reference = Read-ChecksumReference -Path $referencePath }

    $state = 'MISSING'
    $detail = ''
    $actual = $null

    if (-not $present) {
        $state = 'MISSING'
        $detail = 'image not present'
        $missing++
    } elseif ($Quick) {
        if ($reference) {
            $state = 'PRESENT'
            $detail = ('{0}, reference {1} available' -f (Format-Bytes $size), $reference.Algorithm.ToLowerInvariant())
            $pass++
        } else {
            $state = 'NO-REFERENCE'
            $detail = ('{0}, no checksum reference' -f (Format-Bytes $size))
            $noref++
        }
    } elseif (-not $reference) {
        if ($Record) {
            $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
            Save-Reference -Item $item -Hash $actual -Algorithm 'SHA256' -Source 'self-recorded by verify.ps1 -Record'
            $state = 'RECORDED'
            $detail = ('SHA-256 recorded ({0})' -f (Format-Bytes $size))
            $pass++
        } else {
            $state = 'NO-REFERENCE'
            $detail = ('{0}, no checksum reference - run verify.ps1 -Record after checking the source' -f (Format-Bytes $size))
            $noref++
        }
    } else {
        Write-Host ('Hashing {0} ({1})...' -f $id, (Format-Bytes $size)) -ForegroundColor DarkGray
        $actual = (Get-FileHash -LiteralPath $path -Algorithm $reference.Algorithm).Hash.ToLowerInvariant()
        if ($actual -eq $reference.Hash) {
            $state = 'PASS'
            $detail = ('{0} {1} matches {2}' -f $reference.Algorithm, $actual.Substring(0, 16), [IO.Path]::GetFileName($reference.Path))
            if ($reference.Covers) { $detail = $detail + ' (recorded at extraction)' }
            $pass++
        } else {
            $state = 'FAIL'
            $detail = ('expected {0}, got {1}' -f $reference.Hash, $actual)
            $fail++
        }
    }

    $results += [pscustomobject]@{
        Id = $id; Name = [string]$item.name; Category = [string]$item.category
        State = $state; Path = $relative; SizeBytes = $size; Detail = $detail
        Hash = $actual
    }
}

foreach ($row in $results) {
    $color = 'Gray'
    if ($row.State -eq 'PASS' -or $row.State -eq 'RECORDED') { $color = 'Green' }
    if ($row.State -eq 'FAIL') { $color = 'Red' }
    if ($row.State -eq 'MISSING') { $color = 'DarkYellow' }
    if ($row.State -eq 'NO-REFERENCE') { $color = 'Yellow' }
    if ($row.State -eq 'PRESENT') { $color = 'Green' }
    Write-Host ('  {0,-13} {1,-24} {2}' -f $row.State, $row.Id, $row.Detail) -ForegroundColor $color
}

Write-Host ''
Write-Host ('Passed: {0}   Failed: {1}   Missing: {2}   No reference: {3}' -f $pass, $fail, $missing, $noref) -ForegroundColor Cyan
Write-Log ('verify: {0} passed, {1} failed, {2} missing, {3} without reference' -f $pass, $fail, $missing, $noref)

if ($fail -gt 0) {
    Write-Host ''
    Write-Host 'At least one image did not match its reference checksum. Delete it and run download.ps1 again.' -ForegroundColor Red
    exit 1
}
if ($missing -gt 0) {
    Write-Host ''
    Write-Host 'Some images are not present yet. Run download.ps1, or copy the manual lab images into ISO\Security.' -ForegroundColor DarkYellow
}
exit 0
