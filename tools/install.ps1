# Installs or updates Clipmos for the current user at %LOCALAPPDATA%\Programs\Clipmos and creates a
# Start menu shortcut that stays valid across versions (so you can pin it once). It installs from either of
# two places:
#   - an extracted release ZIP or build/package/Clipmos (./build.ps1 install): run this file, or double-click
#     "Install Clipmos.cmd", which runs it without changing the execution policy;
#   - the web: irm https://github.com/ChaseHaley/Clipmos/releases/latest/download/install.ps1 | iex
#     The copy attached to each release names that release's ZIP and SHA-256 (tools/release-installer.ps1
#     fills them in); it downloads the ZIP, refuses it unless the hash matches, and installs from it. That
#     copy downloads however it runs: piped into iex, as a file, or from update.ps1 (Update in Clipmos's menu).
# A running Clipmos keeps running the files it started with; restarting it starts the new ones.
# Everything after the parameters runs inside one script block, so a download cut short fails to parse
# rather than running part of the installer.
[CmdletBinding()]
param(
    # Override the install folder (defaults to %LOCALAPPDATA%\Programs\Clipmos).
    [string] $Destination = (Join-Path $env:LOCALAPPDATA 'Programs\Clipmos'),

    # Override the Start menu shortcut path (defaults to the current user's Start menu Programs folder); an
    # empty path leaves the Start menu alone, as an update does.
    [string] $ShortcutPath = (Join-Path ([Environment]::GetFolderPath('Programs')) 'Clipmos.lnk')
)

& {
    $ErrorActionPreference = 'Stop'
    # tools/release-installer.ps1 replaces these two lines in the copy it attaches to a release.
    $releaseArchiveUrl = ''
    $releaseSha256 = ''

    # Installs exactly the files build.ps1's package stage lists in files.txt, refusing a package that lacks
    # any of them, and keeps files.txt beside them so uninstall.ps1 removes exactly those.
    # A running Clipmos holds clipmos.exe and libmpv-2.dll open. Windows lets a file in use be renamed but
    # not overwritten, so each file being replaced first moves into a folder under .replaced, which the next
    # install empties once nothing uses it. A copy that fails puts every file back, so the install is never
    # left with files from two builds.
    function Install-PackageFiles([string] $Source, [string] $TargetDir) {
        $manifest = Join-Path $Source 'files.txt'
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { throw 'The package has no files.txt.' }
        $names = @(Get-Content -LiteralPath $manifest | Where-Object { $_ -ne '' })
        $missing = @($names | Where-Object { -not (Test-Path -LiteralPath (Join-Path $Source $_) -PathType Leaf) })
        if ($missing.Count -gt 0) { throw "The package is incomplete; missing: $($missing -join ', ')." }
        New-Item -ItemType Directory -Force $TargetDir | Out-Null
        $replaced = Join-Path $TargetDir '.replaced'
        if (Test-Path -LiteralPath $replaced) {
            # Files a process still runs from cannot be deleted yet; a later install removes them.
            Get-ChildItem -LiteralPath $replaced -Force | ForEach-Object {
                Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        $aside = Join-Path $replaced ([guid]::NewGuid())
        $moved = [Collections.Generic.List[object]]::new()
        $copied = [Collections.Generic.List[string]]::new()
        try {
            foreach ($name in $names) {
                $target = Join-Path $TargetDir $name
                New-Item -ItemType Directory -Force (Split-Path $target) | Out-Null
                if (Test-Path -LiteralPath $target -PathType Leaf) {
                    $old = Join-Path $aside $name
                    New-Item -ItemType Directory -Force (Split-Path $old) | Out-Null
                    Move-Item -LiteralPath $target -Destination $old
                    $moved.Add(@($target, $old))
                }
                Copy-Item -LiteralPath (Join-Path $Source $name) -Destination $target
                $copied.Add($target)
            }
        } catch {
            foreach ($target in $copied) { Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue }
            foreach ($pair in $moved) { Move-Item -LiteralPath $pair[1] -Destination $pair[0] -ErrorAction SilentlyContinue }
            throw
        }
        if ((Test-Path -LiteralPath $replaced) -and -not (Get-ChildItem -LiteralPath $replaced -Recurse -File -Force)) {
            Remove-Item -LiteralPath $replaced -Recurse -Force
        }
        Copy-Item -LiteralPath $manifest -Destination (Join-Path $TargetDir 'files.txt')
    }

    function Get-ReleasePackage([string] $Directory) {
        $archive = Join-Path $Directory 'Clipmos.zip'
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $releaseArchiveUrl -OutFile $archive -UseBasicParsing
        $stream = [IO.File]::OpenRead($archive)
        try {
            $sha256 = [Security.Cryptography.SHA256]::Create()
            $actual = -join ($sha256.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') })
        } finally { $stream.Dispose() }
        if ($actual -ne $releaseSha256) {
            throw "The download's SHA-256 is $actual, not the release's $releaseSha256. Nothing was installed."
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($archive, $Directory)
        return Join-Path $Directory 'Clipmos'
    }

    $installed = Join-Path $Destination 'clipmos.exe'
    $running = @(Get-Process -Name clipmos -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $installed })

    $download = $null
    if ($releaseArchiveUrl) {
        $download = Join-Path ([IO.Path]::GetTempPath()) "Clipmos-install-$([guid]::NewGuid())"
        New-Item -ItemType Directory $download | Out-Null
    } elseif ($PSCommandPath) {
        $source = $PSScriptRoot
        if (-not (Test-Path -LiteralPath (Join-Path $source 'clipmos.exe') -PathType Leaf)) {
            throw 'Extract the Clipmos package (or run ./build.ps1 install), then run its install.ps1.'
        }
    } else {
        throw 'This install.ps1 names no release. Extract a Clipmos package and run its install.ps1.'
    }
    try {
        if ($download) {
            Write-Output "Downloading $releaseArchiveUrl"
            $source = Get-ReleasePackage $download
        }
        Install-PackageFiles $source $Destination
    } finally {
        if ($download) { Remove-Item -LiteralPath $download -Recurse -Force -ErrorAction SilentlyContinue }
    }

    if ($ShortcutPath) {
        New-Item -ItemType Directory -Force (Split-Path $ShortcutPath) | Out-Null
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($ShortcutPath)
        $shortcut.TargetPath = $installed
        $shortcut.WorkingDirectory = [Environment]::GetFolderPath('UserProfile')
        $shortcut.IconLocation = "$($shortcut.TargetPath),0"
        $shortcut.Save()
    }
    Write-Output "Installed: $Destination"
    if ($ShortcutPath) { Write-Output "Start menu shortcut: $ShortcutPath" }
    Write-Output "To uninstall: powershell -ExecutionPolicy Bypass -File `"$Destination\uninstall.ps1`""
    if ($running.Count -gt 0) {
        Write-Output 'Clipmos is running the previous version; restart it to use the new one.'
    }
}
