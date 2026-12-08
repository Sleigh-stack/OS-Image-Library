#Requires -Version 5.1
<#
.SYNOPSIS
    Download manager for the portable Ventoy multiboot library.

.DESCRIPTION
    Resolves the current official release of every managed image described in
    manifest.json, downloads it with HTTP range resume, retries failed attempts,
    and verifies the result against the official checksum before it is kept.

    All paths are derived from $PSScriptRoot, so the library keeps working after
    the folder is copied to the root of the Ventoy drive and the drive letter
    changes. Nothing outside this library folder is read or written.

    State is kept in Persistence\download-state.json and partial data in
    <target>.part, so an interrupted run (including a reboot) resumes where it
    stopped.

.PARAMETER DryRun
    Resolve sources and print the full plan. No image is downloaded and no file
    is written.

.PARAMETER Only
    One or more item ids (or unique id / name fragments) from manifest.json.

.PARAMETER Category
    Restrict to one manifest category: General, Security, Experimental,
    Lightweight or Recovery.

.PARAMETER MaxConcurrent
    Number of simultaneous downloads. Defaults to settings.maxConcurrent in the
    manifest (2).

.PARAMETER Force
    Ignore existing images and partial files; start over from zero.

.PARAMETER TrustExisting
    Skip hashing an image that is already present and treat it as complete.
    Faster, but it does not prove the file is intact.

.EXAMPLE
    .\download.ps1 -DryRun

.EXAMPLE
    .\download.ps1 -Category General

.EXAMPLE
    .\download.ps1 -Only ubuntu-desktop,systemrescue
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string[]]$Only,
    [string]$Category,
    [int]$MaxConcurrent = 0,
    [switch]$Force,
    [switch]$TrustExisting
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# ---------------------------------------------------------------------------
# Library layout (drive-letter independent)
# ---------------------------------------------------------------------------
$ScriptsDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptsDir)) {
    $ScriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$LibraryRoot = Split-Path -Parent $ScriptsDir
$ManifestPath = Join-Path $ScriptsDir 'manifest.json'
$ChecksumDir = Join-Path $LibraryRoot 'Checksums'
$LogDir = Join-Path $LibraryRoot 'Logs'
$StateDir = Join-Path $LibraryRoot 'Persistence'
$StatePath = Join-Path $StateDir 'download-state.json'
$ProgressDir = Join-Path $LogDir 'progress'
$LogPath = Join-Path $LogDir 'download.log'
# Scratch space for unpacking archives, deliberately outside the ISO\ tree.
$ExtractBase = Join-Path $StateDir 'extract'

foreach ($dir in @($ChecksumDir, $LogDir, $StateDir, $ProgressDir)) {
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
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

function Format-Eta {
    param([double]$Seconds)
    if ([double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds) -or $Seconds -le 0) { return '--:--' }
    if ($Seconds -gt 86400) { return '>24h' }
    $ts = [TimeSpan]::FromSeconds([Math]::Round($Seconds))
    if ($ts.TotalHours -ge 1) { return ('{0}:{1:00}:{2:00}' -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds) }
    return ('{0:00}:{1:00}' -f $ts.Minutes, $ts.Seconds)
}

function Format-Bar {
    param([double]$Percent, [int]$Width = 24)
    if ($Percent -lt 0) { $Percent = 0 }
    if ($Percent -gt 100) { $Percent = 100 }
    $filled = [int][Math]::Floor(($Percent / 100) * $Width)
    if ($filled -gt $Width) { $filled = $Width }
    return ('[' + ('#' * $filled) + ('.' * ($Width - $filled)) + ']')
}

function Get-Text {
    param([string]$Url, [int]$Attempts = 3)
    $lastError = $null
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'VentoyLibrary/1.0' }
            $content = $response.Content
            if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
            return [string]$content
        } catch {
            $lastError = $_
            if ($i -lt $Attempts) { Start-Sleep -Seconds (2 * $i) }
        }
    }
    throw ('Could not read {0}: {1}' -f $Url, $lastError.Exception.Message)
}

function Compare-VersionText {
    param([string]$Left, [string]$Right)
    if ([string]::IsNullOrEmpty($Left) -and [string]::IsNullOrEmpty($Right)) { return 0 }
    if ([string]::IsNullOrEmpty($Left)) { return -1 }
    if ([string]::IsNullOrEmpty($Right)) { return 1 }
    $a = @($Left -split '[^0-9]+' | Where-Object { $_ -ne '' } | ForEach-Object { [int]$_ })
    $b = @($Right -split '[^0-9]+' | Where-Object { $_ -ne '' } | ForEach-Object { [int]$_ })
    $count = [Math]::Max($a.Count, $b.Count)
    for ($i = 0; $i -lt $count; $i++) {
        $x = 0; $y = 0
        if ($i -lt $a.Count) { $x = $a[$i] }
        if ($i -lt $b.Count) { $y = $b[$i] }
        if ($x -lt $y) { return -1 }
        if ($x -gt $y) { return 1 }
    }
    return 0
}

function Select-FromSumsText {
    param([string]$Text, [string]$Match, [string]$VersionPattern)
    $best = $null
    $bestVersion = $null
    foreach ($rawLine in ($Text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0) { continue }
        if ($line.StartsWith('#')) { continue }
        if ($line -notmatch '^([0-9A-Fa-f]{32,128})\s+\*?\s*(.+)$') { continue }
        $hash = $Matches[1]
        $fileName = $Matches[2].Trim()
        if ($fileName -notmatch $Match) { continue }
        $version = $null
        if ($VersionPattern) {
            if ($fileName -match $VersionPattern) { $version = $Matches[1] }
        }
        if ($null -eq $best -or (Compare-VersionText $version $bestVersion) -gt 0) {
            $best = [pscustomobject]@{ Hash = $hash; FileName = $fileName; Version = $version }
            $bestVersion = $version
        }
    }
    return $best
}

function Get-RemoteSize {
    param([string]$Url)
    try {
        $request = [Net.HttpWebRequest]::Create($Url)
        $request.Method = 'HEAD'
        $request.Timeout = 20000
        $request.AllowAutoRedirect = $true
        $request.UserAgent = 'VentoyLibrary/1.0'
        $response = $request.GetResponse()
        $size = $response.ContentLength
        $response.Close()
        if ($size -gt 0) { return [long]$size }
    } catch { }
    return [long]0
}

