[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('check', 'build', 'run', 'test', 'package', 'install')]
    [string] $Task = 'check',

    # One test package under tests/; every one when omitted.
    [Parameter(Position = 1)]
    [string] $Package,

    # Exact Odin test names, comma-separated; use with one package for a focused rerun.
    [ValidatePattern('^[A-Za-z0-9_.,]*$')]
    [string] $TestNames,

    [ValidateRange(1, 900)]
    [int] $TestTimeoutSeconds = 300,

    # Optimised build with the Windows subsystem, so no console window opens beside the app.
    [switch] $Release,

    # The Cosmos checkout to build against instead of the one tools/cosmos.ps1 finds.
    [string] $Cosmos
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
if ($TestNames -and ($Task -ne 'test' -or -not $Package)) { throw 'TestNames requires test and a package.' }
if ($Package -and $Task -ne 'test') { throw 'Package requires test.' }
if ($Release -and $Task -notin @('build', 'run')) { throw 'Release requires build or run.' }

# Clipmos builds on Cosmos, the owner's framework for his family of apps. tools/cosmos.json pins the
# commit it is known to build against; any other checkout still builds, with a warning.
. "$PSScriptRoot/tools/cosmos.ps1"
$pin = Get-CosmosPin
$cosmosRoot = Resolve-CosmosRoot $PSScriptRoot $Cosmos
$cosmosSkew = $false
if (-not (Test-CosmosPinned $cosmosRoot $pin.commit)) {
    $cosmosSkew = $true
    Write-Warning "Cosmos at $cosmosRoot is not a clean checkout of the pinned $($pin.commit.Substring(0, 12))."
}
. "$cosmosRoot/tools/build-common.ps1"
. "$PSScriptRoot/tools/deps.ps1"

$testPackages = @(Get-Packages 'tests')
# The app's subpackages under src/ (clipmos:<name>); package main is src/ itself.
$sourcePackages = @(Get-Packages 'src')
$vetPackages = @('main') + $sourcePackages + ($testPackages | ForEach-Object { "${_}_test" })

# Cosmos vets its own packages; these flags vet Clipmos's.
$flags = @('-collection:clipmos=src', "-collection:cosmos=$cosmosRoot/src") + $CosmosStrictFlags +
    "-vet-packages:$($vetPackages -join ',')"
$resource = @()
if (Test-Path 'assets/clipmos.rc') { $resource = @('-resource:assets/clipmos.rc') }

New-Item -ItemType Directory -Force build | Out-Null

function Get-BuildId {
    try {
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return 'unknown' }
        $head = & git rev-parse --short HEAD 2>$null
        if ($LASTEXITCODE -ne 0) { return 'unknown' }
        $status = & git status --porcelain 2>$null
        if ($LASTEXITCODE -ne 0) { return 'unknown' }
        if ($status -or $cosmosSkew) { return "$head+dirty" }
        return "$head"
    } catch {
        return 'unknown'
    }
}

# The release tag, such as v1.0.0, of a clean checkout of exactly that tag; '' for any other build.
function Get-ReleaseTag([string] $BuildId) {
    if ($BuildId -match '\+dirty$|^unknown$') { return '' }
    $tags = @(& git tag --points-at HEAD)
    if ($LASTEXITCODE -ne 0) { throw "git tag --points-at HEAD failed with exit code $LASTEXITCODE." }
    if ($tags.Count -eq 0) { return '' }
    return $tags[0].Trim()
}

