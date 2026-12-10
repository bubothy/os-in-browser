# Installs the tools the user needs on a fresh Windows run of the free VM.
#
#   Roblox Studio      official installer, silent, best effort
#   uv                 needed on PATH, because the MCP servers run through uvx
#   Blender 5.3        portable zip, plus the mcp-for-blender add-on
#   software OpenGL    Mesa llvmpipe opengl32.dll beside blender.exe (no GPU)
#   MCP config         %USERPROFILE%\.agents\mcp.json, merged, with a .bak
#
# Every step is best effort. A failure is logged and the script goes on, so the
# desktop still starts. The last lines are a short summary of each tool.
#
# Run it with PowerShell 7 (shell: pwsh in the workflow).

[CmdletBinding()]
param(
    [string]$BlenderVersion = '5.3.0',

    [string]$BlenderSeries = '5.3',

    [string]$StudioInstallerUrl = 'https://setup.rbxcdn.com/RobloxStudioInstaller.exe',

    [int]$StudioTimeoutSeconds = 600,

    [string]$MesaUrl = 'https://github.com/pal1000/mesa-dist-win/releases/download/26.3.1/mesa3d-26.3.1-release-msvc.7z',

    [string]$AddonUrl = 'https://raw.githubusercontent.com/ahujasid/mcp-for-blender/main/addon.py'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Results = New-Object System.Collections.ArrayList
$script:StudioExe = $null
$script:BlenderExe = $null
$script:MesaVersion = ''

# Report the version that the download URL names, for example 26.3.1.
if ($MesaUrl -match 'mesa3d-([0-9.]+)-release') {
    $script:MesaVersion = $Matches[1]
}

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = 'INFO'
    )

    Write-Host ('{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message)
}

function Add-Result {
    param(
        [string]$Name,
        [string]$Status,
        [string]$Version = '',
        [string]$Note = ''
    )

    $null = $script:Results.Add([pscustomobject]@{
        Name    = $Name
        Status  = $Status
        Version = $Version
        Note    = $Note
    })
}

function Invoke-Step {
    param(
        [string]$Name,
        [scriptblock]$Action
    )

    try {
        & $Action
        return $true
    } catch {
        Write-Log ('{0} failed: {1}' -f $Name, $_.Exception.Message) 'WARN'
        return $false
    }
}

function Get-TempFile {
    param([string]$Name)

    if (-not $env:RUNNER_TEMP) {
        New-Item -ItemType Directory -Force -Path (Join-Path $env:TEMP 'tool-setup') | Out-Null
        return (Join-Path (Join-Path $env:TEMP 'tool-setup') $Name)
    }

    return (Join-Path $env:RUNNER_TEMP $Name)
}

function Get-File {
    param(
        [string]$Url,
        [string]$OutFile
    )

    $parent = Split-Path -Parent $OutFile
    if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }

    if (Test-Path -LiteralPath $OutFile) {
        Write-Log "Already downloaded: $OutFile"
        return
    }

    Write-Log "Downloading $Url"

    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        & curl.exe -L --fail --silent --show-error -o $OutFile $Url
        if ($LASTEXITCODE -ne 0) {
            throw "curl.exe failed with exit code $LASTEXITCODE for $Url"
        }
    } else {
        Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing -TimeoutSec 3600
    }

    if (-not (Test-Path -LiteralPath $OutFile)) {
        throw "Download did not create $OutFile"
    }
}

# Path of the newest RobloxStudioBeta.exe under %LOCALAPPDATA%\Roblox\Versions.
function Find-Studio {
    if (-not $env:LOCALAPPDATA) { return $null }

    $versions = Join-Path $env:LOCALAPPDATA 'Roblox\Versions'
    if (-not (Test-Path -LiteralPath $versions)) { return $null }

    $exe = Get-ChildItem -LiteralPath $versions -Filter 'RobloxStudioBeta.exe' -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 1

    return $exe
}

