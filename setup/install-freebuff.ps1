# Install Freebuff Desktop and start it at logon.
#
# The MCP servers for Roblox Studio, Blender and the Windows tools are already
# written to the user profile's .agents\mcp.json by setup/install-tools.ps1.
# Desktop is what reads that file and starts them. Without Desktop they never run.
#
# After this step the user opens Desktop once in the remote desktop and signs in.
# Sign-in is theirs: it is a browser or GitHub/Google step, not a script's job.

[CmdletBinding()]
param(
    [string]$DownloadUrl = 'https://freebuff.com/api/desktop/download/windows',
    [int]$InstallTimeoutSeconds = 300,
    [switch]$Launch
)

$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
}

function Find-Desktop {
    $roots = @(
        (Join-Path $env:LOCALAPPDATA 'Programs'),
        (Join-Path $env:ProgramFiles 'Freebuff')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }

    foreach ($root in $roots) {
        $exe = Get-ChildItem -LiteralPath $root -Filter 'Freebuff*.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notmatch 'uninstall' } |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1
        if ($exe) { return $exe.FullName }
    }
    return $null
}

function Add-StartupShortcut {
    param([string]$Exe)

    $startup = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
    if (-not (Test-Path -LiteralPath $startup)) { New-Item -ItemType Directory -Path $startup -Force | Out-Null }
    $linkPath = Join-Path $startup 'Freebuff Desktop.lnk'

    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($linkPath)
    $link.TargetPath = $Exe
    $link.WorkingDirectory = Split-Path -Parent $Exe
    $link.Description = 'Freebuff Desktop'
    $link.Save()
    Write-Log "Startup shortcut written: $linkPath"
}

try {
    Write-Log 'Starting the Freebuff Desktop setup.'

    $exe = Find-Desktop
    if ($exe) {
        Write-Log "Freebuff Desktop is already installed: $exe"
    }
    else {
        $temp = Join-Path ([System.IO.Path]::GetTempPath()) 'FreebuffSetup.exe'
        Write-Log "Downloading $DownloadUrl"
        $progress = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $DownloadUrl -OutFile $temp -UseBasicParsing
        $ProgressPreference = $progress

        $size = [math]::Round((Get-Item -LiteralPath $temp).Length / 1MB, 1)
        Write-Log "Downloaded $size MB to $temp"

        Write-Log 'Running the installer with /S. This can take a few minutes.'
        $process = Start-Process -FilePath $temp -ArgumentList '/S' -PassThru
        if (-not $process.WaitForExit($InstallTimeoutSeconds * 1000)) {
            Write-Log 'The installer is still running. Waiting a little longer.' 'WARN'
            $process.WaitForExit(120000) | Out-Null
        }
        Write-Log ('The installer exited with code {0}.' -f $process.ExitCode)

        $deadline = (Get-Date).AddSeconds(90)
        while ((Get-Date) -lt $deadline) {
            $exe = Find-Desktop
            if ($exe) { break }
            Start-Sleep -Seconds 5
        }

        if (-not $exe) {
            Write-Log 'Freebuff Desktop did not appear after the installer ran.' 'WARN'
            exit 1
        }
        Write-Log "Freebuff Desktop installed: $exe"
    }

    if ($exe) { Add-StartupShortcut -Exe $exe }

    if ($Launch -and $exe) {
        Write-Log 'Launching Freebuff Desktop.'
        Start-Process -FilePath $exe
    }
    exit 0
}
catch {
    Write-Log ("The Freebuff Desktop setup failed: {0}" -f $_.Exception.Message) 'WARN'
    exit 1
}