# ---------------------------------------------------------------------------
# Resolvers: each returns Url, Hash, HashType, FileName, Version
# ---------------------------------------------------------------------------
function Resolve-SumsIndex {
    param($Source)
    $text = Get-Text -Url $Source.indexUrl
    $best = Select-FromSumsText -Text $text -Match $Source.match -VersionPattern (Get-Prop $Source 'versionPattern')
    if ($null -eq $best) { throw ('no file in {0} matched {1}' -f $Source.indexUrl, $Source.match) }
    return [pscustomobject]@{
        Url      = ($Source.urlBase + $best.FileName)
        Hash     = $best.Hash
        HashType = 'sha256'
        FileName = $best.FileName
        Version  = $best.Version
    }
}

function Resolve-ListingSums {
    param($Source)
    $html = Get-Text -Url $Source.listingUrl
    $bestDir = $null
    $bestVersion = $null
    foreach ($match in [regex]::Matches($html, $Source.dirPattern)) {
        $dir = $match.Groups[1].Value
        if ($null -eq $bestDir -or (Compare-VersionText $dir $bestVersion) -gt 0) {
            $bestDir = $dir
            $bestVersion = $dir
        }
    }
    if ($null -eq $bestDir) { throw ('no release directory found on {0}' -f $Source.listingUrl) }
    $baseUrl = $Source.listingUrl
    if (-not $baseUrl.EndsWith('/')) { $baseUrl = $baseUrl + '/' }
    $baseUrl = $baseUrl + $bestDir + '/'
    $text = Get-Text -Url ($baseUrl + $Source.sumsFile)
    $best = Select-FromSumsText -Text $text -Match $Source.match -VersionPattern (Get-Prop $Source 'versionPattern')
    if ($null -eq $best) { throw ('no file in {0} matched {1}' -f ($baseUrl + $Source.sumsFile), $Source.match) }
    return [pscustomobject]@{
        Url      = ($baseUrl + $best.FileName)
        Hash     = $best.Hash
        HashType = 'sha256'
        FileName = $best.FileName
        Version  = $best.Version
    }
}

function Resolve-ListingSidecar {
    param($Source)
    # Newest dated build directory, then the ISO inside it plus its own checksum
    # file next to it. Used where upstream keeps "latest" links stale.
    $base = $Source.listingUrl
    if (-not $base.EndsWith('/')) { $base = $base + '/' }
    $html = Get-Text -Url $base

    # A listing may put several links on one line, so every match is scanned
    # rather than relying on the first match in each line.
    $bestDir = $null
    $bestVersion = $null
    foreach ($match in [regex]::Matches($html, $Source.dirPattern)) {
        $dir = $match.Groups[1].Value
        if ($null -eq $bestDir -or (Compare-VersionText $dir $bestVersion) -gt 0) {
            $bestDir = $dir
            $bestVersion = $dir
        }
    }
    if ($null -eq $bestDir) { throw ('no release directory found on {0}' -f $base) }

    $versionUrl = $base + $bestDir + '/'
    $listing = Get-Text -Url $versionUrl
    $bestFile = $null
    foreach ($match in [regex]::Matches($listing, 'href="([^"]+)"')) {
        $name = $match.Groups[1].Value
        if ($name -notmatch $Source.isoMatch) { continue }
        $bestFile = $name
        break
    }
    if (-not $bestFile) { throw ('no ISO matching {0} in {1}' -f $Source.isoMatch, $versionUrl) }

    $isoUrl = $versionUrl + $bestFile
    $suffix = '.sha256'
    if ($Source.checksumSuffix) { $suffix = [string]$Source.checksumSuffix }
    $checksumUrl = $isoUrl + $suffix
    $text = Get-Text -Url $checksumUrl

    $hash = $null
    foreach ($rawLine in ($text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0) { continue }
        if ($line -notmatch '^([0-9A-Fa-f]{32,128})') { continue }
        $hash = $Matches[1]
        break
    }
    if ([string]::IsNullOrEmpty($hash)) { throw ('no checksum found in {0}' -f $checksumUrl) }

    $hashType = 'sha256'
    if ($hash.Length -eq 128) { $hashType = 'sha512' }

    return [pscustomobject]@{
        Url      = $isoUrl
        Hash     = $hash
        HashType = $hashType
        FileName = $bestFile
        Version  = $bestDir
    }
}

function Resolve-Sidecar {
    param($Source)
    $text = Get-Text -Url $Source.checksumUrl
    $hash = $null
    $fileName = $null
    foreach ($rawLine in ($text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0) { continue }
        if ($line.StartsWith('#')) { continue }
        if ($line -notmatch '^([0-9A-Fa-f]{32,128})\s+\*?\s*(.*)$') { continue }
        $hash = $Matches[1]
        $fileName = $Matches[2].Trim()
        break
    }
    if ([string]::IsNullOrEmpty($hash)) { throw ('no checksum found in {0}' -f $Source.checksumUrl) }
    if ([string]::IsNullOrEmpty($fileName)) { $fileName = [IO.Path]::GetFileName(([Uri]$Source.isoUrl).AbsolutePath) }
    $hashType = 'sha256'
    if ($hash.Length -eq 128) { $hashType = 'sha512' }
    return [pscustomobject]@{
        Url      = $Source.isoUrl
        Hash     = $hash
        HashType = $hashType
        FileName = $fileName
        Version  = $null
    }
}

function Resolve-FedoraJson {
    param($Source)
    $json = Get-Text -Url $Source.indexUrl | ConvertFrom-Json
    $best = $null
    $bestVersion = $null
    foreach ($release in $json) {
        $version = [string](Get-Prop $release 'version')
        if ($version -notmatch '^[0-9]+(\.[0-9]+)*$') { continue }
        $variant = [string](Get-Prop $release 'variant')
        if ($variant -ne $Source.variant) { continue }
        $subvariant = [string](Get-Prop $release 'subvariant')
        if ($Source.subvariant -and $subvariant -ne $Source.subvariant) { continue }
        $arch = [string](Get-Prop $release 'arch')
        if ($arch -ne $Source.arch) { continue }
        $link = [string](Get-Prop $release 'link')
        if ($link -notmatch '\.iso$') { continue }
        if ($link -notmatch 'Live') { continue }
        $sha = [string](Get-Prop $release 'sha256')
        if ([string]::IsNullOrEmpty($sha)) { continue }
        if ($null -eq $best -or (Compare-VersionText $version $bestVersion) -gt 0) {
            $best = [pscustomobject]@{
                Url      = $link
                Hash     = $sha
                HashType = 'sha256'
                FileName = [IO.Path]::GetFileName(([Uri]$link).AbsolutePath)
                Version  = $version
            }
            $bestVersion = $version
        }
    }
    if ($null -eq $best) { throw ('no {0} {1} ISO found in {2}' -f $Source.variant, $Source.arch, $Source.indexUrl) }
    return $best
}

