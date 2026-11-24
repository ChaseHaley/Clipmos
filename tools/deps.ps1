<#
.SYNOPSIS
Installs the pinned third-party binaries Clipmos links against and ships beside clipmos.exe.

.DESCRIPTION
Dot-sourced by build.ps1; defining the functions below has no other effect.

libmpv comes from shinchiro's mpv-winbuild-cmake dev archive pinned in tools/deps.json. Clipmos needs mpv 0.42 or
newer because that release added MPV_RENDER_API_TYPE_D3D11, which lets mpv render straight into the app's D3D11
device. The plain x86_64 build is used rather than x86_64-v3 so Clipmos runs on any x64 CPU, not only ones with
AVX2.

ffmpeg and ffprobe come from gyan.dev's versioned "full_build-shared" release archive, pinned in tools/deps.json:
a GPL build whose ffmpeg.exe and ffprobe.exe load the FFmpeg DLLs beside them, and which includes the libx264 and
h264_nvenc encoders export uses. Versioned releases on GyanD/codexffmpeg stay published, unlike the dated git
builds, so the pin keeps resolving.

Every archive is refused unless its SHA-256 matches the pin, so every machine builds against the same bytes.

.EXAMPLE
. ./tools/deps.ps1
$dll = Install-Libmpv $PSScriptRoot
$ffmpeg = Install-Ffmpeg $PSScriptRoot
#>

<#
.SYNOPSIS
Returns the absolute path of the first file named $Marker in the pinned archive $Name of tools/deps.json, downloading
and extracting the archive first when needed.

.DESCRIPTION
The archive is extracted to <Repository>/build/deps/<Name>-<first 12 hex of the SHA-256>, so a new pin lands in a new
directory and an existing one is reused without network access. Extraction happens in a staging directory that is
renamed into place only once complete, so an interrupted run is never mistaken for a finished one. A cached
directory without $Marker is not a usable install and is rebuilt from the archive.
#>
function Install-PinnedArchive([string] $Repository, [string] $Name, [string] $Marker) {
    $ErrorActionPreference = 'Stop'
    # Assigned inside the function, so the caller's progress preference is left untouched.
    $ProgressPreference = 'SilentlyContinue'

    $pins = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'deps.json') -Raw | ConvertFrom-Json
    $pin = $pins.$Name
    if (-not $pin) { throw "tools/deps.json has no pin named $Name." }
    $sha256 = "$($pin.sha256)".ToLowerInvariant()
    if ($sha256 -notmatch '^[0-9a-f]{64}$') { throw "tools/deps.json pins $Name sha256 '$($pin.sha256)', which is not 64 hex digits." }

    $deps = Join-Path $Repository 'build/deps'
    $target = Join-Path $deps "$Name-$($sha256.Substring(0, 12))"
    if (Test-Path -LiteralPath $target -PathType Container) {
        $file = Get-ChildItem -LiteralPath $target -Recurse -File -Filter $Marker | Select-Object -First 1
        if ($file) { return $file.FullName }
        Remove-Item -LiteralPath $target -Recurse -Force
    }

    New-Item -ItemType Directory -Force $deps | Out-Null
    $archive = Join-Path $deps "$(Split-Path $pin.url -Leaf).partial"
    Write-Host "Downloading $($pin.url)"
    Invoke-WebRequest $pin.url -OutFile $archive -UseBasicParsing
    $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $sha256) {
        Remove-Item -LiteralPath $archive -Force
        throw "$($pin.url) has SHA-256 $actual; tools/deps.json pins $sha256."
    }

    # Windows' own bsdtar reads .7z through liblzma; the GNU tar that Git puts on PATH does not, hence the full path.
    $staging = "$target.staging"
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $staging | Out-Null
    & "$env:SystemRoot\System32\tar.exe" -xf $archive -C $staging
    if ($LASTEXITCODE -ne 0) { throw "tar.exe exited with $LASTEXITCODE extracting $archive." }
    Move-Item -LiteralPath $staging -Destination $target
    Remove-Item -LiteralPath $archive -Force

    $file = Get-ChildItem -LiteralPath $target -Recurse -File -Filter $Marker | Select-Object -First 1
    if (-not $file) { throw "$($pin.url) has no $Marker; check the $Name pin in tools/deps.json." }
    return $file.FullName
}

<#
.SYNOPSIS
Returns the absolute path of the pinned libmpv-2.dll, downloading and extracting it first when needed.

.DESCRIPTION
The headers under include/mpv stay in the extracted tree for the Odin bindings.
#>
function Install-Libmpv([string] $Repository) {
    return Install-PinnedArchive $Repository 'libmpv' 'libmpv-2.dll'
}

<#
.SYNOPSIS
Returns the absolute path of the pinned FFmpeg build's bin folder, downloading and extracting it first when needed.

.DESCRIPTION
The folder holds ffmpeg.exe, ffprobe.exe and the FFmpeg DLLs they load; Get-FfmpegFiles lists the ones Clipmos ships.
#>
function Install-Ffmpeg([string] $Repository) {
    $ffmpeg = Install-PinnedArchive $Repository 'ffmpeg' 'ffmpeg.exe'
    $bin = Split-Path $ffmpeg
    if (-not (Test-Path -LiteralPath (Join-Path $bin 'ffprobe.exe') -PathType Leaf)) {
        throw "The pinned FFmpeg build has no ffprobe.exe beside $ffmpeg; check the ffmpeg pin in tools/deps.json."
    }
    return $bin
}

<#
.SYNOPSIS
The files of an Install-Ffmpeg bin folder that Clipmos ships: ffmpeg.exe, ffprobe.exe and every DLL they load.

.DESCRIPTION
ffplay.exe is left out, since Clipmos never runs it.
#>
function Get-FfmpegFiles([string] $Bin) {
    return @(Get-ChildItem -LiteralPath $Bin -File |
        Where-Object { $_.Name -in 'ffmpeg.exe', 'ffprobe.exe' -or $_.Extension -eq '.dll' })
}

<#
.SYNOPSIS
Copies each of $Files into $Destination unless the copy there is at least as new, so rebuilds skip unchanged binaries.
#>
function Copy-IfNewer([IO.FileInfo[]] $Files, [string] $Destination) {
    New-Item -ItemType Directory -Force $Destination | Out-Null
    foreach ($file in $Files) {
        $copy = Join-Path $Destination $file.Name
        if (-not (Test-Path -LiteralPath $copy) -or (Get-Item -LiteralPath $copy).LastWriteTimeUtc -lt $file.LastWriteTimeUtc) {
            Copy-Item -LiteralPath $file.FullName -Destination $Destination -Force
        }
    }
}
