# Keeps the newest Roblox Studio place file safe when GitHub ends the job.
#
#   -Mode Watch    Run during the job. Every few minutes copy the newest .rbxl
#                  to the release asset. Also open the restored place in Studio
#                  once Studio is installed. Never exits.
#   -Mode Save     One save pass. Used by the last job step. Always exits 0.
#   -Mode Restore  At the start of a run, download the saved place to disk.
#                  Always exits 0.
#
# The place is kept as one asset named latest.rbxl on the release tag
# "place-sync". The upload clobbers the asset, so the repo history does not grow.

[CmdletBinding()]
param(
    [ValidateSet('Watch', 'Save', 'Restore')]
    [string]$Mode = 'Watch',

    [string]$Tag = 'place-sync',

    [int]$IntervalSeconds = 240,

    [string]$PlaceFile = 'place/latest.rbxl'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Where this script lives: <repo>/sync/place-sync.ps1, so the repo is one level up.
if ($PSScriptRoot) {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
} else {
    $script:RepoRoot = (Get-Location).Path
}

if ($PlaceFile -match '^[A-Za-z]:|^/|^\\\\') {
    $script:PlacePath = $PlaceFile
} else {
    $script:PlacePath = Join-Path $script:RepoRoot $PlaceFile
}

$script:PlaceDir = Split-Path -Parent $script:PlacePath
$script:AssetName = Split-Path -Leaf $script:PlacePath
$script:LogPath = Join-Path $script:PlaceDir 'sync.log'
$script:StatePath = Join-Path $script:PlaceDir '.last-upload'
$script:OpenFlag = Join-Path $script:PlaceDir '.opened'

$script:Repo = $env:GITHUB_REPOSITORY

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = 'INFO'
    )

    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line

    try {
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding utf8 -ErrorAction Stop
    } catch {
        # The log file is a convenience. Never stop the sync because of it.
    }
}

function Get-RepoName {
    if ($script:Repo) { return $script:Repo }

    try {
        $url = & git -C $script:RepoRoot remote get-url origin 2>$null
        if ($url -match 'github\.com[:/]+([^/]+)/(.+?)(\.git)?$') {
            $script:Repo = '{0}/{1}' -f $Matches[1], $Matches[2]
        }
    } catch {
        # No git and no GITHUB_REPOSITORY: the sync cannot run.
    }

    return $script:Repo
}

# Windows always sets USERPROFILE. This keeps the script quiet elsewhere.
function Get-DocumentsPath {
    if (-not $env:USERPROFILE) { return $null }

    $documents = Join-Path $env:USERPROFILE 'Documents'
    try {
        New-Item -ItemType Directory -Force -Path $documents -ErrorAction Stop | Out-Null
    } catch {
        return $null
    }

    return $documents
}

function Get-ReleaseUrl {
    if ($script:Repo) {
        return 'https://github.com/{0}/releases/tag/{1}' -f $script:Repo, $Tag
    }
    return ''
}

# Folders where Studio writes places: autosaves, manual saves, Roblox places.
function Get-SearchRoots {
    $roots = @()

    if ($env:LOCALAPPDATA) {
        $roots += (Join-Path $env:LOCALAPPDATA 'Roblox\AutoSaves')
        $roots += (Join-Path $env:LOCALAPPDATA 'Roblox\Places')
    }
    if ($env:USERPROFILE) {
        $roots += (Join-Path $env:USERPROFILE 'Documents')
        $roots += (Join-Path $env:USERPROFILE 'Documents\Roblox')
        $roots += (Join-Path $env:USERPROFILE 'Desktop')
    }

    return $roots
}

function Find-NewestPlace {
    $newest = $null
    $seen = @{}

    foreach ($root in Get-SearchRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }

        $files = Get-ChildItem -LiteralPath $root -Filter '*.rbxl' -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -eq '.rbxl' }
        foreach ($file in $files) {
            if ($seen.ContainsKey($file.FullName)) { continue }
            $seen[$file.FullName] = $true

            if ($file.Length -le 0) { continue }
            if (-not $newest -or $file.LastWriteTimeUtc -gt $newest.LastWriteTimeUtc) {
                $newest = $file
            }
        }
    }

    return $newest
}

# Size and time together identify one version of a place file.
function Get-Stamp {
    param($File)

    return ('{0}:{1}' -f $File.LastWriteTimeUtc.Ticks, $File.Length)
}

function Read-StateStamp {
    if (-not (Test-Path -LiteralPath $script:StatePath)) { return '' }

    try {
        return (Get-Content -LiteralPath $script:StatePath -Raw -ErrorAction Stop).Trim()
    } catch {
        return ''
    }
}