function Resolve-GpartedChecksums {
    param($Source)
    $text = Get-Text -Url $Source.checksumFile
    $inSha256 = $false
    $best = $null
    foreach ($rawLine in ($text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line -match '^#+\s*SHA256SUMS\s*:') { $inSha256 = $true; continue }
        if ($line -match '^#+\s*[A-Z0-9]+\s*:') { if ($inSha256) { break } else { continue } }
        if (-not $inSha256) { continue }
        if ($line.Length -eq 0) { continue }
        if ($line -notmatch '^([0-9A-Fa-f]{64})\s+\*?\s*(.+)$') { continue }
        $hash = $Matches[1]
        $fileName = $Matches[2].Trim()
        if ($fileName -notmatch $Source.match) { continue }
        $best = [pscustomobject]@{
            Url      = ($Source.urlBase + $fileName)
            Hash     = $hash
            HashType = 'sha256'
            FileName = $fileName
            Version  = $null
        }
        break
    }
    if ($null -eq $best) { throw ('no matching ISO in {0}' -f $Source.checksumFile) }
    return $best
}

function Resolve-ZipSums {
    param($Source)
    $text = Get-Text -Url $Source.indexUrl
    $best = $null
    foreach ($rawLine in ($text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0) { continue }
        if ($line -notmatch '^([0-9A-Fa-f]{32,128})\s+\*?\s*(.+)$') { continue }
        $hash = $Matches[1]
        $fileName = $Matches[2].Trim()
        if ($fileName -notmatch $Source.match) { continue }
        $best = [pscustomobject]@{
            Url      = ($Source.urlBase + $fileName)
            Hash     = $hash
            HashType = 'sha256'
            FileName = [IO.Path]::GetFileName($fileName)
            Version  = $null
        }
        break
    }
    if ($null -eq $best) { throw ('no matching archive in {0}' -f $Source.indexUrl) }
    return $best
}

function Resolve-SourceForgeRss {
    param($Source)
    $raw = Get-Text -Url $Source.rssUrl
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($raw)
    $best = $null
    $bestDate = [datetime]::MinValue
    foreach ($node in $xml.SelectNodes('//item')) {
        $linkNode = $node.SelectSingleNode('link')
        if ($null -eq $linkNode) { continue }
        $link = $linkNode.InnerText
        if ($link -notmatch $Source.isoMatch) { continue }
        $date = [datetime]::MinValue
        $dateNode = $node.SelectSingleNode('pubDate')
        if ($null -ne $dateNode) {
            try { $date = [datetime]::Parse($dateNode.InnerText, [Globalization.CultureInfo]::InvariantCulture) } catch { }
        }
        if ($null -eq $best -or $date -gt $bestDate) {
            $best = $link
            $bestDate = $date
        }
    }
    if ([string]::IsNullOrEmpty($best)) { throw ('no ISO published in {0}' -f $Source.rssUrl) }

    # SourceForge item links end in /download; the file name comes before it.
    $cleanUrl = $best -replace '/download/?$', ''
    $fileName = [IO.Path]::GetFileName(([Uri]$cleanUrl).AbsolutePath)
    $hash = $null
    $hashType = 'sha256'

    if ($Source.checksumMode -eq 'list') {
        if ($Source.hashType) { $hashType = $Source.hashType }
        $text = Get-Text -Url $Source.checksumUrl
        foreach ($rawLine in ($text -split "`r?`n")) {
            $line = $rawLine.Trim()
            if ($line.Length -eq 0) { continue }
            if ($line -notmatch '^([0-9A-Fa-f]{32,128})\s+\*?\s*(.+)$') { continue }
            $candidate = $Matches[2].Trim()
            $candidate = $candidate -replace '^\./', ''
            if (([IO.Path]::GetFileName($candidate)) -ne $fileName) { continue }
            $hash = $Matches[1]
            break
        }
        if ([string]::IsNullOrEmpty($hash)) { throw ('{0} is not listed in {1}' -f $fileName, $Source.checksumUrl) }
    } else {
        $sidecarUrl = $best -replace '/download$', '.sha256/download'
        $text = Get-Text -Url $sidecarUrl
        foreach ($rawLine in ($text -split "`r?`n")) {
            $line = $rawLine.Trim()
            if ($line.Length -eq 0) { continue }
            if ($line -notmatch '^([0-9A-Fa-f]{32,128})') { continue }
            $hash = $Matches[1]
            break
        }
        if ([string]::IsNullOrEmpty($hash)) { throw ('no checksum published next to {0}' -f $fileName) }
    }

    if ($hash.Length -eq 128) { $hashType = 'sha512' }

    return [pscustomobject]@{
        Url      = $best
        Hash     = $hash
        HashType = $hashType
        FileName = $fileName
        Version  = $fileName
    }
}

function Resolve-Item {
    param($Item)
    $source = Get-Prop $Item 'resolve'
    if ($null -eq $source) { throw 'no resolver configured' }
    $type = [string](Get-Prop $source 'type')
    switch ($type) {
        'sums-index'          { return Resolve-SumsIndex -Source $source }
        'listing-sums'        { return Resolve-ListingSums -Source $source }
        'listing-sidecar'     { return Resolve-ListingSidecar -Source $source }
        'sidecar'             { return Resolve-Sidecar -Source $source }
        'fedora-json'         { return Resolve-FedoraJson -Source $source }
        'gparted-checksums'   { return Resolve-GpartedChecksums -Source $source }
        'zip-sums'            { return Resolve-ZipSums -Source $source }
        'sf-rss'              { return Resolve-SourceForgeRss -Source $source }
        default               { throw ('unsupported resolver type "{0}"' -f $type) }
    }
}

