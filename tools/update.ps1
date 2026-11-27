# Updates the installed Clipmos to the latest release while it runs; the Update item of Clipmos's menu runs
# this copy, installed beside clipmos.exe. It downloads the latest release's install.ps1, which is pinned to
# that release's ZIP and SHA-256, and runs it unless that release is already installed. The installer moves
# the running files aside, so Clipmos keeps running until it restarts into the new ones. The Start menu
# shortcut install.ps1 made the first time already starts the installed clipmos.exe, so it is left alone.
#
# Every line goes to -Log; its last line is the message Clipmos shows. The exit code says what happened:
#   0      a newer Clipmos is installed, by this run or an earlier one; restarting Clipmos starts it
#   3      the running Clipmos is the latest release, or newer
#   other  the update failed and the install is unchanged
param(
    [Parameter(Mandatory)]
    [string] $Log,

    # The running Clipmos's version, such as 0.2.0; an untagged build passes none and always updates.
    [string] $RunningVersion = '',

    # Tests point this at a pinned install.ps1 they serve.
    [string] $InstallerUrl = 'https://github.com/ChaseHaley/Clipmos/releases/latest/download/install.ps1'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[IO.File]::WriteAllText($Log, '')
function Write-Log([string] $Line) { [IO.File]::AppendAllText($Log, "$Line`r`n") }

# 1.2.3 from 1.2.3 or 1.2.3-beta.1; $null for anything else.
function Get-VersionNumber([string] $Text) {
    if ($Text -match '^(\d+)\.(\d+)\.(\d+)') { return [version] "$($Matches[1]).$($Matches[2]).$($Matches[3])" }
    return $null
}

try {
    $destination = Join-Path $env:LOCALAPPDATA 'Programs\Clipmos'
    if ($PSScriptRoot.TrimEnd('\') -ne $destination.TrimEnd('\')) {
        throw "Only an installed Clipmos updates itself; this one runs from $PSScriptRoot."
    }
    Write-Log "Downloading $InstallerUrl"
    $download = Join-Path ([IO.Path]::GetTempPath()) "Clipmos-update-$([guid]::NewGuid()).ps1"
    try {
        Invoke-WebRequest -Uri $InstallerUrl -OutFile $download -UseBasicParsing -TimeoutSec 60
        $installer = [IO.File]::ReadAllText($download)
    } finally { Remove-Item -LiteralPath $download -ErrorAction SilentlyContinue }
    if ($installer -notmatch "\`$releaseArchiveUrl = '[^']*/v([^/']+)/[^/']+'") {
        throw "The latest release's install.ps1 names no release archive."
    }
    $latest = $Matches[1]
    $running = Get-VersionNumber $RunningVersion
    $latestNumber = Get-VersionNumber $latest
    if ($RunningVersion -eq $latest -or ($running -and $latestNumber -and $running -gt $latestNumber)) {
        Write-Log "Clipmos $RunningVersion is up to date."
        exit 3
    }
    $installedVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $destination 'clipmos.exe')).ProductVersion
    if ($installedVersion -ne $latest) {
        Write-Log "Installing Clipmos $latest"
        & ([scriptblock]::Create($installer)) -Destination $destination -ShortcutPath '' *>&1 |
            ForEach-Object { Write-Log "$_" }
    }
    Write-Log "Clipmos $latest is installed."
    exit 0
} catch {
    Write-Log "$($_.Exception.Message)"
    exit 1
}
