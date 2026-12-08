#Requires -Version 5.1
<#
.SYNOPSIS
    Show the state of the portable Ventoy library.

.DESCRIPTION
    Combines manifest.json, the recorded download state and the checksum
    references into one table: which images are present, how large they are,
    whether a checksum reference exists and how the last download ended. When a
    download is running in another window, live progress is shown as well.

    All paths come from $PSScriptRoot, so the report is correct from any drive
    letter.

.PARAMETER Json
    Emit the report as JSON instead of a table.

.PARAMETER Category
    Restrict the report to one manifest category.

.EXAMPLE
    .\status.ps1

.EXAMPLE
    .\status.ps1 -Json
#>
[CmdletBinding()]
param(
    [switch]$Json,
    [string]$Category
)

$ErrorActionPreference = 'Stop'

$ScriptsDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptsDir)) { $ScriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$LibraryRoot = Split-Path -Parent $ScriptsDir
$ManifestPath = Join-Path $ScriptsDir 'manifest.json'
$ChecksumDir = Join-Path $LibraryRoot 'Checksums'
$LogDir = Join-Path $LibraryRoot 'Logs'
$ProgressDir = Join-Path $LogDir 'progress'
$StatePath = Join-Path $LibraryRoot 'Persistence\download-state.json'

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
    if ($Bytes -le 0) { return '-' }
    return ('{0:N0} B' -f $Bytes)
}

function Format-Eta {
    param([double]$Seconds)
    if ([double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds) -or $Seconds -le 0) { return '--:--' }
    if ($Seconds -gt 86400) { return '>24h' }
    $ts = [TimeSpan]::FromSeconds([Math]::Round($Seconds))
    if ($ts.TotalHours -ge 1) { return ('{0}:{1:00}:{2:00}' -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds) }
    return ('{0:00}:{1:00}' -f $ts.Minutes, $ts.Seconds)
}

if (-not (Test-Path -LiteralPath $ManifestPath)) { throw ('manifest not found: {0}' -f $ManifestPath) }
$manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
$items = @($manifest.items)
if ($Category) { $items = @($items | Where-Object { $_.category -eq $Category }) }

$state = @{}
if (Test-Path -LiteralPath $StatePath) {
    try {
        $raw = Get-Content -LiteralPath $StatePath -Raw
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $object = $raw | ConvertFrom-Json
            if ($null -ne $object) {
                foreach ($property in $object.PSObject.Properties) {
                    $entry = @{}
                    if ($null -ne $property.Value) {
                        foreach ($sub in $property.Value.PSObject.Properties) { $entry[$sub.Name] = $sub.Value }
                    }
                    $state[$property.Name] = $entry
                }
            }
        }
    } catch { }
}

$rows = @()
foreach ($item in $items) {
    $id = [string]$item.id
    $relative = [string]$item.isoPath
    $path = Join-RootPath -Root $LibraryRoot -Relative $relative
    $present = Test-Path -LiteralPath $path
    $size = [long]0
    if ($present) { $size = (Get-Item -LiteralPath $path).Length }

    $referenceFile = $null
    foreach ($extension in @('sha256', 'sha512', 'sha1', 'md5')) {
        $candidate = Join-Path $ChecksumDir ('{0}.{1}' -f $id, $extension)
        if (Test-Path -LiteralPath $candidate) { $referenceFile = $candidate; break }
    }

    $partialBytes = [long]0
    $partFile = $path + '.part'
    if (Test-Path -LiteralPath $partFile) { $partialBytes = (Get-Item -LiteralPath $partFile).Length }

    $downloadState = 'not started'
    $lastUpdate = ''
    if ($state.ContainsKey($id)) {
        $entry = $state[$id]
        if ($entry['status']) { $downloadState = [string]$entry['status'] }
        if ($entry['updatedUtc']) { $lastUpdate = [string]$entry['updatedUtc'] }
    }

    # live progress from a running download.ps1 session
    $live = $null
    $progressPath = Join-Path $ProgressDir ('{0}.json' -f $id)
    if (Test-Path -LiteralPath $progressPath) {
        try {
            $raw = Get-Content -LiteralPath $progressPath -Raw
            if (-not [string]::IsNullOrWhiteSpace($raw)) { $live = $raw | ConvertFrom-Json }
        } catch { }
    }
    if ($live) {
        $liveStatus = Get-Prop $live 'status'
        if ($liveStatus -and $liveStatus -ne 'done') {
            $bytes = [long](Get-Prop $live 'bytes')
            $total = [long](Get-Prop $live 'total')
            $speed = [double](Get-Prop $live 'speedBytesPerSecond')
            $eta = [double](Get-Prop $live 'etaSeconds')
            $percentText = '?'
            if ($total -gt 0) { $percentText = ('{0:N1}%' -f (($bytes / $total) * 100)) }
            $downloadState = ('{0} {1} {2}/s ETA {3}' -f $liveStatus, $percentText, (Format-Bytes $speed), (Format-Eta $eta))
            if ($bytes -gt $partialBytes) { $partialBytes = $bytes }
        }
    }

    $mode = [string](Get-Prop $item 'mode')
    $status = 'missing'
    if ($present) {
        if ($referenceFile) { $status = 'present' } else { $status = 'present (no checksum)' }
    } elseif ($mode -eq 'manual') {
        $status = 'awaiting manual copy'
    } elseif ($mode -eq 'unavailable') {
        $status = 'unavailable upstream'
    } elseif ($partialBytes -gt 0) {
        $status = 'partial'
    }

    $rows += [pscustomobject]@{
        Id          = $id
        Name        = [string]$item.name
        Category    = [string]$item.category
        Mode        = $mode
        IsoPath     = $relative
        Present     = [bool]$present
        SizeBytes   = $size
        Size        = (Format-Bytes $size)
        PartialBytes = $partialBytes
        Partial     = (Format-Bytes $partialBytes)
        ChecksumRef = $(if ($referenceFile) { [IO.Path]::GetFileName($referenceFile) } else { '' })
        Status      = $status
        Download    = $downloadState
        Updated     = $lastUpdate
        Notes       = [string](Get-Prop $item 'notes')
        UnavailableReason = [string](Get-Prop $item 'unavailableReason')
        OfficialPage = [string](Get-Prop $item 'officialPage')
    }
}