function Add-MachinePath {
    param([string]$Folder)

    if (-not $Folder -or -not (Test-Path -LiteralPath $Folder)) { return }

    # The machine PATH stays for this run and any tool that reads it.
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $parts = @()
    if ($machine) { $parts = $machine -split ';' }

    if (-not ($parts | Where-Object { $_.TrimEnd('\') -eq $Folder.TrimEnd('\') })) {
        try {
            [Environment]::SetEnvironmentVariable('Path', ('{0};{1}' -f $machine.TrimEnd(';'), $Folder), 'Machine')
            Write-Log "Added $Folder to the machine PATH."
        } catch {
            Write-Log "Could not change the machine PATH: $($_.Exception.Message)" 'WARN'
        }
    } else {
        Write-Log "$Folder is already on the machine PATH."
    }

    if (($env:Path -split ';') -notcontains $Folder) {
        $env:Path = '{0};{1}' -f $env:Path, $Folder
    }

    # Later workflow steps (the desktop, and its MCP servers) read this file.
    if ($env:GITHUB_PATH) {
        Add-Content -LiteralPath $env:GITHUB_PATH -Value $Folder -Encoding utf8
        Write-Log "Added $Folder to GITHUB_PATH for the next steps."
    }
}

# 1. Roblox Studio -----------------------------------------------------------

function Install-Studio {
    $studio = Find-Studio
    if ($studio) {
        $version = Split-Path -Leaf (Split-Path -Parent $studio.FullName)
        Write-Log "Roblox Studio is already installed: $($studio.FullName)"
        $script:StudioExe = $studio.FullName
        Add-Result -Name 'Roblox Studio' -Status 'skipped' -Version $version
        return
    }

    $installer = Get-TempFile 'RobloxStudioInstaller.exe'
    Get-File -Url $StudioInstallerUrl -OutFile $installer

    Write-Log 'Running the Roblox Studio installer with --silent. This can take several minutes.'
    $process = Start-Process -FilePath $installer -ArgumentList '--silent' -PassThru -ErrorAction Stop

    $deadline = (Get-Date).AddSeconds($StudioTimeoutSeconds)
    $studio = $null

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 15

        $studio = Find-Studio
        if ($studio) { break }

        if ($process.HasExited) {
            Write-Log ('The Studio installer exited with code {0} before Studio appeared. Still waiting.' -f $process.ExitCode) 'WARN'
        }
    }

    if ($studio) {
        $version = Split-Path -Leaf (Split-Path -Parent $studio.FullName)
        Write-Log "Roblox Studio installed: $($studio.FullName)"
        $script:StudioExe = $studio.FullName
        Add-Result -Name 'Roblox Studio' -Status 'installed' -Version $version
        return
    }

    Write-Log 'Roblox Studio did not appear in time. The user can install it by hand inside the VM.' 'WARN'
    Add-Result -Name 'Roblox Studio' -Status 'failed' -Version '' -Note 'install by hand in the VM'
}

# 2. uv ----------------------------------------------------------------------

function Install-Uv {
    $uv = Get-Command uv.exe -ErrorAction SilentlyContinue
    if ($uv) {
        $uvPath = $uv.Source
        if (-not $uvPath) { $uvPath = $uv.FullName }
        $version = (& $uvPath --version) 2>$null
        Write-Log "uv is already installed: $version ($uvPath)"
        Add-Result -Name 'uv' -Status 'skipped' -Version ($version -join ' ')
        Add-MachinePath -Folder (Split-Path -Parent $uvPath)
        return
    }

    Write-Log 'Installing uv from the official installer script.'
    $script = Get-TempFile 'uv-install.ps1'
    Get-File -Url 'https://astral.sh/uv/install.ps1' -OutFile $script
    & $script

    $bins = @(
        (Join-Path $env:USERPROFILE '.local\bin'),
        (Join-Path $env:USERPROFILE '.cargo\bin')
    )

    foreach ($bin in $bins) {
        Add-MachinePath -Folder $bin
    }

    $uv = Get-Command uv.exe -ErrorAction SilentlyContinue
    if (-not $uv) {
        foreach ($bin in $bins) {
            $candidate = Join-Path $bin 'uv.exe'
            if (Test-Path -LiteralPath $candidate) {
                $uv = Get-Item -LiteralPath $candidate
                break
            }
        }
    }

    if (-not $uv) {
        throw 'uv.exe was not found after the install.'
    }

    $uvPath = $uv.Source
    if (-not $uvPath) { $uvPath = $uv.FullName }

    $version = (& $uvPath --version) 2>$null

    $uvx = Join-Path (Split-Path -Parent $uvPath) 'uvx.exe'
    if (-not (Test-Path -LiteralPath $uvx)) {
        Write-Log "uv installed, but uvx.exe is not beside it: $uvx" 'WARN'
    }

    Write-Log "uv ready: $version"
    Add-Result -Name 'uv' -Status 'installed' -Version ($version -join ' ')
}

# 3. Blender and the add-on --------------------------------------------------

function Install-Blender {
    $folderName = 'blender-{0}-windows-x64' -f $BlenderVersion
    $target = Join-Path $env:LOCALAPPDATA ('Programs\Blender\{0}' -f $folderName)
    $exe = Join-Path $target 'blender.exe'

    if (Test-Path -LiteralPath $exe) {
        Write-Log "Blender $BlenderVersion is already installed: $exe"
        $script:BlenderExe = $exe
        Add-Result -Name 'Blender' -Status 'skipped' -Version $BlenderVersion
        return
    }

    $zip = Get-TempFile ('{0}.zip' -f $folderName)
    $url = 'https://download.blender.org/release/Blender{0}/{1}.zip' -f $BlenderSeries, $folderName
    Get-File -Url $url -OutFile $zip

    Write-Log 'Extracting Blender. This can take a few minutes.'

    $parent = Split-Path -Parent $target
    New-Item -ItemType Directory -Force -Path $parent | Out-Null

    $sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($sevenZip) {
        & $sevenZip.Source x -y ('-o{0}' -f $parent) $zip | Out-Null
    } else {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $parent)
    }

    if (-not (Test-Path -LiteralPath $exe)) {
        throw "Blender was extracted, but $exe is missing."
    }

    Write-Log "Blender ready: $exe (version $BlenderVersion from the portable zip)"
    $script:BlenderExe = $exe
    Add-Result -Name 'Blender' -Status 'installed' -Version $BlenderVersion
}

function Install-BlenderAddon {
    if (-not $env:APPDATA) { throw 'APPDATA is not set.' }

    $addons = Join-Path $env:APPDATA ('Blender Foundation\Blender\{0}\scripts\addons' -f $BlenderSeries)
    New-Item -ItemType Directory -Force -Path $addons | Out-Null

    # mcp-for-blender installs itself under this module name.
    $target = Join-Path $addons 'blender_mcp.py'

    if (Test-Path -LiteralPath $target) {
        Write-Log "The Blender add-on is already in place: $target"
        Add-Result -Name 'MCP for Blender add-on' -Status 'skipped' -Version 'present' -Note $target
        return
    }

    $source = Get-TempFile 'mcp-for-blender-addon.py'
    Get-File -Url $AddonUrl -OutFile $source

    if ((Get-Item -LiteralPath $source).Length -lt 1000) {
        throw 'The add-on download is too small to be the add-on file.'
    }

    Copy-Item -LiteralPath $source -Destination $target -Force
    Write-Log "Blender add-on written to $target"
    Add-Result -Name 'MCP for Blender add-on' -Status 'installed' -Version 'main' -Note $target
}

# Software OpenGL, so Blender opens without a graphics card.
function Install-SoftwareOpenGL {
    if (-not $script:BlenderExe) {
        $folderName = 'blender-{0}-windows-x64' -f $BlenderVersion
        $exe = Join-Path $env:LOCALAPPDATA ('Programs\Blender\{0}\blender.exe' -f $folderName)
        if (Test-Path -LiteralPath $exe) { $script:BlenderExe = $exe }
    }

    if (-not $script:BlenderExe) {
        throw 'Blender is not installed, so there is no place for opengl32.dll.'
    }

    $blenderDir = Split-Path -Parent $script:BlenderExe
    $wanted = @('opengl32.dll', 'libgallium_wgl.dll')
    $missing = $wanted | Where-Object { -not (Test-Path -LiteralPath (Join-Path $blenderDir $_)) }

    if (-not $missing) {
        Write-Log "Software OpenGL is already beside Blender: $blenderDir"
        Add-Result -Name 'Software OpenGL (Mesa)' -Status 'skipped' -Version $script:MesaVersion -Note $blenderDir
        return
    }

    $archive = Get-TempFile 'mesa-release-msvc.7z'
    Get-File -Url $MesaUrl -OutFile $archive

    $unpacked = Get-TempFile 'mesa-unpacked'
    New-Item -ItemType Directory -Force -Path $unpacked | Out-Null

    $sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($sevenZip) {
        & $sevenZip.Source x -y ('-o{0}' -f $unpacked) $archive 'x64' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7z failed to extract $archive" }
    } else {
        # Windows ships tar (libarchive), which reads 7z archives too.
        & tar.exe -xf $archive -C $unpacked 'x64'
        if ($LASTEXITCODE -ne 0) { throw "tar failed to extract $archive" }
    }

    $sourceDir = Join-Path $unpacked 'x64'
    foreach ($name in $wanted) {
        $from = Join-Path $sourceDir $name
        if (-not (Test-Path -LiteralPath $from)) { throw "$name is not in the Mesa archive." }
        Copy-Item -LiteralPath $from -Destination (Join-Path $blenderDir $name) -Force
    }

    Write-Log "Copied $($wanted -join ', ') beside blender.exe in $blenderDir"
    Add-Result -Name 'Software OpenGL (Mesa)' -Status 'installed' -Version $script:MesaVersion -Note $blenderDir
}

# 4. MCP config --------------------------------------------------------------

function Write-RobloxMcpLauncher {
    $roblox = Join-Path $env:LOCALAPPDATA 'Roblox'
    New-Item -ItemType Directory -Force -Path $roblox | Out-Null

    $bat = Join-Path $roblox 'mcp.bat'
    if (Test-Path -LiteralPath $bat) {
        Write-Log "Roblox Studio made its own MCP launcher: $bat"
        return
    }

    # Studio writes the real mcp.bat when it installs and opens once. This
    # placeholder starts Studio's own MCP binary if it is there, and says so
    # when it is not. The percent sign goes in from a variable, so the file
    # holds the single and double forms the batch needs and nothing else.
    $p = [string][char]37
    $lines = @(
        '@echo off',
        'rem Placeholder made by the free Windows VM setup.',
        'rem Roblox Studio writes its own mcp.bat once Studio is installed and opened.',
        'setlocal enabledelayedexpansion',
        ('for /d {0}{0}D in ("{0}LOCALAPPDATA{0}\Roblox\Versions\version-*") do (' -f $p),
        ('  if exist "{0}{0}D\StudioMCP.exe" (' -f $p),
        ('    "{0}{0}D\StudioMCP.exe" {0}*' -f $p),
        '    exit /b !ERRORLEVEL!',
        '  )',
        ')',
        '1>&2 echo Roblox Studio MCP server not found. Install Roblox Studio and open it once.',
        'exit /b 1'
    )

    Set-Content -LiteralPath $bat -Value $lines -Encoding ascii
    Write-Log "Wrote a placeholder MCP launcher: $bat"
}

function Write-McpConfig {
    $agents = Join-Path $env:USERPROFILE '.agents'
    New-Item -ItemType Directory -Force -Path $agents | Out-Null

    $path = Join-Path $agents 'mcp.json'
    $ours = [ordered]@{
        'blender'       = [ordered]@{ command = 'uvx'; args = @('mcp-for-blender') }
        'windows-mcp'   = [ordered]@{ command = 'uvx'; args = @('windows-mcp', 'serve') }
        'Roblox Studio' = [ordered]@{ command = 'cmd.exe'; args = @('/c', '%LOCALAPPDATA%\Roblox\mcp.bat') }
    }

    $top = [ordered]@{}
    $servers = [ordered]@{}

    if (Test-Path -LiteralPath $path) {
        $backup = '{0}.bak' -f $path
        Copy-Item -LiteralPath $path -Destination $backup -Force
        Write-Log "Kept a copy of the old MCP config: $backup"

        try {
            $existing = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        } catch {
            Write-Log "The old MCP config is not valid JSON. Writing a new one." 'WARN'
            $existing = $null
        }

        if ($existing) {
            foreach ($property in $existing.PSObject.Properties) {
                if ($property.Name -eq 'mcpServers') { continue }
                $top[$property.Name] = $property.Value
            }

            if ($existing.PSObject.Properties['mcpServers']) {
                foreach ($property in $existing.mcpServers.PSObject.Properties) {
                    $servers[$property.Name] = $property.Value
                }
            }
        }
    }

    foreach ($name in $ours.Keys) {
        $servers[$name] = $ours[$name]
    }

    $top['mcpServers'] = $servers
    $json = $top | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($path, $json)

    Write-Log "Wrote the MCP config: $path"
    foreach ($name in $ours.Keys) {
        Write-Log ('  {0}: {1} {2}' -f $name, $ours[$name].command, ($ours[$name].args -join ' '))
    }
    Add-Result -Name 'MCP config' -Status 'installed' -Version '3 servers' -Note $path
}

# Main -----------------------------------------------------------------------

Write-Log 'Starting the Windows tool setup.'

if ($env:RUNNER_OS -and $env:RUNNER_OS -ne 'Windows') {
    Write-Log 'This script is for Windows only. Nothing to do.'
    exit 0
}

Write-Log ('Tools go in {0}. Temporary files go in {1}.' -f $env:LOCALAPPDATA, (Split-Path -Parent (Get-TempFile 'x')))

$null = Invoke-Step -Name 'Roblox Studio' -Action { Install-Studio }
$null = Invoke-Step -Name 'uv' -Action { Install-Uv }
$null = Invoke-Step -Name 'Blender' -Action { Install-Blender }
$null = Invoke-Step -Name 'Blender add-on' -Action { Install-BlenderAddon }
$null = Invoke-Step -Name 'Software OpenGL' -Action { Install-SoftwareOpenGL }
$null = Invoke-Step -Name 'MCP launcher' -Action { Write-RobloxMcpLauncher }
$null = Invoke-Step -Name 'MCP config' -Action { Write-McpConfig }

# A failed step returns before it records a result. Name it in the summary.
$recorded = @($script:Results | ForEach-Object { $_.Name })
$expected = @(
    'Roblox Studio',
    'uv',
    'Blender',
    'MCP for Blender add-on',
    'Software OpenGL (Mesa)',
    'MCP config'
)

foreach ($name in $expected) {
    if ($recorded -notcontains $name) {
        Add-Result -Name $name -Status 'failed' -Version ''
    }
}

Write-Log ''
Write-Log '===== Tool summary ====='
foreach ($result in $script:Results) {
    Write-Log ('{0,-28} {1,-10} {2}' -f $result.Name, $result.Status, ($result.Version + ' ' + $result.Note).Trim())
}
Write-Log '======================='
Write-Log 'The desktop starts next. One click is still needed inside the VM: sign in to Studio, approve the MCP upload folder in Studio, and turn on the Blender add-on.'

# Never fail the job because of a tool.
exit 0