function Write-StateStamp {
    param([string]$Stamp)

    try {
        Set-Content -LiteralPath $script:StatePath -Value $Stamp -Encoding utf8 -ErrorAction Stop
    } catch {
        Write-Log "Could not record the last copied version: $($_.Exception.Message)" 'WARN'
    }
}

# Run gh and copy its output into the log. Returns the exit code.
# ErrorActionPreference goes back to Continue so native stderr cannot stop the loop.
function Invoke-Gh {
    param(
        [string[]]$Arguments,
        [switch]$Quiet
    )

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'

    try {
        $output = & gh @Arguments 2>&1
        $code = $LASTEXITCODE
    } catch {
        $output = @($_.Exception.Message)
        $code = 1
    } finally {
        $ErrorActionPreference = $previous
    }

    if (-not $Quiet) {
        foreach ($line in $output) {
            $text = [string]$line
            if ($text.Trim()) { Write-Log $text }
        }
    }

    return $code
}

function Test-Release {
    $code = Invoke-Gh -Arguments @('release', 'view', $Tag, '--repo', $script:Repo) -Quiet
    return ($code -eq 0)
}

function Ensure-Release {
    if (Test-Release) { return $true }

    Write-Log "Release '$Tag' does not exist yet. Creating it as a prerelease."

    $code = Invoke-Gh -Arguments @(
        'release', 'create', $Tag,
        '--repo', $script:Repo,
        '--prerelease',
        '--title', 'Roblox Studio place sync',
        '--notes', 'One current copy of the newest Roblox Studio place from the free Windows VM. The workflow overwrites the latest.rbxl asset every few minutes and never adds history.'
    )

    if ($code -eq 0) { return $true }

    # Another run may have created it at the same time.
    return (Test-Release)
}

function Save-Place {
    param([switch]$Force)

    $file = Find-NewestPlace
    if (-not $file) {
        Write-Log 'No .rbxl place file found yet. Studio writes autosaves to %LOCALAPPDATA%\Roblox\AutoSaves.'
        return $false
    }

    # A file that changed a moment ago may still be open for writing. Copy it later.
    $age = (Get-Date).ToUniversalTime().Subtract($file.LastWriteTimeUtc).TotalSeconds
    if (-not $Force -and $age -lt 5) {
        Write-Log ('Newest place was written {0:N0} seconds ago and may still be saving: {1}' -f $age, $file.FullName)
        return $false
    }

    $stamp = Get-Stamp $file
    if (-not $Force -and $stamp -eq (Read-StateStamp)) {
        Write-Log 'The newest place did not change since the last copy.'
        return $true
    }

    New-Item -ItemType Directory -Force -Path $script:PlaceDir | Out-Null

    $temp = '{0}.tmp' -f $script:PlacePath
    try {
        Copy-Item -LiteralPath $file.FullName -Destination $temp -Force -ErrorAction Stop
        Move-Item -LiteralPath $temp -Destination $script:PlacePath -Force -ErrorAction Stop
    } catch {
        Write-Log "Could not copy $($file.FullName): $($_.Exception.Message)" 'WARN'
        return $false
    }

    if (-not (Ensure-Release)) {
        Write-Log "Could not open or create the release '$Tag'. The next pass will try again." 'WARN'
        return $false
    }

    $code = Invoke-Gh -Arguments @('release', 'upload', $Tag, $script:PlacePath, '--repo', $script:Repo, '--clobber')
    if ($code -ne 0) {
        Write-Log 'Upload failed. The next pass will try again.' 'WARN'
        return $false
    }

    Write-StateStamp $stamp
    Write-Log ('Saved {0} ({1:N0} bytes) as {2} on release {3}. Copy: {4}' -f $file.FullName, $file.Length, $script:AssetName, $Tag, (Get-ReleaseUrl))
    return $true
}