if ($Json) {
    $payload = [pscustomobject]@{
        libraryRoot = $LibraryRoot
        generatedUtc = (Get-Date).ToUniversalTime().ToString('o')
        items = $rows
    }
    $payload | ConvertTo-Json -Depth 5
    exit 0
}

$presentCount = @($rows | Where-Object { $_.Present }).Count
$totalBytes = [long]0
foreach ($row in $rows) { $totalBytes += $row.SizeBytes }

Write-Host ''
Write-Host ('Ventoy multiboot library: {0}' -f $LibraryRoot) -ForegroundColor Cyan
Write-Host ('Images present: {0} of {1}   Managed size on disk: {2}' -f $presentCount, $rows.Count, (Format-Bytes $totalBytes)) -ForegroundColor Cyan
Write-Host ''
Write-Host ('  {0,-22} {1,-12} {2,-24} {3,-10} {4,-20} {5}' -f 'ID', 'CATEGORY', 'STATUS', 'SIZE', 'CHECKSUM', 'DOWNLOAD') -ForegroundColor Yellow
foreach ($row in $rows) {
    $color = 'Gray'
    if ($row.Status -eq 'present') { $color = 'Green' }
    if ($row.Status -eq 'present (no checksum)') { $color = 'Yellow' }
    if ($row.Status -eq 'partial') { $color = 'Cyan' }
    if ($row.Status -eq 'missing' -and $row.Mode -eq 'managed') { $color = 'DarkYellow' }
    if ($row.Mode -eq 'unavailable') { $color = 'Red' }
    $checksumText = 'none'
    if ($row.ChecksumRef) { $checksumText = $row.ChecksumRef }
    $sizeText = $row.Size
    if ($row.PartialBytes -gt 0 -and -not $row.Present) { $sizeText = ('{0} partial' -f $row.Partial) }
    Write-Host ('  {0,-22} {1,-12} {2,-24} {3,-10} {4,-20} {5}' -f $row.Id, $row.Category, $row.Status, $sizeText, $checksumText, $row.Download) -ForegroundColor $color
}

$unavailable = @($rows | Where-Object { $_.Mode -eq 'unavailable' })
if ($unavailable.Count -gt 0) {
    Write-Host ''
    Write-Host 'Flagged as unavailable upstream (no URL invented):' -ForegroundColor Red
    foreach ($row in $unavailable) {
        Write-Host ('  {0}: {1}' -f $row.Id, $row.UnavailableReason) -ForegroundColor DarkRed
        if ($row.OfficialPage) { Write-Host ('    check {0}' -f $row.OfficialPage) -ForegroundColor DarkGray }
    }
}

$manualMissing = @($rows | Where-Object { $_.Mode -eq 'manual' -and -not $_.Present })
if ($manualMissing.Count -gt 0) {
    Write-Host ''
    Write-Host 'Waiting for manual lab images (copy them, then run verify.ps1 -Record):' -ForegroundColor DarkYellow
    foreach ($row in $manualMissing) {
        Write-Host ('  {0,-22} {1}' -f $row.Id, $row.IsoPath) -ForegroundColor DarkYellow
        if ($row.OfficialPage) { Write-Host ('  {0,-22} official source: {1}' -f '', $row.OfficialPage) -ForegroundColor DarkGray }
    }
}

Write-Host ''
Write-Host 'Next steps:' -ForegroundColor Cyan
Write-Host '  .\Scripts\download.ps1 -DryRun     preview what would be fetched'
Write-Host '  .\Scripts\download.ps1             download and verify the managed images'
Write-Host '  .\Scripts\verify.ps1               re-verify every image against its checksum'