# ---------------------------------------------------------------------------
# Worker: one download, executed in a background job (self-contained)
# ---------------------------------------------------------------------------
$DownloadCore = {
    param(
        [string]$Id,
        [string]$Url,
        [string]$DestPath,
        [string]$PartPath,
        [string]$ExpectedHash,
        [string]$HashType,
        [string]$Kind,
        [string]$ProgressPath,
        [string]$LogPath,
        [int]$Retries,
        [int]$RetryDelay,
        [int]$BufferSize,
        [string]$UserAgent,
        [string]$ExtractDir
    )

    $ErrorActionPreference = 'Stop'
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

    function Write-Log([string]$Message) {
        $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Id, $Message
        try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch { }
    }

    function Write-ProgressFile([hashtable]$Data) {
        $Data['id'] = $Id
        $Data['updatedUtc'] = (Get-Date).ToUniversalTime().ToString('o')
        try {
            $json = $Data | ConvertTo-Json -Compress
            Set-Content -LiteralPath $ProgressPath -Value $json -Encoding UTF8
        } catch { }
    }

    $algorithm = 'SHA256'
    if ($HashType -eq 'sha512') { $algorithm = 'SHA512' }
    $expected = $ExpectedHash
    if ($expected) { $expected = $expected.ToLowerInvariant() }

    $attempt = 0
    $done = $false
    $finalHash = $null
    $isoHash = $null
    $bytesNow = [long]0
    $totalBytes = [long]0

    while ((-not $done) -and ($attempt -lt $Retries)) {
        $attempt++
        try {
            $existing = [long]0
            if (Test-Path -LiteralPath $PartPath) { $existing = (Get-Item -LiteralPath $PartPath).Length }

            $skipTransfer = $false
            if ($existing -gt 0 -and $totalBytes -gt 0 -and $existing -ge $totalBytes) {
                Write-Log 'partial file already holds the full expected length, verifying it'
                $skipTransfer = $true
                $bytesNow = $existing
            }

            if (-not $skipTransfer) {

            Write-ProgressFile @{
                status = 'running'; attempt = $attempt; bytes = $existing; total = $totalBytes
                speedBytesPerSecond = 0; etaSeconds = -1; message = 'connecting'
            }

            $request = [Net.HttpWebRequest]::Create($Url)
            $request.Method = 'GET'
            $request.AllowAutoRedirect = $true
            $request.Timeout = 30000
            $request.ReadWriteTimeout = 120000
            $request.UserAgent = $UserAgent
            if ($existing -gt 0) {
                $request.AddRange([long]$existing)
                Write-Log ('attempt {0}: resuming at {1} bytes' -f $attempt, $existing)
            } else {
                Write-Log ('attempt {0}: starting download from {1}' -f $attempt, $Url)
            }

            try {
                $response = $request.GetResponse()
            } catch [System.Net.WebException] {
                $statusCode = 0
                if ($null -ne $_.Exception.Response) { $statusCode = [int]$_.Exception.Response.StatusCode }
                if ($existing -gt 0 -and $statusCode -eq 416) {
                    # The range starts at or past the end, so the partial file is complete.
                    Write-Log 'server reports the partial file already covers the whole resource, verifying it'
                    $skipTransfer = $true
                    $bytesNow = $existing
                    $totalBytes = $existing
                } else {
                    throw
                }
            }

            if (-not $skipTransfer) {

            $isPartial = ($response.StatusCode -eq [Net.HttpStatusCode]::PartialContent)
            $length = $response.ContentLength

            if ($existing -gt 0 -and -not $isPartial) {
                Write-Log 'server ignored the range request, restarting from zero'
                $existing = 0
            }

            if ($length -ge 0) { $totalBytes = $existing + $length }

            $mode = [IO.FileMode]::Append
            $fileStream = [IO.File]::Open($PartPath, $mode, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $responseStream = $response.GetResponseStream()
            $buffer = New-Object byte[] $BufferSize

            $bytesNow = $existing
            $lastTick = Get-Date
            $lastBytes = $existing
            $speed = [double]0
            $tickSeconds = 1.0

            try {
                while (($read = $responseStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $fileStream.Write($buffer, 0, $read)
                    $bytesNow += $read
                    $now = Get-Date
                    $elapsed = ($now - $lastTick).TotalSeconds
                    if ($elapsed -ge $tickSeconds) {
                        $instant = ($bytesNow - $lastBytes) / $elapsed
                        if ($speed -le 0) { $speed = $instant } else { $speed = (0.7 * $speed) + (0.3 * $instant) }
                        $lastTick = $now
                        $lastBytes = $bytesNow
                        $eta = -1
                        if ($totalBytes -gt 0 -and $speed -gt 0) {
                            $eta = ($totalBytes - $bytesNow) / $speed
                        }
                        Write-ProgressFile @{
                            status = 'running'; attempt = $attempt; bytes = $bytesNow; total = $totalBytes
                            speedBytesPerSecond = [Math]::Round($speed); etaSeconds = [Math]::Round($eta); message = 'downloading'
                        }
                    }
                }
            } finally {
                $fileStream.Flush()
                $fileStream.Close()
                $fileStream.Dispose()
                $responseStream.Close()
                $response.Close()
            }

            }

            }

            if ($totalBytes -gt 0 -and $bytesNow -lt $totalBytes) {
                throw ('transfer ended early: {0} of {1} bytes' -f $bytesNow, $totalBytes)
            }

            Write-ProgressFile @{
                status = 'verifying'; attempt = $attempt; bytes = $bytesNow; total = $totalBytes
                speedBytesPerSecond = 0; etaSeconds = -1; message = 'verifying checksum'
            }

            $finalHash = (Get-FileHash -LiteralPath $PartPath -Algorithm $algorithm).Hash.ToLowerInvariant()
            if ($expected -and ($finalHash -ne $expected)) {
                Remove-Item -LiteralPath $PartPath -Force
                throw ('checksum mismatch (expected {0}, got {1}); partial file discarded' -f $expected, $finalHash)
            }

            if ($Kind -eq 'zip') {
                Write-ProgressFile @{
                    status = 'extracting'; attempt = $attempt; bytes = $bytesNow; total = $totalBytes
                    speedBytesPerSecond = 0; etaSeconds = -1; message = 'extracting ISO'
                }
                # Extraction happens outside ISO\ on purpose: Ventoy scans that tree
                # recursively, so a temporary ISO there could be listed as bootable.
                $extractDir = $ExtractDir
                if ([string]::IsNullOrEmpty($extractDir)) { $extractDir = $DestPath + '.extract' }
                if (Test-Path -LiteralPath $extractDir) { Remove-Item -LiteralPath $extractDir -Recurse -Force }
                New-Item -ItemType Directory -Path $extractDir -Force | Out-Null

                # The partial file is named *.part, so Expand-Archive would refuse it.
                # ZipFile works on any name; if the assembly is unavailable, the file is
                # copied to a *.zip name for Expand-Archive instead.
                $extracted = $false
                try {
                    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
                    [System.IO.Compression.ZipFile]::ExtractToDirectory($PartPath, $extractDir)
                    $extracted = $true
                } catch {
                    Write-Log ('ZipFile extraction failed ({0}), falling back to Expand-Archive' -f $_.Exception.Message)
                }
                if (-not $extracted) {
                    $zipCopy = Join-Path (Split-Path -Parent $PartPath) ([IO.Path]::GetFileNameWithoutExtension($DestPath) + '.download.zip')
                    Copy-Item -LiteralPath $PartPath -Destination $zipCopy -Force
                    try {
                        Expand-Archive -LiteralPath $zipCopy -DestinationPath $extractDir -Force
                        $extracted = $true
                    } finally {
                        if (Test-Path -LiteralPath $zipCopy) { Remove-Item -LiteralPath $zipCopy -Force -ErrorAction SilentlyContinue }
                    }
                }
                if (-not $extracted) { throw 'could not extract the downloaded archive' }

                $isoFile = Get-ChildItem -LiteralPath $extractDir -Filter '*.iso' -Recurse -File | Select-Object -First 1
                if ($null -eq $isoFile) { throw 'archive did not contain an ISO file' }
                if (Test-Path -LiteralPath $DestPath) { Remove-Item -LiteralPath $DestPath -Force }
                Move-Item -LiteralPath $isoFile.FullName -Destination $DestPath -Force
                Remove-Item -LiteralPath $extractDir -Recurse -Force
                Remove-Item -LiteralPath $PartPath -Force
                Write-Log ('extracted {0} from the verified archive' -f $isoFile.Name)
                # The official checksum covers the archive; this hash covers the ISO it contained.
                $isoHash = (Get-FileHash -LiteralPath $DestPath -Algorithm $algorithm).Hash.ToLowerInvariant()
                Write-Log ('extracted ISO hash: {0} {1}' -f $algorithm, $isoHash)
            } else {
                if (Test-Path -LiteralPath $DestPath) { Remove-Item -LiteralPath $DestPath -Force }
                Move-Item -LiteralPath $PartPath -Destination $DestPath -Force
            }

            $done = $true
            Write-Log ('completed: {0} bytes, {1} {2}' -f $bytesNow, $algorithm, $finalHash)
            Write-ProgressFile @{
                status = 'done'; attempt = $attempt; bytes = $bytesNow; total = $bytesNow
                speedBytesPerSecond = 0; etaSeconds = 0; message = 'done'
                hash = $finalHash; isoHash = $isoHash; hashType = $HashType; file = $DestPath
            }
        } catch {
            $message = $_.Exception.Message
            Write-Log ('attempt {0} failed: {1}' -f $attempt, $message)
            if (-not $done) {
                if ($message -match 'checksum mismatch') {
                    if (Test-Path -LiteralPath $PartPath) { Remove-Item -LiteralPath $PartPath -Force -ErrorAction SilentlyContinue }
                }
                Write-ProgressFile @{
                    status = 'retrying'; attempt = $attempt; bytes = $bytesNow; total = $totalBytes
                    speedBytesPerSecond = 0; etaSeconds = -1; message = $message
                }
                if ($attempt -lt $Retries) { Start-Sleep -Seconds ($RetryDelay * $attempt) }
            }
            if ($attempt -ge $Retries -and -not $done) {
                if ($ExtractDir -and (Test-Path -LiteralPath $ExtractDir)) {
                    Remove-Item -LiteralPath $ExtractDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                Write-ProgressFile @{
                    status = 'failed'; attempt = $attempt; bytes = $bytesNow; total = $totalBytes
                    speedBytesPerSecond = 0; etaSeconds = -1; message = $message
                }
                return [pscustomobject]@{ Id = $Id; Status = 'failed'; Message = $message; Hash = $null }
            }
        }
    }

    if ($done) {
        return [pscustomobject]@{ Id = $Id; Status = 'done'; Message = 'ok'; Hash = $finalHash; IsoHash = $isoHash; Bytes = $bytesNow }
    }
    return [pscustomobject]@{ Id = $Id; Status = 'failed'; Message = 'exhausted retries'; Hash = $null }
}

# ---------------------------------------------------------------------------
# Checksum reference files (Checksums\<id>.sha256 / .sha512)
# ---------------------------------------------------------------------------
function Save-ChecksumReference {
    param($Item, [string]$Url, [string]$Hash, [string]$HashType, [string]$OfficialHash, [string]$OfficialFileName)
    $extension = 'sha256'
    if ($HashType -eq 'sha512') { $extension = 'sha512' }
    $path = Join-Path $ChecksumDir ('{0}.{1}' -f $Item.id, $extension)
    $fileName = [IO.Path]::GetFileName($Item.isoPath)
    $lines = @(
        ('# id: {0}' -f $Item.id),
        ('# name: {0}' -f $Item.name),
        ('# source: {0}' -f $Url),
        ('# resolved: {0}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')),
        ('# algorithm: {0}' -f $HashType)
    )
    if ($OfficialHash) {
        # The published checksum covers a distribution archive, not the ISO inside it.
        $lines += ('# covers: extracted ISO (hash computed after the verified archive was unpacked)')
        $lines += ('# official-archive: {0} {1}' -f $HashType, $OfficialHash.ToLowerInvariant())
        if ($OfficialFileName) { $lines += ('# official-archive-name: {0}' -f $OfficialFileName) }
    }
    $lines += ('{0} *{1}' -f $Hash.ToLowerInvariant(), $fileName)
    Set-Content -LiteralPath $path -Value $lines -Encoding UTF8
    Write-Log ('checksum reference written: {0}' -f $path)
}

function Read-LocalReference {
    param([string]$Id)
    foreach ($extension in @('sha256', 'sha512', 'sha1', 'md5')) {
        $path = Join-Path $ChecksumDir ('{0}.{1}' -f $Id, $extension)
        if (-not (Test-Path -LiteralPath $path)) { continue }
        foreach ($rawLine in (Get-Content -LiteralPath $path)) {
            $line = $rawLine.Trim()
            if ($line.Length -eq 0) { continue }
            if ($line.StartsWith('#')) { continue }
            if ($line -notmatch '^([0-9A-Fa-f]{32,128})\s+\*?\s*(.+)$') { continue }
            $algorithm = 'SHA256'
            if ($Matches[1].Length -eq 128) { $algorithm = 'SHA512' }
            elseif ($Matches[1].Length -eq 40) { $algorithm = 'SHA1' }
            elseif ($Matches[1].Length -eq 32) { $algorithm = 'MD5' }
            return [pscustomobject]@{ Hash = $Matches[1].ToLowerInvariant(); Algorithm = $algorithm; Path = $path }
        }
    }
    return $null
}

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
function Read-State {
    if (-not (Test-Path -LiteralPath $StatePath)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $StatePath -Raw
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $object = $raw | ConvertFrom-Json
        $map = @{}
        if ($null -ne $object) {
            foreach ($property in $object.PSObject.Properties) {
                $entryMap = @{}
                if ($null -ne $property.Value) {
                    foreach ($sub in $property.Value.PSObject.Properties) { $entryMap[$sub.Name] = $sub.Value }
                }
                $map[$property.Name] = $entryMap
            }
        }
        return $map
    } catch {
        Write-Log ('could not read state file, starting fresh: {0}' -f $_.Exception.Message)
        return @{}
    }
}

function Save-State {
    param($StateMap)
    try {
        $object = [ordered]@{}
        foreach ($key in ($StateMap.Keys | Sort-Object)) { $object[$key] = $StateMap[$key] }
        $object | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StatePath -Encoding UTF8
    } catch {
        Write-Log ('could not save state: {0}' -f $_.Exception.Message)
    }
}

function Read-ProgressFile {
    param([string]$Id)
    $path = Join-Path $ProgressDir ('{0}.json' -f $Id)
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $path -Raw
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return $raw | ConvertFrom-Json
    } catch {
        return $null
    }
}

# ---------------------------------------------------------------------------
# Console progress block
# ---------------------------------------------------------------------------
$script:ProgressLines = 0
$script:LastRender = [datetime]::MinValue

function Show-ProgressBlock {
    param([string[]]$Lines)
    $consoleOk = $false
    try { $consoleOk = ($Host.Name -eq 'ConsoleHost') -and (-not [Console]::IsOutputRedirected) } catch { $consoleOk = $false }

    if ($consoleOk) {
        if ($script:ProgressLines -gt 0) {
            try { [Console]::SetCursorPosition(0, [Math]::Max(0, [Console]::CursorTop - $script:ProgressLines)) } catch { }
        }
        $width = 100
        try {
            if ([Console]::WindowWidth -gt 30) { $width = [Console]::WindowWidth - 1 }
        } catch { }
        foreach ($line in $Lines) {
            $text = $line
            if ($text.Length -ge $width) { $text = $text.Substring(0, $width) } else { $text = $text.PadRight($width) }
            Write-Host $text
        }
        $script:ProgressLines = $Lines.Count
    } else {
        foreach ($line in $Lines) { Write-Host $line }
        $script:ProgressLines = 0
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $ManifestPath)) { throw ('manifest not found: {0}' -f $ManifestPath) }
$manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
$settings = Get-Prop $manifest 'settings'
$retries = 4
if ($settings -and (Get-Prop $settings 'retries')) { $retries = [int](Get-Prop $settings 'retries') }
$retryDelay = 5
if ($settings -and (Get-Prop $settings 'retryDelaySeconds')) { $retryDelay = [int](Get-Prop $settings 'retryDelaySeconds') }
$bufferSize = 262144
if ($settings -and (Get-Prop $settings 'bufferSize')) { $bufferSize = [int](Get-Prop $settings 'bufferSize') }
$userAgent = 'VentoyLibrary/1.0'
if ($settings -and (Get-Prop $settings 'userAgent')) { $userAgent = [string](Get-Prop $settings 'userAgent') }
if ($MaxConcurrent -le 0) {
    $MaxConcurrent = 2
    if ($settings -and (Get-Prop $settings 'maxConcurrent')) { $MaxConcurrent = [int](Get-Prop $settings 'maxConcurrent') }
}

$allItems = @($manifest.items)
if ($Category) {
    $allItems = @($allItems | Where-Object { $_.category -eq $Category })
}
if ($Only -and $Only.Count -gt 0) {
    $selected = @()
    foreach ($needle in $Only) {
        foreach ($candidate in ($needle -split ',')) {
            $term = $candidate.Trim()
            if ($term.Length -eq 0) { continue }
            $match = @($allItems | Where-Object { $_.id -eq $term })
            if ($match.Count -eq 0) {
                $match = @($allItems | Where-Object { $_.id -like ('*' + $term + '*') -or $_.name -like ('*' + $term + '*') })
            }
            foreach ($entry in $match) { $selected += $entry }
        }
    }
    $allItems = @($selected | Sort-Object id -Unique)
}
if ($allItems.Count -eq 0) { throw 'no manifest items matched the given filters' }

Write-Host ''
Write-Host ('Ventoy multiboot library: {0}' -f $LibraryRoot) -ForegroundColor Cyan
$mode = 'download'
if ($DryRun) { $mode = 'dry run' }
Write-Host ('Mode: {0}   Concurrency: {1}   Retries: {2}' -f $mode, $MaxConcurrent, $retries) -ForegroundColor Cyan
Write-Host ''

$state = Read-State
$plan = @()
$index = 0

foreach ($item in $allItems) {
    $index++
    $itemMode = [string](Get-Prop $item 'mode')
    $destination = Join-RootPath -Root $LibraryRoot -Relative ([string]$item.isoPath)
    $kind = [string](Get-Prop $item 'kind')
    if ([string]::IsNullOrEmpty($kind)) { $kind = 'iso' }
    $partPath = $destination + '.part'
    if ($kind -eq 'zip') { $partPath = $destination + '.zip.part' }

    $entry = [pscustomobject]@{
        Item        = $item
        Id          = [string]$item.id
        Name        = [string]$item.name
        Category    = [string]$item.category
        Kind        = $kind
        Destination = $destination
        PartPath    = $partPath
        Action      = 'skip'
        Reason      = ''
        Url         = $null
        Hash        = $null
        HashType    = 'sha256'
        FileName    = $null
        Version     = $null
        SizeBytes   = [long]0
        Existing    = [long]0
    }

    if ($itemMode -eq 'manual') {
        if (Test-Path -LiteralPath $destination) {
            $entry.Action = 'manual-present'
            $entry.Reason = 'supplied manually'
            $entry.Existing = (Get-Item -LiteralPath $destination).Length
        } else {
            $entry.Action = 'manual-missing'
            $entry.Reason = 'supplied manually - not present yet'
        }
        $plan += $entry
        continue
    }

    if ($itemMode -eq 'unavailable') {
        $entry.Action = 'unavailable'
        $entry.Reason = [string](Get-Prop $item 'unavailableReason')
        $plan += $entry
        continue
    }

    try {
        $resolved = Resolve-Item -Item $item
    } catch {
        $entry.Action = 'unresolved'
        $entry.Reason = $_.Exception.Message
        Write-Log ('[{0}] could not resolve source: {1}' -f $item.id, $_.Exception.Message)
        $plan += $entry
        continue
    }

    $entry.Url = $resolved.Url
    $entry.Hash = ([string]$resolved.Hash).ToLowerInvariant()
    $entry.HashType = [string]$resolved.HashType
    $entry.FileName = [string]$resolved.FileName
    if ([string]::IsNullOrEmpty($entry.HashType)) { $entry.HashType = 'sha256' }
    $entry.Version = $resolved.Version
    $entry.SizeBytes = Get-RemoteSize -Url $resolved.Url

    $exists = Test-Path -LiteralPath $destination
    $partExists = Test-Path -LiteralPath $partPath
    if ($partExists) { $entry.Existing = (Get-Item -LiteralPath $partPath).Length }

    if ($exists -and -not $Force) {
        $entry.Existing = (Get-Item -LiteralPath $destination).Length

        # For ISO items the official checksum describes the file directly. For ZIP
        # items it describes the archive, so the local reference (written when the
        # archive was unpacked) is what the extracted ISO can be compared with.
        $expectedLocal = $entry.Hash
        $localAlgorithm = 'SHA256'
        if ($entry.HashType -eq 'sha512') { $localAlgorithm = 'SHA512' }
        if ($kind -eq 'zip') {
            $localReference = Read-LocalReference -Id $entry.Id
            $expectedLocal = $null
            if ($localReference) {
                $expectedLocal = $localReference.Hash
                $localAlgorithm = $localReference.Algorithm
            }
        }

        if ($TrustExisting) {
            $entry.Action = 'verified'
            $entry.Reason = 'present, hash check skipped (TrustExisting)'
        } elseif ($expectedLocal) {
            Write-Host ('Hashing existing image to confirm it is complete: {0}' -f $item.name) -ForegroundColor DarkGray
            $actual = (Get-FileHash -LiteralPath $destination -Algorithm $localAlgorithm).Hash.ToLowerInvariant()
            if ($actual -eq $expectedLocal) {
                $entry.Action = 'verified'
                $entry.Reason = 'already downloaded and verified'
            } else {
                $entry.Action = 'repair'
                $entry.Reason = 'existing file failed the recorded checksum'
            }
        } else {
            $entry.Action = 'verified'
            $entry.Reason = 'present; no local reference for the extracted ISO (run verify.ps1 -Record)'
        }
    } elseif ($partExists -and -not $Force) {
        $entry.Action = 'resume'
        $entry.Reason = ('partial file, resuming at {0}' -f (Format-Bytes $entry.Existing))
    } else {
        $entry.Action = 'download'
        $entry.Reason = 'new download'
    }

    $plan += $entry
}

$toDownload = @($plan | Where-Object { $_.Action -in @('download', 'resume', 'repair') })

Write-Host 'Plan:' -ForegroundColor Yellow
foreach ($entry in $plan) {
    $label = $entry.Action.PadRight(15)
    $color = 'Gray'
    if ($entry.Action -eq 'download' -or $entry.Action -eq 'resume') { $color = 'White' }
    if ($entry.Action -eq 'repair') { $color = 'Yellow' }
    if ($entry.Action -eq 'verified' -or $entry.Action -eq 'manual-present') { $color = 'Green' }
    if ($entry.Action -eq 'unavailable' -or $entry.Action -eq 'unresolved') { $color = 'Red' }
    if ($entry.Action -eq 'manual-missing') { $color = 'DarkYellow' }

    $detail = $entry.Id
    if ($entry.Version) { $detail = '{0} ({1})' -f $entry.Id, $entry.Version }
    Write-Host ('  {0} {1,-34} {2}' -f $label, $detail, $entry.Reason) -ForegroundColor $color
    if ($entry.Url) { Write-Host ('       {0}' -f $entry.Url) -ForegroundColor DarkGray }
}
Write-Host ''

$knownBytes = [long]0
foreach ($entry in $toDownload) { if ($entry.SizeBytes -gt 0) { $knownBytes += $entry.SizeBytes } }
Write-Host ('Queued: {0} download(s), {1} known bytes{2}' -f $toDownload.Count, $knownBytes, $(if ($DryRun) { ' (dry run - nothing will be downloaded)' } else { '' })) -ForegroundColor Cyan

foreach ($entry in $plan) {
    if ($entry.Action -eq 'unavailable') {
        Write-Host ('Unavailable: {0} - {1}' -f $entry.Id, $entry.Reason) -ForegroundColor Red
    }
    if ($entry.Action -eq 'unresolved') {
        Write-Host ('Could not resolve: {0} - {1}' -f $entry.Id, $entry.Reason) -ForegroundColor Red
    }
}

if ($DryRun) {
    Write-Log ('dry run: {0} item(s) inspected, {1} would download' -f $plan.Count, $toDownload.Count)
    Write-Host ''
    Write-Host 'Dry run complete. No files were downloaded or changed.' -ForegroundColor Green
    exit 0
}

if ($toDownload.Count -eq 0) {
    Write-Host ''
    Write-Host 'Nothing to download. Every managed image is already present and verified.' -ForegroundColor Green
    Write-Log 'nothing to download'
    exit 0
}

Write-Log ('session start: {0} download(s), concurrency {1}' -f $toDownload.Count, $MaxConcurrent)
Write-Host ''
Write-Host ('Starting {0} download(s), {1} at a time. Press Ctrl+C to stop; the next run resumes.' -f $toDownload.Count, $MaxConcurrent) -ForegroundColor Cyan
Write-Host ''

$queue = New-Object System.Collections.ArrayList
foreach ($entry in $toDownload) { [void]$queue.Add($entry) }

$running = @{}
$finished = @{}
$totalDone = [long]0
$startTime = Get-Date

while (($queue.Count -gt 0) -or ($running.Count -gt 0)) {

    while (($running.Count -lt $MaxConcurrent) -and ($queue.Count -gt 0)) {
        $entry = $queue[0]
        $queue.RemoveAt(0)

        if ($entry.Action -eq 'repair' -and (Test-Path -LiteralPath $entry.Destination)) {
            Remove-Item -LiteralPath $entry.Destination -Force
            Write-Log ('[{0}] removed existing image that failed verification' -f $entry.Id)
        }

        $progressPath = Join-Path $ProgressDir ('{0}.json' -f $entry.Id)
        if (Test-Path -LiteralPath $progressPath) { Remove-Item -LiteralPath $progressPath -Force -ErrorAction SilentlyContinue }

        $arguments = @(
            $entry.Id, $entry.Url, $entry.Destination, $entry.PartPath,
            $entry.Hash, $entry.HashType, $entry.Kind,
            $progressPath, $LogPath, $retries, $retryDelay, $bufferSize, $userAgent,
            (Join-Path $ExtractBase $entry.Id)
        )

        try {
            $job = Start-Job -Name $entry.Id -ScriptBlock $DownloadCore -ArgumentList $arguments
            $running[$entry.Id] = [pscustomobject]@{ Job = $job; Entry = $entry }
            Write-Log ('[{0}] started' -f $entry.Id)
        } catch {
            Write-Log ('[{0}] could not start worker: {1}' -f $entry.Id, $_.Exception.Message)
            $finished[$entry.Id] = 'failed'
            $state[$entry.Id] = @{
                status = 'failed'; url = $entry.Url; updatedUtc = (Get-Date).ToUniversalTime().ToString('o')
            }
            Save-State -StateMap $state
        }
    }

    Start-Sleep -Milliseconds 700
    $now = Get-Date

    foreach ($id in @($running.Keys)) {
        $job = $running[$id].Job
        if (@('Completed', 'Failed', 'Stopped') -contains ([string]$job.State)) {
            $output = $null
            try { $output = Receive-Job -Job $job -ErrorAction SilentlyContinue } catch { }
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
            $entry = $running[$id].Entry
            $running.Remove($id)

            $succeeded = $false
            $hash = $null
            if ($output) {
                foreach ($row in @($output)) {
                    if ($null -ne $row) {
                        if ((Get-Prop $row 'Status') -eq 'done') { $succeeded = $true }
                        $h = Get-Prop $row 'Hash'
                        if ($h) { $hash = $h }
                    }
                }
            }

            if ($succeeded) {
                $entry.Action = 'verified'
                if (-not $hash) {
                    $stateEntry = $state[$id]
                    if ($stateEntry -and $stateEntry['hash']) { $hash = $stateEntry['hash'] }
                }
                $isoHash = $null
                if ($output) {
                    foreach ($row in @($output)) {
                        if ($null -ne $row) {
                            $candidate = Get-Prop $row 'IsoHash'
                            if ($candidate) { $isoHash = [string]$candidate }
                        }
                    }
                }

                if ($entry.Kind -eq 'zip' -and $isoHash) {
                    # Official hash covers the archive; the ISO is checked against its
                    # own recorded hash from now on.
                    Save-ChecksumReference -Item $entry.Item -Url $entry.Url -Hash $isoHash -HashType $entry.HashType -OfficialHash $hash -OfficialFileName $entry.FileName
                    $hash = $isoHash
                } elseif ($hash) {
                    Save-ChecksumReference -Item $entry.Item -Url $entry.Url -Hash $hash -HashType $entry.HashType
                }

                $state[$id] = @{
                    status = 'verified'; url = $entry.Url; hash = $hash; hashType = $entry.HashType
                    updatedUtc = (Get-Date).ToUniversalTime().ToString('o'); file = $entry.Destination
                }
                $finished[$id] = 'done'
            } else {
                $state[$id] = @{
                    status = 'failed'; url = $entry.Url; hash = $entry.Hash; hashType = $entry.HashType
                    updatedUtc = (Get-Date).ToUniversalTime().ToString('o'); file = $entry.Destination
                }
                $finished[$id] = 'failed'
            }
            Save-State -StateMap $state
        }
    }

    # live progress block
    if (($now - $script:LastRender).TotalSeconds -ge 2) {
        $script:LastRender = $now
        $lines = New-Object System.Collections.ArrayList
        [void]$lines.Add(('{0}  {1} active, {2} queued, {3} finished' -f (Get-Date -Format 'HH:mm:ss'), $running.Count, $queue.Count, $finished.Count))

        $sumBytes = [long]0
        $sumTotal = [long]0
        $unknown = 0
        foreach ($id in $running.Keys) {
            $entry = $running[$id].Entry
            $progress = Read-ProgressFile -Id $id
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
                $s = Get-Prop $progress 'status'
                if ($s) { $status = [string]$s }
            }
            if ($total -le 0 -and $bytes -le 0) { $total = $entry.SizeBytes }
            $percent = -1
            if ($total -gt 0) { $percent = [Math]::Round(($bytes / $total) * 100, 1) } else { $unknown++ }
            $bar = '[' + ('?' * 24) + ']'
            if ($percent -ge 0) { $bar = Format-Bar -Percent $percent -Width 24 }
            $percentText = '   --.-%'
            if ($percent -ge 0) { $percentText = ('{0,5:N1}%' -f $percent) }
            [void]$lines.Add(('  {0} {1}{2}  {3,10}  {4,9}/s  ETA {5,-7} {6}' -f $entry.Id.PadRight(20), $bar, $percentText, (Format-Bytes $bytes), (Format-Bytes $speed), (Format-Eta $eta), $status))
            if ($total -gt 0) { $sumBytes += $bytes; $sumTotal += $total }
        }

        if ($sumTotal -gt 0) {
            $totalPercent = [Math]::Round(($sumBytes / $sumTotal) * 100, 1)
            [void]$lines.Add(('  TOTAL {0} {1,5:N1}%  {2} / {3}' -f (Format-Bar -Percent $totalPercent -Width 24), $totalPercent, (Format-Bytes $sumBytes), (Format-Bytes $sumTotal)))
        } elseif ($running.Count -gt 0) {
            [void]$lines.Add('  TOTAL waiting for the first byte counts...')
        }
        $elapsed = ($now - $startTime).TotalSeconds
        [void]$lines.Add(('  Elapsed {0}   Log: {1}' -f (Format-Eta $elapsed), $LogPath))
        Show-ProgressBlock -Lines @($lines)
    }
}

