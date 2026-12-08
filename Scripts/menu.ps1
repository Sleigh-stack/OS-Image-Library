#Requires -Version 5.1
<#
.SYNOPSIS
    Interactive terminal interface for the portable Ventoy multiboot library.

.DESCRIPTION
    One screen for the whole library: what is downloaded, what is partial, what
    failed, how much space is left, and single keys to download, resume, verify
    or read the log.

    Downloads are carried out by download.ps1 and verification by verify.ps1,
    started as hidden child processes. The menu therefore uses exactly the same
    resolver, resume, retry and checksum behaviour as the command line, and the
    progress figures come from the same Persistence\ and Logs\progress\ files.
    Nothing else is needed: Windows PowerShell 5.1 and the files in this folder.

    All paths come from $PSScriptRoot, so the menu keeps working from any drive
    letter and after the folder is copied to the Ventoy drive.

.PARAMETER NoClear
    Append to the scrollback instead of redrawing the screen in place.

.EXAMPLE
    .\Scripts\menu.ps1
#>
[CmdletBinding()]
param(
    [switch]$NoClear
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Layout (drive-letter independent)
# ---------------------------------------------------------------------------
$ScriptsDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptsDir)) { $ScriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$LibraryRoot = Split-Path -Parent $ScriptsDir
$ManifestPath = Join-Path $ScriptsDir 'manifest.json'
$DownloadScript = Join-Path $ScriptsDir 'download.ps1'
$VerifyScript = Join-Path $ScriptsDir 'verify.ps1'
$ChecksumDir = Join-Path $LibraryRoot 'Checksums'
$LogDir = Join-Path $LibraryRoot 'Logs'
$ProgressDir = Join-Path $LogDir 'progress'
$StatePath = Join-Path $LibraryRoot 'Persistence\download-state.json'
$DownloadLog = Join-Path $LogDir 'download.log'
$VerifyLog = Join-Path $LogDir 'verify.log'
$TmpDir = Join-Path $LogDir 'tmp'

foreach ($dir in @($LogDir, $ProgressDir, $TmpDir)) {
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
}

# The same PowerShell that is running the menu runs the child engines.
$PowerShellExe = Join-Path $PSHOME 'powershell.exe'
if (-not (Test-Path -LiteralPath $PowerShellExe)) { $PowerShellExe = Join-Path $PSHOME 'pwsh.exe' }

if (-not (Test-Path -LiteralPath $ManifestPath)) {
    Write-Host ''
    Write-Host '  The library is incomplete: Scripts\manifest.json is missing.' -ForegroundColor Red
    Write-Host ('  Expected at: {0}' -f $ManifestPath) -ForegroundColor Gray
    Write-Host '  Copy the whole library to the drive root and run START.cmd again.' -ForegroundColor Gray
    Write-Host ''
    exit 1
}
try {
    $null = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
} catch {
    Write-Host ''
    Write-Host ('  Scripts\manifest.json cannot be read: {0}' -f $_.Exception.Message) -ForegroundColor Red
    Write-Host '  The file is damaged or was copied incompletely. Copy it again.' -ForegroundColor Gray
    Write-Host ''
    exit 1
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Get-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Join-RootPath {
    param([string]$Root, [string]$Relative)
    $path = $Root
    foreach ($segment in ($Relative -split '[\\/]')) {
        if ($segment) { $path = Join-Path -Path $path -ChildPath $segment }
    }
    return $path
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

function Format-Bar {
    param([double]$Percent, [int]$Width)
    if ($Width -lt 6) { $Width = 6 }
    if ([double]::IsNaN($Percent)) { return ('[' + ('-' * $Width) + ']') }
    $filled = [int][Math]::Round(($Percent / 100) * $Width)
    if ($filled -lt 0) { $filled = 0 }
    if ($filled -gt $Width) { $filled = $Width }
    return ('[' + ('#' * $filled) + ('-' * ($Width - $filled)) + ']')
}

function Fit-Column {
    param([string]$Text, [int]$Width, [switch]$Right, [switch]$Ellipsis)
    if ($null -eq $Text) { $Text = '' }
    if ($Text.Length -gt $Width) {
        if ($Ellipsis -and $Width -gt 4) { $Text = $Text.Substring(0, $Width - 3) + '...' }
        else { $Text = $Text.Substring(0, $Width) }
    }
    if ($Right) { return $Text.PadLeft($Width) }
    return $Text.PadRight($Width)
}

function Get-ScreenWidth {
    $width = 100
    try { $width = [int]$Host.UI.RawUI.WindowSize.Width } catch { try { $width = [Console]::WindowWidth } catch { $width = 100 } }
    if ($width -lt 76) { $width = 76 }
    if ($width -gt 150) { $width = 150 }
    return $width
}

function Get-ScreenHeight {
    $height = 30
    try { $height = [int]$Host.UI.RawUI.WindowSize.Height } catch { try { $height = [Console]::WindowHeight } catch { $height = 30 } }
    if ($height -lt 12) { $height = 12 }
    return $height
}

function Get-DiskInfo {
    param([string]$Path)
    try {
        $root = [IO.Path]::GetPathRoot($Path)
        $drive = New-Object IO.DriveInfo($root)
        return [pscustomobject]@{ Free = [long]$drive.AvailableFreeSpace; Total = [long]$drive.TotalSize }
    } catch {
        return [pscustomobject]@{ Free = [long]0; Total = [long]0 }
    }
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Get-FileTextShared {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $reader = New-Object IO.StreamReader($stream)
            $text = $reader.ReadToEnd()
            $reader.Close()
            return $text
        } finally {
            $stream.Close()
        }
    } catch {
        return ''
    }
}

function Get-TextTail {
    param([string]$Text, [int]$Count)
    if ([string]::IsNullOrEmpty($Text)) { return @() }
    $lines = @($Text -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
    if ($lines.Count -le $Count) { return $lines }
    return @($lines[($lines.Count - $Count)..($lines.Count - 1)])
}

# A copy that came over incomplete is the most likely problem after a transfer,
# so the menu reports missing or unreadable pieces instead of failing later.
function Get-LibraryHealth {
    $problems = @()

    $required = @(
        @{ Path = 'Scripts\download.ps1'; Label = 'Scripts\download.ps1' },
        @{ Path = 'Scripts\verify.ps1'; Label = 'Scripts\verify.ps1' },
        @{ Path = 'Scripts\manifest.json'; Label = 'Scripts\manifest.json' },
        @{ Path = 'ventoy\ventoy.json'; Label = 'ventoy\ventoy.json (menu configuration)' },
        @{ Path = 'ventoy\theme\theme.txt'; Label = 'ventoy\theme\theme.txt (boot menu theme)' },
        @{ Path = 'ventoy\theme\background.png'; Label = 'ventoy\theme\background.png' },
        @{ Path = 'ventoy\theme\icons'; Label = 'ventoy\theme\icons' },
        @{ Path = 'ISO'; Label = 'ISO folder' }
    )
    foreach ($entry in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $LibraryRoot $entry.Path))) {
            $problems += ('missing ' + $entry.Label)
        }
    }

    $jsonFiles = @(
        @{ Path = 'ventoy\ventoy.json'; Label = 'ventoy\ventoy.json' }
    )
    foreach ($entry in $jsonFiles) {
        $full = Join-Path $LibraryRoot $entry.Path
        if (-not (Test-Path -LiteralPath $full)) { continue }
        try {
            $null = Get-Content -LiteralPath $full -Raw | ConvertFrom-Json
        } catch {
            $problems += ($entry.Label + ' is damaged and does not parse')
        }
    }

    # The theme must ship with all nine slices of every pixmap style it names.
    $themeFile = Join-Path $LibraryRoot 'ventoy\theme\theme.txt'
    if (Test-Path -LiteralPath $themeFile) {
        $theme = Get-Content -LiteralPath $themeFile -Raw
        foreach ($match in [regex]::Matches($theme, '"([A-Za-z0-9_\-]+)\*\.png"')) {
            $prefix = $match.Groups[1].Value.TrimEnd('_')
            foreach ($slice in @('nw', 'n', 'ne', 'w', 'c', 'e', 'sw', 's', 'se')) {
                $file = Join-Path $LibraryRoot ('ventoy\theme\' + $prefix + '_' + $slice + '.png')
                if (-not (Test-Path -LiteralPath $file)) {
                    $problems += ('theme slice ' + $prefix + '_' + $slice + '.png is missing')
                    break
                }
            }
        }
    }

    return @($problems)
}

# ---------------------------------------------------------------------------
# Screen writer: redraws in place, so the view does not scroll away
# ---------------------------------------------------------------------------
$script:FrameHeight = 0
$script:PromptRow = -1
$script:PromptColumn = 0

function Write-Segments {
    param([object[]]$Segments, [int]$PromptRow = -1)

    $width = Get-ScreenWidth
    $height = Get-ScreenHeight
    $rows = New-Object System.Collections.ArrayList

    foreach ($segment in $Segments) {
        $text = [string]$segment.Text
        $color = 'Gray'
        if ($segment.Color) { $color = [string]$segment.Color }
        if ($text.Length -gt ($width - 1)) { $text = $text.Substring(0, $width - 1) }
        [void]$rows.Add([pscustomobject]@{ Text = $text.PadRight($width - 1); Color = $color })
    }

    # Keep the frame inside the window; a taller frame would scroll and the
    # in-place redraw would land on the wrong rows.
    if ($rows.Count -gt ($height - 1)) {
        $rows = $rows[($rows.Count - ($height - 1))..($rows.Count - 1)]
        if ($PromptRow -ge 0) { $PromptRow = $rows.Count - 1 }
    }

    $redrawn = $false
    if (-not $NoClear -and $script:FrameHeight -gt 0) {
        try {
            [Console]::SetCursorPosition(0, 0)
            $redrawn = $true
        } catch {
            $redrawn = $false
        }
    }

    if (-not $redrawn) {
        Clear-Host
        $script:FrameHeight = 0
    }

    for ($i = 0; $i -lt $rows.Count; $i++) {
        Write-Host $rows[$i].Text -ForegroundColor $rows[$i].Color
    }

    if (-not $redrawn -or $script:FrameHeight -gt $rows.Count) {
        # Erase rows left over from a taller previous frame.
        $extra = 0
        if ($script:FrameHeight -gt $rows.Count) { $extra = $script:FrameHeight - $rows.Count }
        for ($i = 0; $i -lt $extra; $i++) { Write-Host (' ' * ($width - 1)) }
    }
    $script:FrameHeight = $rows.Count

    $script:PromptRow = $PromptRow
    $script:PromptColumn = 0
}

function Set-PromptCursor {
    param([int]$Column)
    if ($script:PromptRow -lt 0) { return }
    try { [Console]::SetCursorPosition($Column, $script:PromptRow) } catch { }
}

# ---------------------------------------------------------------------------
# Library snapshot
# ---------------------------------------------------------------------------
function Read-DownloadState {
    $state = @{}
    $object = Read-JsonFile -Path $StatePath
    if ($null -eq $object) { return $state }
    foreach ($property in $object.PSObject.Properties) {
        $entry = @{}
        if ($null -ne $property.Value) {
            foreach ($sub in $property.Value.PSObject.Properties) { $entry[$sub.Name] = $sub.Value }
        }
        $state[$property.Name] = $entry
    }
    return $state
}

function Get-LibraryRows {
    $manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    $state = Read-DownloadState
    $rows = @()
    $index = 0

    foreach ($item in @($manifest.items)) {
        $index++
        $id = [string]$item.id
        $mode = [string](Get-Prop $item 'mode')
        $kind = [string](Get-Prop $item 'kind')
        if ([string]::IsNullOrEmpty($kind)) { $kind = 'iso' }
        $relative = [string]$item.isoPath
        $path = Join-RootPath -Root $LibraryRoot -Relative $relative

        $present = Test-Path -LiteralPath $path
        $size = [long]0
        if ($present) { $size = (Get-Item -LiteralPath $path).Length }

        $partPath = $path + '.part'
        if ($kind -eq 'zip') { $partPath = $path + '.zip.part' }
        $partialBytes = [long]0
        if (Test-Path -LiteralPath $partPath) { $partialBytes = (Get-Item -LiteralPath $partPath).Length }

        $reference = $false
        foreach ($extension in @('sha256', 'sha512')) {
            if (Test-Path -LiteralPath (Join-Path $ChecksumDir ('{0}.{1}' -f $id, $extension))) { $reference = $true; break }
        }

        $progress = Read-JsonFile -Path (Join-Path $ProgressDir ('{0}.json' -f $id))
        $liveStatus = ''
        $liveBytes = [long]0
        $liveTotal = [long]0
        $liveSpeed = [double]0
        $liveEta = [double]-1
        $liveFresh = $false
        if ($progress) {
            $liveStatus = [string](Get-Prop $progress 'status')
            if (Get-Prop $progress 'bytes') { $liveBytes = [long](Get-Prop $progress 'bytes') }
            if (Get-Prop $progress 'total') { $liveTotal = [long](Get-Prop $progress 'total') }
            if (Get-Prop $progress 'speedBytesPerSecond') { $liveSpeed = [double](Get-Prop $progress 'speedBytesPerSecond') }
            if (Get-Prop $progress 'etaSeconds') { $liveEta = [double](Get-Prop $progress 'etaSeconds') }
            $stamp = [string](Get-Prop $progress 'updatedUtc')
            if ($stamp) {
                try {
                    $age = ((Get-Date).ToUniversalTime() - [datetime]::Parse($stamp).ToUniversalTime()).TotalSeconds
                    $liveFresh = ($age -ge -30 -and $age -le 45)
                } catch { $liveFresh = $false }
            }
        }

        $active = $false
        if ($liveFresh -and @('running', 'retrying', 'verifying', 'extracting') -contains $liveStatus) { $active = $true }

        $lastStatus = ''
        if ($state.ContainsKey($id) -and $state[$id]['status']) { $lastStatus = [string]$state[$id]['status'] }

        $status = 'pending'
        $tone = 'DarkYellow'
        $detail = ''

        if ($mode -eq 'unavailable') {
            $status = 'unavailable'
            $tone = 'DarkRed'
            $detail = [string](Get-Prop $item 'unavailableReason')
        } elseif ($mode -eq 'manual' -and -not $present) {
            $status = 'manual'
            $tone = 'DarkYellow'
            $detail = 'copy the official image, then verify'
        } elseif ($present) {
            $status = 'downloaded'
            if ($reference) { $tone = 'Green' } else { $tone = 'Yellow' }
            if (-not $reference) { $detail = 'no checksum reference yet' }
        } elseif ($active) {
            $status = 'downloading'
            $tone = 'Cyan'
        } elseif ($partialBytes -gt 0) {
            $status = 'partial'
            $tone = 'Cyan'
        } elseif ($lastStatus -eq 'failed') {
            $status = 'failed'
            $tone = 'Red'
        }

        $percent = -1
        $shownBytes = $partialBytes
        if (-not $present -and $liveBytes -gt 0) { $shownBytes = $liveBytes }
        if (-not $present -and $liveTotal -gt 0) {
            $percent = [Math]::Round(($shownBytes / $liveTotal) * 100, 1)
            if ($percent -gt 100) { $percent = 100 }
        }

        $sizeText = '-'
        if ($present) {
            $sizeText = (Format-Bytes $size)
        } elseif ($shownBytes -gt 0) {
            $sizeText = (Format-Bytes $shownBytes)
        } elseif ($mode -eq 'managed') {
            $sizeText = '?'
        }

        $rows += [pscustomobject]@{
            Index        = $index
            Id           = $id
            Name         = [string]$item.name
            Category     = [string](Get-Prop $item 'category')
            Mode         = $mode
            Relative     = $relative
            Path         = $path
            Present      = $present
            SizeBytes    = $size
            PartialBytes = $shownBytes
            Percent      = $percent
            HasReference = $reference
            Status       = $status
            Tone         = $tone
            Detail       = $detail
            Active       = $active
            LiveSpeed    = $liveSpeed
            LiveEta      = $liveEta
            LiveTotal    = $liveTotal
            SizeText     = $sizeText
        }
    }

    return $rows
}

function Get-DownloadableIds {
    param([object[]]$Rows)
    return @($Rows | Where-Object { $_.Mode -eq 'managed' -and -not $_.Present } | ForEach-Object { $_.Id })
}

function Get-ActiveIds {
    param([object[]]$Rows)
    return @($Rows | Where-Object { $_.Active } | ForEach-Object { $_.Id })
}

# ---------------------------------------------------------------------------
# Dashboard
# ---------------------------------------------------------------------------
$script:Selected = @{}
$script:Message = ''
$script:MessageTone = 'Gray'
$script:HealthProblems = @()

function Show-Dashboard {
    param([object[]]$Rows, [string]$Command, [string]$Message, [string]$Tone)

    $width = Get-ScreenWidth
    $segments = New-Object System.Collections.ArrayList
    $disk = Get-DiskInfo -Path $LibraryRoot

    $downloaded = @($Rows | Where-Object { $_.Present }).Count
    $total = $Rows.Count
    $pendingCount = @($Rows | Where-Object { $_.Status -eq 'pending' }).Count
    $partialCount = @($Rows | Where-Object { $_.Status -eq 'partial' }).Count
    $failedCount = @($Rows | Where-Object { $_.Status -eq 'failed' }).Count
    $manualCount = @($Rows | Where-Object { $_.Status -eq 'manual' }).Count
    $unavailableCount = @($Rows | Where-Object { $_.Status -eq 'unavailable' }).Count
    $activeCount = @($Rows | Where-Object { $_.Active }).Count

    [void]$segments.Add(@{ Text = ''; Color = 'Gray' })
    [void]$segments.Add(@{ Text = '  Portable Ventoy Multiboot Library'; Color = 'Cyan' })
    [void]$segments.Add(@{ Text = ('  {0}' -f $LibraryRoot); Color = 'DarkGray' })
    [void]$segments.Add(@{ Text = ('  Images {0}/{1}   Pending {2}   Partial {3}   Failed {4}   Manual {5}   Unavailable {6}' -f `
                $downloaded, $total, $pendingCount, $partialCount, $failedCount, $manualCount, $unavailableCount); Color = 'Gray' })
    $partialTotal = [long](@($Rows | Measure-Object -Property PartialBytes -Sum).Sum)
    $diskLine = ('  Disk free {0} of {1}' -f (Format-Bytes $disk.Free), (Format-Bytes $disk.Total))
    if ($partialTotal -gt 0) { $diskLine = $diskLine + ('   ({0} of partial files already on disk)' -f (Format-Bytes $partialTotal)) }
    [void]$segments.Add(@{ Text = $diskLine; Color = 'Gray' })

    if ($script:HealthProblems.Count -gt 0) {
        $shown = @($script:HealthProblems)
        if ($shown.Count -gt 3) { $shown = @($shown[0..2]) + ('(+{0} more)' -f ($script:HealthProblems.Count - 3)) }
        [void]$segments.Add(@{ Text = ('  LIBRARY CHECK: ' + ($shown -join '; ')); Color = 'Red' })
    }
    [void]$segments.Add(@{ Text = (' ' + ('-' * ($width - 2))); Color = 'DarkGray' })

    $categoryWidth = 12
    $nameWidth = $width - 50
    if ($nameWidth -lt 24) { $nameWidth = 24 }
    if ($nameWidth -gt 52) { $nameWidth = 52 }
    [void]$segments.Add(@{ Text = ('  {0} {1} {2} {3} {4} {5}' -f (Fit-Column '#' 2 -Right), '   ', (Fit-Column 'STATE' 14), (Fit-Column 'SIZE' 11 -Right), (Fit-Column 'NAME' $nameWidth), (Fit-Column 'CATEGORY' $categoryWidth)); Color = 'Yellow' })

    foreach ($row in $Rows) {
        $marker = ' '
        if ($script:Selected.ContainsKey($row.Id) -and $script:Selected[$row.Id]) { $marker = '*' }
        $stateText = $row.Status
        if ($row.Status -eq 'partial' -and $row.Percent -ge 0) { $stateText = ('partial {0:N0}%' -f $row.Percent) }
        if ($row.Status -eq 'downloading' -and $row.Percent -ge 0) { $stateText = ('{0:N0}% now' -f $row.Percent) }
        $line = ('  {0} {1} {2} {3} {4} {5}' -f ([string]$row.Index).PadLeft(2), ('[' + $marker + ']'), (Fit-Column $stateText 14), (Fit-Column $row.SizeText 11 -Right), (Fit-Column $row.Name $nameWidth -Ellipsis), (Fit-Column $row.Category $categoryWidth))
        [void]$segments.Add(@{ Text = $line; Color = $row.Tone })
    }

    [void]$segments.Add(@{ Text = (' ' + ('-' * ($width - 2))); Color = 'DarkGray' })
    [void]$segments.Add(@{ Text = '  Numbers select  A all  N none  D download  R resume  V verify  L logs  Q quit'; Color = 'Gray' })
    [void]$segments.Add(@{ Text = '  green verified  yellow no checksum  cyan partial  red failed  grey pending'; Color = 'DarkGray' })

    if ($activeCount -gt 0) {
        [void]$segments.Add(@{ Text = ('  A download session is running ({0} image(s)). Wait for it before starting another.' -f $activeCount); Color = 'Cyan' })
    }
    if ($Message) {
        [void]$segments.Add(@{ Text = ('  ' + $Message); Color = $Tone })
    } elseif ($activeCount -eq 0) {
        [void]$segments.Add(@{ Text = ''; Color = 'Gray' })
    }

    $prompt = '  Command: ' + $Command
    [void]$segments.Add(@{ Text = $prompt; Color = 'White' })

    $promptRow = $segments.Count - 1
    Write-Segments -Segments $segments -PromptRow $promptRow
    Set-PromptCursor -Column ($prompt.Length)
}

function Show-OutputView {
    param([string]$Title, [string]$Note, [string]$Text, [int]$MaxLines)

    $width = Get-ScreenWidth
    $segments = New-Object System.Collections.ArrayList
    [void]$segments.Add(@{ Text = ''; Color = 'Gray' })
    [void]$segments.Add(@{ Text = ('  ' + $Title); Color = 'Cyan' })
    if ($Note) { [void]$segments.Add(@{ Text = ('  ' + $Note); Color = 'DarkGray' }) }
    [void]$segments.Add(@{ Text = (' ' + ('-' * ($width - 2))); Color = 'DarkGray' })
    foreach ($line in (Get-TextTail -Text $Text -Count $MaxLines)) {
        [void]$segments.Add(@{ Text = ('  ' + $line.TrimEnd()); Color = 'Gray' })
    }
    [void]$segments.Add(@{ Text = ''; Color = 'Gray' })
    [void]$segments.Add(@{ Text = '  Press Q to leave this running in the background.'; Color = 'DarkGray' })
    Write-Segments -Segments $segments
}

# ---------------------------------------------------------------------------
# Child engines
# ---------------------------------------------------------------------------
function Start-Engine {
    param([string]$EngineScript, [string[]]$EngineArgs, [string]$Tag)

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $outFile = Join-Path $TmpDir ('{0}-{1}.out.log' -f $Tag, $stamp)
    $errFile = Join-Path $TmpDir ('{0}-{1}.err.log' -f $Tag, $stamp)
    $quoted = '"' + $EngineScript + '"'
    $argumentList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $quoted) + $EngineArgs

    $process = Start-Process -FilePath $PowerShellExe -ArgumentList $argumentList -WindowStyle Hidden `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru

    return [pscustomobject]@{ Process = $process; OutFile = $outFile; ErrFile = $errFile }
}

function Wait-Engine {
    param($Run, [string]$Mode, [string[]]$Ids, [datetime]$StartTime, [string]$Title, [string]$Note)

    $process = $Run.Process
    $detached = $false

    while (-not $process.HasExited) {
        if ($Mode -eq 'download') {
            Show-DownloadFrame -Run $Run -Ids $Ids -StartTime $StartTime
        } else {
            $text = Get-FileTextShared -Path $Run.OutFile
            if ([string]::IsNullOrWhiteSpace($text)) { $text = 'Starting...' }
            Show-OutputView -Title $Title -Note $Note -Text $text -MaxLines 16
        }

        try {
            if ([Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if ($key.Key -eq 'Q' -or $key.Key -eq 'Escape') { $detached = $true; break }
            }
        } catch { }

        Start-Sleep -Milliseconds 850
    }

    $process.WaitForExit()
    return [pscustomobject]@{
        Detached = $detached
        Output   = (Get-FileTextShared -Path $Run.OutFile)
        Errors   = (Get-FileTextShared -Path $Run.ErrFile)
    }
}

# Start-Process does not expose a usable exit code, so the engines' own report
# is what decides the outcome.
function Get-DownloadOutcome {
    param([string]$Text)
    if ($Text -match 'All queued downloads completed') { return 'ok' }
    if ($Text -match '(?m)^\s*\d+ download\(s\) failed') { return 'failed' }
    if ($Text -match 'Nothing to download') { return 'nothing' }
    return 'unknown'
}

function Show-DownloadFrame {
    param($Run, [string[]]$Ids, [datetime]$StartTime)

    $width = Get-ScreenWidth
    $disk = Get-DiskInfo -Path $LibraryRoot
    $segments = New-Object System.Collections.ArrayList

    $engineText = Get-FileTextShared -Path $Run.OutFile
    $plan = [regex]::Match($engineText, 'Queued:\s*(\d+)\s*download\(s\),\s*(\d+)\s*known bytes')
    $planBytes = [long]0
    if ($plan.Success) { $planBytes = [long]$plan.Groups[2].Value }

    $sumBytes = [long]0
    $sumTotal = [long]0
    $sumSpeed = [double]0
    $finished = 0
    $runningCount = 0

    $itemLines = New-Object System.Collections.ArrayList
    foreach ($id in $Ids) {
        $progress = Read-JsonFile -Path (Join-Path $ProgressDir ('{0}.json' -f $id))
        $bytes = [long]0
        $total = [long]0
        $speed = [double]0
        $eta = [double]-1
        $status = 'starting'
        if ($progress) {
            if (Get-Prop $progress 'bytes') { $bytes = [long](Get-Prop $progress 'bytes') }
            if (Get-Prop $progress 'total') { $total = [long](Get-Prop $progress 'total') }
            if (Get-Prop $progress 'speedBytesPerSecond') { $speed = [double](Get-Prop $progress 'speedBytesPerSecond') }
            if (Get-Prop $progress 'etaSeconds') { $eta = [double](Get-Prop $progress 'etaSeconds') }
            $status = [string](Get-Prop $progress 'status')
        }

        if ($status -eq 'done') { $finished++ }
        if (@('running', 'retrying', 'verifying', 'extracting') -contains $status) { $runningCount++ }

        $percent = -1
        if ($total -gt 0) { $percent = [Math]::Round(($bytes / $total) * 100, 1) }
        $bar = Format-Bar -Percent $percent -Width 14
        $percentText = ' --%'
        if ($percent -ge 0) { $percentText = ('{0,3:N0}%' -f $percent) }
        $detail = (Format-Bytes $bytes)

        $speedText = Format-Bytes $speed
        if ($speed -le 0) { $speedText = '0 B' }
        $line = ('  {0} {1} {2} {3,8} {4,8}/s {5,-5} {6}' -f (Fit-Column $id 16 -Ellipsis), $bar, $percentText, $detail, $speedText, (Format-Eta $eta), (Fit-Column $status 10))
        $color = 'Gray'
        if ($status -eq 'done') { $color = 'Green' }
        if ($status -eq 'failed') { $color = 'Red' }
        if ($status -eq 'running' -or $status -eq 'retrying') { $color = 'White' }
        [void]$itemLines.Add(@{ Text = $line; Color = $color })

        if ($total -gt 0) { $sumBytes += $bytes; $sumTotal += $total }
        $sumSpeed += $speed
    }

    $elapsed = ((Get-Date) - $StartTime).TotalSeconds
    $overallPercent = -1
    if ($sumTotal -gt 0) { $overallPercent = [Math]::Round(($sumBytes / $sumTotal) * 100, 1) }
    $overallBar = Format-Bar -Percent $overallPercent -Width 26
    $overallText = 'waiting for sizes'
    if ($sumTotal -gt 0) { $overallText = ('{0} / {1}' -f (Format-Bytes $sumBytes), (Format-Bytes $sumTotal)) }
    $remainingEta = -1
    if ($sumSpeed -gt 0 -and $sumTotal -gt 0) { $remainingEta = [Math]::Max(0, ($sumTotal - $sumBytes) / $sumSpeed) }

    [void]$segments.Add(@{ Text = ''; Color = 'Gray' })
    if ($finished -eq 0 -and $sumTotal -eq 0 -and $runningCount -eq 0) {
        [void]$segments.Add(@{ Text = '  Downloading - resolving official sources...'; Color = 'Cyan' })
    } else {
        [void]$segments.Add(@{ Text = ('  Downloading - {0} active, {1} finished of {2}' -f $runningCount, $finished, $Ids.Count); Color = 'Cyan' })
    }
    [void]$segments.Add(@{ Text = ('  Disk free {0}   Elapsed {1}' -f (Format-Bytes $disk.Free), (Format-Eta $elapsed)); Color = 'Gray' })
    [void]$segments.Add(@{ Text = (' ' + ('-' * ($width - 2))); Color = 'DarkGray' })

    foreach ($itemLine in $itemLines) { [void]$segments.Add($itemLine) }

    [void]$segments.Add(@{ Text = (' ' + ('-' * ($width - 2))); Color = 'DarkGray' })
    [void]$segments.Add(@{ Text = ('  OVERALL {0} {1}  {2}' -f $overallBar, $overallText, $(if ($remainingEta -ge 0) { 'ETA ' + (Format-Eta $remainingEta) } else { 'ETA --:--' })); Color = 'Yellow' })
    [void]$segments.Add(@{ Text = ('  Speed {0}/s   Log: {1}' -f (Format-Bytes $sumSpeed), (Split-Path -Leaf $DownloadLog)); Color = 'Gray' })

    if ($planBytes -gt 0 -and $disk.Free -gt 0 -and $planBytes -gt $disk.Free) {
        [void]$segments.Add(@{ Text = ('  WARNING: this plan needs {0} but only {1} is free.' -f (Format-Bytes $planBytes), (Format-Bytes $disk.Free)); Color = 'Red' })
    }

    $lastLine = ''
    $tail = Get-TextTail -Text $engineText -Count 1
    if ($tail.Count -gt 0) { $lastLine = $tail[0] }
    if ($lastLine) { [void]$segments.Add(@{ Text = ('  ' + $lastLine); Color = 'DarkGray' }) }

    [void]$segments.Add(@{ Text = '  Press Q to stop watching (the download continues, resumable).'; Color = 'DarkGray' })

    Write-Segments -Segments $segments
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
function Invoke-DownloadFlow {
    param([string[]]$Ids)

    $rows = Get-LibraryRows
    $active = Get-ActiveIds -Rows $rows
    if ($active.Count -gt 0) {
        $script:Message = ('A download session is already running ({0}). Wait for it, then try again.' -f ($active -join ', '))
        $script:MessageTone = 'Red'
        return
    }

    $unique = @($Ids | Sort-Object -Unique)
    if ($unique.Count -eq 0) {
        $script:Message = 'Nothing selected to download.'
        $script:MessageTone = 'DarkYellow'
        return
    }
    foreach ($id in $unique) {
        if ($rows | Where-Object { $_.Id -eq $id -and $_.Mode -ne 'managed' }) {
            $script:Message = ('{0} is a manual or unavailable entry and cannot be downloaded by the menu.' -f $id)
            $script:MessageTone = 'Red'
            return
        }
    }

    $already = @($rows | Where-Object { $Ids -contains $_.Id -and $_.Present } | ForEach-Object { $_.Id })
    if ($already.Count -eq $unique.Count) {
        $script:Message = 'The selected image(s) are already downloaded. Press V to verify them.'
        $script:MessageTone = 'DarkYellow'
        return
    }

    # Plan first: resolves versions and sizes, and shows upstream problems
    # before a long transfer starts.
    Clear-Host
    $planRun = Start-Engine -EngineScript $DownloadScript -EngineArgs @('-DryRun', '-Only', ($unique -join ',')) -Tag 'plan'
    $planResult = Wait-Engine -Run $planRun -Mode 'output' -Title 'Planning' -Note 'Resolving the official sources and sizes.'

    if ($planResult.Detached) {
        Clear-Host
        Write-Host ''
        Write-Host '  Planning continues in the background. Press Enter to return.' -ForegroundColor DarkYellow
        [void](Read-Host)
        return
    }


    $text = [string]$planResult.Output
    $queuedMatch = [regex]::Match($text, 'Queued:\s*(\d+)\s*download\(s\),\s*(\d+)\s*known bytes')
    $queuedCount = 0
    $queuedBytes = [long]0
    if ($queuedMatch.Success) {
        $queuedCount = [int]$queuedMatch.Groups[1].Value
        $queuedBytes = [long]$queuedMatch.Groups[2].Value
    }
    $unresolved = @([regex]::Matches($text, '(?m)^\s*unresolved\s+(\S+)') | ForEach-Object { $_.Groups[1].Value })

    Clear-Host
    Write-Host ''
    if (-not $queuedMatch.Success) {
        Write-Host '  The source plan could not be built:' -ForegroundColor Red
        foreach ($line in (Get-TextTail -Text ($text + "`n" + [string]$planResult.Errors) -Count 12)) {
            Write-Host ('  ' + $line) -ForegroundColor Gray
        }
        Write-Host ''
        Write-Host '  Press Enter to return.' -ForegroundColor DarkGray
        [void](Read-Host)
        return
    }

    $disk = Get-DiskInfo -Path $LibraryRoot
    Write-Host ('  Ready: {0} image(s), {1}' -f $queuedCount, (Format-Bytes $queuedBytes)) -ForegroundColor Cyan
    Write-Host ('  Free space: {0}' -f (Format-Bytes $disk.Free)) -ForegroundColor Gray
    if ($unresolved.Count -gt 0) {
        Write-Host ('  Skipped, source unavailable right now: {0}' -f ($unresolved -join ', ')) -ForegroundColor DarkYellow
    }
    if ($already.Count -gt 0) {
        Write-Host ('  Already present, will be checked and skipped: {0}' -f ($already -join ', ')) -ForegroundColor DarkYellow
    }
    if ($queuedCount -eq 0) {
        Write-Host ''
        Write-Host '  Nothing to download for this selection.' -ForegroundColor DarkYellow
        Write-Host '  Press Enter to return.' -ForegroundColor DarkGray
        [void](Read-Host)
        return
    }
    if ($disk.Free -gt 0 -and $queuedBytes -gt 0 -and $queuedBytes -gt $disk.Free) {
        Write-Host ''
        Write-Host ('  Not enough space: this needs {0} but only {1} is free.' -f (Format-Bytes $queuedBytes), (Format-Bytes $disk.Free)) -ForegroundColor Red
        Write-Host '  Free space or select fewer images. Press Enter to return.' -ForegroundColor Red
        [void](Read-Host)
        return
    }

    Write-Host ''
    Write-Host ('  Start the download now? [Y/n] ') -ForegroundColor White -NoNewline
    $answer = Read-Host
    if ($answer -and $answer.Trim().ToLowerInvariant().StartsWith('n')) {
        $script:Message = 'Download cancelled.'
        $script:MessageTone = 'DarkYellow'
        return
    }

    $startTime = Get-Date
    $run = Start-Engine -EngineScript $DownloadScript -EngineArgs @('-Only', ($unique -join ',')) -Tag 'download'
    $result = Wait-Engine -Run $run -Mode 'download' -Ids $unique -StartTime $startTime

    Clear-Host
    Write-Host ''
    if ($result.Detached) {
        Write-Host '  The download continues in the background.' -ForegroundColor Cyan
        Write-Host '  Reopen this menu to watch it; every file resumes where it stopped.' -ForegroundColor Gray
        Write-Host ''
        Write-Host '  Press Enter to return.' -ForegroundColor DarkGray
        [void](Read-Host)
        $script:Message = 'A download session is running in the background.'
        $script:MessageTone = 'Cyan'
        return
    }

    $outcome = Get-DownloadOutcome -Text ([string]$result.Output)
    $tail = Get-TextTail -Text ([string]$result.Output + "`n" + [string]$result.Errors) -Count 14
    if ($outcome -eq 'ok') {
        Write-Host '  Downloads finished; every completed file matched its official checksum.' -ForegroundColor Green
    } elseif ($outcome -eq 'nothing') {
        Write-Host '  Nothing needed downloading for this selection.' -ForegroundColor Green
    } else {
        Write-Host '  The download session did not finish cleanly.' -ForegroundColor Yellow
    }
    foreach ($line in $tail) { Write-Host ('  ' + $line) -ForegroundColor Gray }
    Write-Host ''
    Write-Host '  Press Enter to return.' -ForegroundColor DarkGray
    [void](Read-Host)

    if ($outcome -eq 'ok' -or $outcome -eq 'nothing') {
        $script:Message = 'Downloads completed. Press V to verify the whole library.'
        $script:MessageTone = 'Green'
    } else {
        $script:Message = 'Downloads stopped early. Press R to resume, L for the log.'
        $script:MessageTone = 'Red'
    }
}

function Invoke-VerifyFlow {
    $rows = Get-LibraryRows
    $present = @($rows | Where-Object { $_.Present })
    if ($present.Count -eq 0) {
        $script:Message = 'No images are present yet, so there is nothing to verify.'
        $script:MessageTone = 'DarkYellow'
        return
    }
    $totalBytes = [long]0
    foreach ($row in $present) { $totalBytes += $row.SizeBytes }

    Clear-Host
    Write-Host ''
    Write-Host ('  Verify {0} image(s), {1} in total?' -f $present.Count, (Format-Bytes $totalBytes)) -ForegroundColor Cyan
    Write-Host '  Every file is read once and compared with its checksum reference.' -ForegroundColor Gray
    Write-Host ''
    Write-Host '  Start verification? [Y/n] ' -ForegroundColor White -NoNewline
    $answer = Read-Host
    if ($answer -and $answer.Trim().ToLowerInvariant().StartsWith('n')) {
        $script:Message = 'Verification cancelled.'
        $script:MessageTone = 'DarkYellow'
        return
    }

    $run = Start-Engine -EngineScript $VerifyScript -EngineArgs @() -Tag 'verify'
    $result = Wait-Engine -Run $run -Mode 'output' -Title 'Verifying' -Note 'Reading each image once; large images take a few minutes.'

    Clear-Host
    Write-Host ''
    if ($result.Detached) {
        Write-Host '  Verification continues in the background.' -ForegroundColor Cyan
    } else {
        $summary = [regex]::Match([string]$result.Output, 'Passed:\s*(\d+)\s+Failed:\s*(\d+)\s+Missing:\s*(\d+)\s+No reference:\s*(\d+)')
        if ($summary.Success) {
            $failed = [int]$summary.Groups[2].Value
            $color = 'Green'
            if ($failed -gt 0) { $color = 'Red' }
            Write-Host ('  Passed {0}   Failed {1}   Missing {2}   No reference {3}' -f `
                    $summary.Groups[1].Value, $summary.Groups[2].Value, $summary.Groups[3].Value, $summary.Groups[4].Value) -ForegroundColor $color
            if ($failed -gt 0) {
                $script:Message = ('{0} image(s) failed verification. Check the log with L.' -f $failed)
                $script:MessageTone = 'Red'
            } else {
                $script:Message = 'Verification finished without mismatches.'
                $script:MessageTone = 'Green'
            }
        } else {
            Write-Host '  Verification did not report a summary.' -ForegroundColor Yellow
            $script:Message = 'Verification output could not be summarised.'
            $script:MessageTone = 'DarkYellow'
        }
        Write-Host ''
        foreach ($line in (Get-TextTail -Text ([string]$result.Output + "`n" + [string]$result.Errors) -Count 14)) {
            Write-Host ('  ' + $line) -ForegroundColor Gray
        }
    }
    Write-Host ''
    Write-Host '  Press Enter to return.' -ForegroundColor DarkGray
    [void](Read-Host)
}

function Show-LogViewer {
    Clear-Host
    Write-Host ''
    Write-Host ('  Download log: {0}' -f $DownloadLog) -ForegroundColor Cyan
    $text = Get-FileTextShared -Path $DownloadLog
    if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Host '  The log is empty - nothing has been downloaded yet.' -ForegroundColor DarkYellow
    } else {
        foreach ($line in (Get-TextTail -Text $text -Count 18)) { Write-Host ('  ' + $line.TrimEnd()) -ForegroundColor Gray }
    }
    Write-Host ''
    Write-Host ('  Verify log: {0}' -f (Split-Path -Leaf $VerifyLog)) -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  Press Enter to return.' -ForegroundColor DarkGray
    [void](Read-Host)
}

# ---------------------------------------------------------------------------
# Input
# ---------------------------------------------------------------------------
function Read-CommandLine {
    param([scriptblock]$Refresh)

    $script:KeyMode = 'console'
    try {
        if ([Console]::IsInputRedirected) { $script:KeyMode = 'line' }
        else { $null = [Console]::KeyAvailable }
    } catch { $script:KeyMode = 'line' }

    if ($script:KeyMode -eq 'line') {
        & $Refresh ''
        $answer = Read-Host ' Command'
        if ($null -eq $answer) { return 'q' }
        return $answer
    }

    $buffer = ''
    $lastRepaint = Get-Date
    while ($true) {
        $key = $null
        try {
            if ([Console]::KeyAvailable) { $key = [Console]::ReadKey($true) }
        } catch {
            $script:KeyMode = 'line'
            & $Refresh ''
            $answer = Read-Host ' Command'
            if ($null -eq $answer) { return 'q' }
            return $answer
        }

        if ($null -ne $key) {
            if ($key.Key -eq 'Enter') { return $buffer }
            elseif ($key.Key -eq 'Backspace') {
                if ($buffer.Length -gt 0) { $buffer = $buffer.Substring(0, $buffer.Length - 1) }
            } elseif ($key.Key -eq 'Escape') {
                $buffer = ''
            } elseif ($key.KeyChar -and [int]$key.KeyChar -ge 32 -and [int]$key.KeyChar -lt 127) {
                if ($buffer.Length -lt 60) { $buffer += $key.KeyChar }
            }
            & $Refresh $buffer
            $lastRepaint = Get-Date
        } else {
            if (((Get-Date) - $lastRepaint).TotalMilliseconds -ge 4000) {
                & $Refresh $buffer
                $lastRepaint = Get-Date
            }
            Start-Sleep -Milliseconds 70
        }
    }
}

function ConvertTo-Selection {
    param([string]$Text, [object[]]$Rows)

    $wanted = @()
    $problems = @()
    foreach ($chunk in ($Text -split '[,\s]+')) {
        if ([string]::IsNullOrWhiteSpace($chunk)) { continue }
        if ($chunk -match '^(\d+)-(\d+)$') {
            $from = [int]$matches[1]
            $to = [int]$matches[2]
            if ($from -gt $to) { $swap = $from; $from = $to; $to = $swap }
            for ($i = $from; $i -le $to; $i++) { $wanted += $i }
        } elseif ($chunk -match '^\d+$') {
            $wanted += [int]$chunk
        } else {
            $problems += $chunk
        }
    }

    $ids = @()
    foreach ($number in $wanted) {
        $row = @($Rows | Where-Object { $_.Index -eq $number })
        if ($row.Count -eq 0) { $problems += [string]$number } else { $ids += $row[0].Id }
    }

    return [pscustomobject]@{ Ids = @($ids | Sort-Object -Unique); Problems = $problems }
}

# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------
$script:KeyMode = 'console'
$script:Message = 'Press a number to select an image, then D to download.'
$script:MessageTone = 'DarkGray'

$script:HealthProblems = @(Get-LibraryHealth)
if ($script:HealthProblems.Count -gt 0) {
    $script:Message = ('The library is incomplete: ' + ($script:HealthProblems -join '; ') + '. Copy the missing files, or press V to check every image.')
    $script:MessageTone = 'Red'
}

# Remove stale scratch output from earlier sessions; leave anything a detached
# engine may still be writing to.
try {
    $cutoff = (Get-Date).AddDays(-2)
    foreach ($file in @(Get-ChildItem -LiteralPath $TmpDir -File -ErrorAction SilentlyContinue)) {
        if ($file.LastWriteTime -lt $cutoff) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue }
    }
} catch { }

while ($true) {
    $rows = Get-LibraryRows
    $currentRows = $rows
    # Each command starts on a clean screen: flows print their own output.
    $script:FrameHeight = 0

    $refresh = {
        param($buffer)
        $snapshot = $currentRows
        Show-Dashboard -Rows $snapshot -Command $buffer -Message $script:Message -Tone $script:MessageTone
    }

    & $refresh ''
    $command = Read-CommandLine -Refresh $refresh
    $command = ([string]$command).Trim()
    $script:Message = ''
    $script:MessageTone = 'Gray'

    if ([string]::IsNullOrWhiteSpace($command)) { continue }
    $lower = $command.ToLowerInvariant()

    if ($lower -eq 'q' -or $lower -eq 'quit' -or $lower -eq 'exit') {
        Write-Host ''
        Write-Host '  Leaving the menu. Downloads already started keep running in the background.' -ForegroundColor Cyan
        Write-Host '  Nothing is left half-written: partial files resume next time.' -ForegroundColor Gray
        Write-Host ''
        break
    }

    if ($lower -eq 'a' -or $lower -eq 'all') {
        $downloadable = Get-DownloadableIds -Rows $currentRows
        foreach ($id in $downloadable) { $script:Selected[$id] = $true }
        $script:Message = ('Selected all {0} downloadable image(s).' -f $downloadable.Count)
        $script:MessageTone = 'Cyan'
        continue
    }

    if ($lower -eq 'n' -or $lower -eq 'none') {
        $script:Selected = @{}
        $script:Message = 'Selection cleared.'
        $script:MessageTone = 'Gray'
        continue
    }

    if ($lower -eq 'd' -or $lower -eq 'download') {
        $ids = @($script:Selected.Keys | Where-Object { $script:Selected[$_] })
        if ($ids.Count -eq 0) {
            $ids = Get-DownloadableIds -Rows $currentRows
            if ($ids.Count -eq 0) {
                $script:Message = 'Nothing left to download: every managed image is present.'
                $script:MessageTone = 'Green'
                continue
            }
        }
        Invoke-DownloadFlow -Ids $ids
        $script:Selected = @{}
        continue
    }

    if ($lower -eq 'r' -or $lower -eq 'resume') {
        $partials = @($currentRows | Where-Object { $_.PartialBytes -gt 0 -and -not $_.Present } | ForEach-Object { $_.Id })
        if ($partials.Count -eq 0) {
            $script:Message = 'No interrupted downloads found.'
            $script:MessageTone = 'DarkGray'
            continue
        }
        Invoke-DownloadFlow -Ids $partials
        continue
    }

    if ($lower -eq 'v' -or $lower -eq 'verify') {
        Invoke-VerifyFlow
        continue
    }

    if ($lower -eq 'l' -or $lower -eq 'log' -or $lower -eq 'logs') {
        Show-LogViewer
        continue
    }

    $selection = ConvertTo-Selection -Text $command -Rows $currentRows
    if ($selection.Problems.Count -gt 0) {
        $script:Message = ('Not a known entry: {0}. Use the numbers in the list.' -f ($selection.Problems -join ', '))
        $script:MessageTone = 'Red'
        continue
    }

    $blocked = @()
    foreach ($id in $selection.Ids) {
        $row = @($currentRows | Where-Object { $_.Id -eq $id })[0]
        if ($row.Mode -ne 'managed') {
            $why = 'unavailable upstream; no download is offered'
            if ($row.Mode -eq 'manual') { $why = 'supplied manually; copy the ISO and press V to verify it' }
            $blocked += ('{0} - {1}' -f $row.Name, $why)
            continue
        }
        if ($script:Selected.ContainsKey($id) -and $script:Selected[$id]) { $script:Selected.Remove($id) }
        else { $script:Selected[$id] = $true }
    }
    if ($blocked.Count -gt 0) {
        $script:Message = ($blocked -join ' | ')
        $script:MessageTone = 'DarkYellow'
    } else {
        $count = @($script:Selected.Keys | Where-Object { $script:Selected[$_] }).Count
        $script:Message = ('{0} image(s) selected. Press D to download, or A for all.' -f $count)
        $script:MessageTone = 'Cyan'
    }
}

exit 0