# assets/version.rc gives clipmos.exe a version resource from this header. A release tag such as
# v1.2.3-beta.1 gives 1,2,3,0 and its own text; any other build is 0,0,0,0, named by its build ID.
function Write-VersionHeader([string] $BuildId, [string] $Version) {
    $number = '0,0,0,0'
    $text = "dev $BuildId"
    if ($Version -match '^(\d+)\.(\d+)\.(\d+)') {
        $number = "$($Matches[1]),$($Matches[2]),$($Matches[3]),0"
        $text = $Version
    }
    $header = "#define CLIPMOS_VERSION_NUMBER $number`r`n#define CLIPMOS_VERSION_TEXT `"$text`"`r`n"
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'build/version.h'), $header)
}

# Builds clipmos.exe and puts the pinned libmpv, ffmpeg, ffprobe and the FFmpeg DLLs beside it, where the app loads
# libmpv from and process.tool_path finds ffmpeg and ffprobe.
function Build-App([string] $Output = 'build/clipmos.exe', [switch] $AsRelease) {
    $buildId = Get-BuildId
    $version = (Get-ReleaseTag $buildId) -replace '^v', ''
    Write-VersionHeader $buildId $version
    # cosmos:platform links the notification and WebView2 bridges from the Cosmos checkout.
    Build-CosmosNative $cosmosRoot
    $outDir = Split-Path $Output
    if ($outDir) { New-Item -ItemType Directory -Force $outDir | Out-Null }
    $opt = $Release -or $AsRelease
    [string[]] $mode = if ($opt) { @('-o:speed', '-subsystem:windows') } else { @('-debug', '-subsystem:console') }
    Invoke-Odin build src "-out:$Output" @mode @flags @resource
    $dll = Install-Libmpv $PSScriptRoot
    $ffmpeg = Install-Ffmpeg $PSScriptRoot
    Copy-IfNewer (@(Get-Item -LiteralPath $dll) + (Get-FfmpegFiles $ffmpeg)) $outDir
}

# Stages a distributable release package under build/package/Clipmos and zips it with a SHA-256 file.
function Build-Package {
    Build-App 'build/release/clipmos.exe' -AsRelease
    $buildId = Get-BuildId
    $stage = 'build/package/Clipmos'
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    New-Item -ItemType Directory -Force $stage | Out-Null
    Copy-Item -LiteralPath 'build/release/clipmos.exe' -Destination "$stage/clipmos.exe"
    Copy-Item -LiteralPath 'build/release/libmpv-2.dll' -Destination "$stage/libmpv-2.dll"
    # ffmpeg.exe, ffprobe.exe and their DLLs, which Build-App put beside the release build.
    $ffmpeg = Install-Ffmpeg $PSScriptRoot
    foreach ($file in Get-FfmpegFiles $ffmpeg) {
        Copy-Item -LiteralPath (Join-Path 'build/release' $file.Name) -Destination "$stage/$($file.Name)"
    }
    # The GPL components above ship with their notices and license texts, and the exact FFmpeg build's
    # configuration and library list, which the notices refer to.
    Copy-Item -LiteralPath 'THIRD_PARTY_NOTICES.txt' -Destination "$stage/THIRD_PARTY_NOTICES.txt"
    Copy-Item -LiteralPath 'licenses' -Destination "$stage/licenses" -Recurse
    Copy-Item -LiteralPath (Join-Path (Split-Path $ffmpeg) 'README.txt') -Destination "$stage/licenses/FFmpeg-build-README.txt"
    Copy-Item -LiteralPath 'tools/install.ps1' -Destination "$stage/install.ps1"
    Copy-Item -LiteralPath 'tools/Install Clipmos.cmd' -Destination "$stage/Install Clipmos.cmd"
    Copy-Item -LiteralPath 'tools/uninstall.ps1' -Destination "$stage/uninstall.ps1"
    [IO.File]::WriteAllText((Join-Path $PWD "$stage/build.txt"), "$buildId`r`n")
    # install.ps1 installs exactly what this list names, so the stage above is the one file list. The two
    # installer entry points stay in the package and are not installed.
    $stageRoot = (Resolve-Path -LiteralPath $stage).Path
    $manifest = @(Get-ChildItem -LiteralPath $stageRoot -Recurse -File |
        ForEach-Object { $_.FullName.Substring($stageRoot.Length + 1) } |
        Where-Object { $_ -notin 'install.ps1', 'Install Clipmos.cmd' } | Sort-Object)
    [IO.File]::WriteAllText((Join-Path $stageRoot 'files.txt'), (($manifest | ForEach-Object { "$_`r`n" }) -join ''))
    $label = Get-ReleaseTag $buildId
    if (-not $label) { $label = $buildId }
    $archive = "build/Clipmos-$label-windows-x64.zip"
    $archivePath = Join-Path $PWD $archive
    Remove-Item -LiteralPath $archivePath -Force -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    # IncludeBaseDirectory = $true puts the Clipmos/ folder inside the ZIP, matching Compress-Archive.
    [IO.Compression.ZipFile]::CreateFromDirectory($stageRoot, $archivePath, [IO.Compression.CompressionLevel]::Optimal, $true)
    $stream = [IO.File]::OpenRead($archivePath)
    try {
        $sha256 = [Security.Cryptography.SHA256]::Create()
        $hash = -join ($sha256.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') })
    } finally { $stream.Dispose() }
    [IO.File]::WriteAllText("$archivePath.sha256", "$hash  $(Split-Path $archive -Leaf)`r`n")
    Write-Output "Package: $archive"
}

switch ($Task) {
    'check' {
        Build-StyleCheck 'build/stylecheck.exe' $flags
        Invoke-StyleCheck 'build/stylecheck.exe' @()
        Invoke-Odin check src @flags
        # The headless platform backend, which the headless tests use, must keep compiling beside Win32.
        Invoke-Odin check src '-define:COSMOS_HEADLESS=true' @flags
        # Subpackages the app does not import yet still compile and vet on their own.
        foreach ($name in $sourcePackages) {
            Invoke-Odin check "src/$name" -no-entry-point @flags
        }
    }
    'build' { Build-App }
    'package' { Build-Package }
    'install' {
        Build-Package
        & 'build/package/Clipmos/install.ps1'
    }
    'run' {
        Build-App
        # PowerShell does not wait for a Windows-subsystem executable it starts directly; piping its
        # output makes it wait, so the exit code below is the app's in both modes.
        if ($Release) { & build/clipmos.exe | Out-Host } else { & build/clipmos.exe }
        exit $LASTEXITCODE
    }
    'test' {
        . "$cosmosRoot/tools/test-budget.ps1"
        Build-CosmosNative $cosmosRoot
        # Test executables are built into build/test and load libmpv, and resolve ffmpeg and ffprobe through
        # process.tool_path, from beside themselves. Test helpers that run a bare "ffmpeg" or "ffprobe" to make
        # media find the same pinned build first on PATH, so no test depends on an FFmpeg installed on the machine.
        $dll = Install-Libmpv $PSScriptRoot
        $ffmpeg = Install-Ffmpeg $PSScriptRoot
        Copy-IfNewer (@(Get-Item -LiteralPath $dll) + (Get-FfmpegFiles $ffmpeg)) 'build/test'
        $targets = if ($Package) { @($Package) } else { $testPackages }
        if ($targets.Count -eq 0) { throw 'No test packages found under tests/.' }
        foreach ($name in $targets) {
            if ($name -notin $testPackages) { throw "No test package named $name." }
        }
        $budget = Enter-TestBudget
        # Restored below, since a script run from an interactive PowerShell shares its environment.
        $savedPath = $env:PATH
        $env:PATH = "$ffmpeg;$env:PATH"
        try {
            # Run every package so one failure does not hide the state of the rest.
            $failed = @()
            foreach ($name in $targets) {
                $required = if ($TestNames) { $TestNames.Split(',') } else { @() }
                # A package named *_headless tests the app on the headless platform backend.
                $arguments = if ($name -like '*_headless') { $flags + '-define:COSMOS_HEADLESS=true' } else { $flags }
                $run = Invoke-OdinTest "tests/$name" $name $arguments $TestNames $required $TestTimeoutSeconds
                if ($run.Code -ne 0) { $failed += $name }
            }
            if ($failed) {
                Write-Output "Failed test packages: $($failed -join ', ')"
                exit 1
            }
        } finally {
            $env:PATH = $savedPath
            Exit-TestBudget $budget
        }
    }
}