Write-Host ''
Write-Host 'Session summary:' -ForegroundColor Yellow
$failures = 0
foreach ($entry in $plan) {
    $result = 'skipped'
    if ($finished.ContainsKey($entry.Id)) { $result = $finished[$entry.Id] }
    elseif ($entry.Action -eq 'verified') { $result = 'already verified' }
    elseif ($entry.Action -eq 'manual-present') { $result = 'manual image present' }
    elseif ($entry.Action -eq 'manual-missing') { $result = 'manual image missing' }
    elseif ($entry.Action -eq 'unavailable') { $result = 'unavailable' }
    elseif ($entry.Action -eq 'unresolved') { $result = 'unresolved' }
    if ($result -eq 'failed') { $failures++ ; Write-Host ('  {0,-24} {1}' -f $entry.Id, $result) -ForegroundColor Red }
    else { Write-Host ('  {0,-24} {1}' -f $entry.Id, $result) -ForegroundColor Gray }
}
Write-Host ''
if ($failures -gt 0) {
    Write-Log ('session end: {0} failure(s)' -f $failures)
    Write-Host ('{0} download(s) failed. Check {1} and run this script again - it resumes.' -f $failures, $LogPath) -ForegroundColor Red
    exit 1
}
Write-Log 'session end: all downloads complete'
Write-Host 'All queued downloads completed. Run verify.ps1 to re-check every image.' -ForegroundColor Green
exit 0
