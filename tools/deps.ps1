<#
.SYNOPSIS
Installs the pinned third-party binaries Clipmos links against.

.DESCRIPTION
Dot-sourced by build.ps1; defining the functions below has no other effect.

libmpv comes from shinchiro's mpv-winbuild-cmake dev archive pinned in tools/deps.json. Clipmos needs mpv 0.42 or
newer because that release added MPV_RENDER_API_TYPE_D3D11, which lets mpv render straight into the app's D3D11
device. The plain x86_64 build is used rather than x86_64-v3 so Clipmos runs on any x64 CPU, not only ones with
AVX2. The archive is refused unless its SHA-256 matches the pin, so every machine builds against the same bytes.

.EXAMPLE
. ./tools/deps.ps1
$dll = Install-Libmpv $PSScriptRoot
#>

<#
.SYNOPSIS
Returns the absolute path of the pinned libmpv-2.dll, downloading and extracting it first when needed.

.DESCRIPTION
The archive is extracted to <Repository>/build/deps/libmpv-<first 12 hex of the SHA-256>, so a new pin lands in a
new directory and an existing one is reused without network access. Extraction happens in a staging directory that
is renamed into place only once complete, so an interrupted run is never mistaken for a finished one. The headers
under include/mpv stay in the extracted tree for the Odin bindings.
#>
function Install-Libmpv([string] $Repository) {
    $ErrorActionPreference = 'Stop'
    # Assigned inside the function, so the caller's progress preference is left untouched.
    $ProgressPreference = 'SilentlyContinue'

    $pins = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'deps.json') -Raw | ConvertFrom-Json
    $pin = $pins.libmpv
    $sha256 = "$($pin.sha256)".ToLowerInvariant()
    if ($sha256 -notmatch '^[0-9a-f]{64}$') { throw "tools/deps.json pins libmpv sha256 '$($pin.sha256)', which is not 64 hex digits." }

    $deps = Join-Path $Repository 'build/deps'
    $target = Join-Path $deps "libmpv-$($sha256.Substring(0, 12))"
    if (Test-Path -LiteralPath $target -PathType Container) {
        $dll = Get-ChildItem -LiteralPath $target -Recurse -File -Filter 'libmpv-2.dll' | Select-Object -First 1
        if ($dll) { return $dll.FullName }
        # A target without the DLL is not a usable install; rebuild it from the archive.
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

    $dll = Get-ChildItem -LiteralPath $target -Recurse -File -Filter 'libmpv-2.dll' | Select-Object -First 1
    if (-not $dll) { throw "$($pin.url) has no libmpv-2.dll; check the pin in tools/deps.json." }
    return $dll.FullName
}