function Restore-Place {
    New-Item -ItemType Directory -Force -Path $script:PlaceDir | Out-Null

    if (Test-Path -LiteralPath $script:PlacePath) {
        Remove-Item -LiteralPath $script:PlacePath -Force -ErrorAction SilentlyContinue
    }

    $code = Invoke-Gh -Arguments @(
        'release', 'download', $Tag,
        '--repo', $script:Repo,
        '--pattern', $script:AssetName,
        '--dir', $script:PlaceDir
    )

    if ($code -ne 0 -or -not (Test-Path -LiteralPath $script:PlacePath)) {
        Write-Log 'No saved place from an earlier run. This run starts with an empty machine.'
        return $false
    }

    $item = Get-Item -LiteralPath $script:PlacePath
    if ($item.Length -le 0) {
        Write-Log 'The saved place is empty. Ignoring it.'
        return $false
    }

    # Record the restored copy so Watch does not upload the same bytes again.
    Write-StateStamp (Get-Stamp $item)

    $documents = Get-DocumentsPath
    if (-not $documents) {
        Write-Log "Restored the saved place to $($script:PlacePath). No Documents folder to copy it into." 'WARN'
        return $true
    }

    $copy = Join-Path $documents $script:AssetName

    try {
        Copy-Item -LiteralPath $script:PlacePath -Destination $copy -Force -ErrorAction Stop
        Write-Log ('Restored the saved place to {0} ({1:N0} bytes) from {2}' -f $copy, $item.Length, (Get-ReleaseUrl))
    } catch {
        Write-Log "Restored the saved place to $($script:PlacePath), but could not copy it to Documents: $($_.Exception.Message)" 'WARN'
    }

    return $true
}

# Open the restored place once Studio exists. Stay quiet while Studio is missing.
function Open-PlaceInStudio {
    if (Test-Path -LiteralPath $script:OpenFlag) { return $false }
    if (-not $env:LOCALAPPDATA) { return $false }

    $documents = Get-DocumentsPath
    if ($documents) {
        $place = Join-Path $documents $script:AssetName
    } else {
        $place = ''
    }
    if (-not $place -or -not (Test-Path -LiteralPath $place)) { $place = $script:PlacePath }
    if (-not (Test-Path -LiteralPath $place)) { return $false }

    $versions = Join-Path $env:LOCALAPPDATA 'Roblox\Versions'
    if (-not (Test-Path -LiteralPath $versions)) { return $false }

    $studio = Get-ChildItem -LiteralPath $versions -Filter 'RobloxStudioBeta.exe' -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 1

    if (-not $studio) { return $false }

    # Do not open a second window if Studio is already up.
    if (Get-Process -Name 'RobloxStudioBeta' -ErrorAction SilentlyContinue) { return $false }

    try {
        Start-Process -FilePath $studio.FullName -ArgumentList ('"{0}"' -f $place) -ErrorAction Stop
        Set-Content -LiteralPath $script:OpenFlag -Value (Get-Date).ToString('o') -Encoding utf8 -ErrorAction Stop
        Write-Log "Studio is installed. Opened the saved place: $place"
        return $true
    } catch {
        Write-Log "Could not open Studio: $($_.Exception.Message)" 'WARN'
        return $false
    }
}

function Invoke-Step {
    param(
        [string]$Name,
        [scriptblock]$Action
    )

    try {
        $null = & $Action
    } catch {
        Write-Log -Message ('{0} failed: {1}' -f $Name, $_.Exception.Message) -Level 'WARN'
    }
}

function Start-Watch {
    if ($IntervalSeconds -lt 15) { $IntervalSeconds = 15 }
    if ($IntervalSeconds -gt 300) {
        Write-Log ('Interval {0} seconds is longer than 5 minutes. The job can end at any moment, so the copy may be lost.' -f $IntervalSeconds) 'WARN'
    }

    $pass = 0
    while ($true) {
        $pass++

        # Open the restored place as soon as the user has installed Studio.
        Invoke-Step -Name 'Open check' -Action { Open-PlaceInStudio }

        # Timer save: this path, not the last step, keeps the place safe.
        Invoke-Step -Name 'Save pass' -Action { Save-Place }

        Write-Log ('Next save pass in {0} seconds (pass {1} done).' -f $IntervalSeconds, $pass)

        Start-Sleep -Seconds $IntervalSeconds
    }
}

Get-RepoName | Out-Null

if ($script:Repo) {
    Write-Log ('Place sync mode: {0}. Repo: {1}. Copy: {2}' -f $Mode, $script:Repo, (Get-ReleaseUrl))
} else {
    Write-Log 'No GitHub repo found for the place sync (GITHUB_REPOSITORY and git remote are empty).' 'WARN'
}

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Write-Log 'The gh command is not on PATH. The place sync cannot copy the place.' 'WARN'
}

switch ($Mode) {
    'Save' {
        if ($script:Repo) { Save-Place -Force | Out-Null }
        exit 0
    }

    'Restore' {
        if ($script:Repo) { Restore-Place | Out-Null }
        exit 0
    }

    default {
        if ($script:Repo) {
            Start-Watch
        } else {
            exit 0
        }
    }
}
