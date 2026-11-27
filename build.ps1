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
    [string] $Cosmos,

    # Runs the task on this branch's worktree, made beside the main checkout when the branch has none.
    [string] $Branch,

    # Arguments for the app that run starts, such as '--data-dir=<dir>','--videos-dir=<dir>'.
    [string[]] $AppArgs
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
if ($TestNames -and ($Task -ne 'test' -or -not $Package)) { throw 'TestNames requires test and a package.' }
if ($Package -and $Task -ne 'test') { throw 'Package requires test.' }
if ($Release -and $Task -notin @('build', 'run')) { throw 'Release requires build or run.' }
if ($AppArgs -and $Task -ne 'run') { throw 'AppArgs requires run.' }

# Starts the app at $Exe with $AppArgs and exits with its exit code. PowerShell does not wait for a
# Windows-subsystem executable it starts directly; piping its output makes it wait, so the exit code is the
# app's in both modes.
function Start-App([string] $Exe) {
    if ($Release) { & $Exe @AppArgs | Out-Host } else { & $Exe @AppArgs }
    exit $LASTEXITCODE
}

# The worktree that has branch $Name checked out. A branch without one gets a new worktree beside the main
# checkout, named after that checkout's folder and the last part of the branch name:
# clipping-flat-button-hover for feat/flat-button-hover.
function Get-BranchWorktree([string] $Name) {
    $lines = @(& git worktree list --porcelain)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot list the git worktrees.' }
    $main, $path = $null, $null
    foreach ($line in $lines) {
        if ($line -like 'worktree *') {
            $path = $line.Substring('worktree '.Length)
            if (-not $main) { $main = $path }
        } elseif ($line -eq "branch refs/heads/$Name") {
            return (Resolve-Path -LiteralPath $path).Path
        }
    }
    & git rev-parse --verify --quiet "refs/heads/$Name" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "There is no branch $Name." }
    $target = Join-Path (Split-Path $main -Parent) "$(Split-Path $main -Leaf)-$(($Name -split '/')[-1])"
    if (Test-Path -LiteralPath $target) { throw "$target exists but does not hold $Name." }
    & git worktree add $target $Name | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Cannot make a worktree for $Name at $target." }
    return (Resolve-Path -LiteralPath $target).Path
}

# Another branch builds with its own build.ps1, which may predate options of this one, so only the options
# every version takes are passed on; run builds there and starts the app from here, with $AppArgs.
if ($Branch) {
    $worktree = Get-BranchWorktree $Branch
    if ($worktree -ne $PSScriptRoot) {
        $forward = @(if ($Task -eq 'run') { 'build' } else { $Task })
        if ($Package) { $forward += $Package }
        if ($TestNames) { $forward += '-TestNames', $TestNames }
        if ($PSBoundParameters.ContainsKey('TestTimeoutSeconds')) { $forward += '-TestTimeoutSeconds', $TestTimeoutSeconds }
        if ($Release) { $forward += '-Release' }
        if ($Cosmos) { $forward += '-Cosmos', (Resolve-Path -LiteralPath $Cosmos).Path }
        Write-Host "Using $Branch at $worktree"
        & pwsh -NoProfile -File (Join-Path $worktree 'build.ps1') @forward
        if ($LASTEXITCODE -ne 0 -or $Task -ne 'run') { exit $LASTEXITCODE }
        Start-App (Join-Path $worktree 'build/clipmos.exe')
    }
}

# Clipmos builds on Cosmos, the owner's framework for his family of apps, always against the checkout
# tools/cosmos.ps1 finds as it stands.
. "$PSScriptRoot/tools/cosmos.ps1"
$cosmosRoot = Resolve-CosmosRoot $PSScriptRoot $Cosmos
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
        if ($status) { return "$head+dirty" }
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
    # Update in the app's menu tells tools/update.ps1 which release runs. Literal single quotes keep the
    # version a string in Odin, empty for a build that is not a release.
    Invoke-Odin build src "-out:$Output" @mode @flags @resource "-define:CLIPMOS_VERSION='$version'"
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
    # Clipmos's own MIT license, and the GPL components above with their notices and license texts and the
    # exact FFmpeg build's configuration and library list, which the notices refer to.
    Copy-Item -LiteralPath 'LICENSE' -Destination "$stage/LICENSE.txt"
    Copy-Item -LiteralPath 'THIRD_PARTY_NOTICES.txt' -Destination "$stage/THIRD_PARTY_NOTICES.txt"
    Copy-Item -LiteralPath 'licenses' -Destination "$stage/licenses" -Recurse
    Copy-Item -LiteralPath (Join-Path (Split-Path $ffmpeg) 'README.txt') -Destination "$stage/licenses/FFmpeg-build-README.txt"
    Copy-Item -LiteralPath 'tools/install.ps1' -Destination "$stage/install.ps1"
    Copy-Item -LiteralPath 'tools/Install Clipmos.cmd' -Destination "$stage/Install Clipmos.cmd"
    Copy-Item -LiteralPath 'tools/uninstall.ps1' -Destination "$stage/uninstall.ps1"
    # Installed beside clipmos.exe, where Update in the app's menu runs it.
    Copy-Item -LiteralPath 'tools/update.ps1' -Destination "$stage/update.ps1"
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
        Start-App 'build/clipmos.exe'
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
