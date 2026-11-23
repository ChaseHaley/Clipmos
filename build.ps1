[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('check', 'build', 'run', 'test')]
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
if (-not (Test-CosmosPinned $cosmosRoot $pin.commit)) {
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

# Builds build/clipmos.exe and puts the pinned libmpv beside it, where the app loads it from.
function Build-App {
    # cosmos:platform links the notification and WebView2 bridges from the Cosmos checkout.
    Build-CosmosNative $cosmosRoot
    [string[]] $mode = if ($Release) { @('-o:speed', '-subsystem:windows') } else { @('-debug', '-subsystem:console') }
    Invoke-Odin build src '-out:build/clipmos.exe' @mode @flags @resource
    $dll = Install-Libmpv $PSScriptRoot
    $copy = Join-Path 'build' (Split-Path $dll -Leaf)
    if (-not (Test-Path -LiteralPath $copy) -or
        (Get-Item -LiteralPath $copy).LastWriteTimeUtc -lt (Get-Item -LiteralPath $dll).LastWriteTimeUtc) {
        Copy-Item -LiteralPath $dll -Destination build/ -Force
    }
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
        # Test executables are built into build/test and load libmpv from beside themselves.
        $dll = Install-Libmpv $PSScriptRoot
        New-Item -ItemType Directory -Force build/test | Out-Null
        Copy-Item -LiteralPath $dll -Destination build/test/ -Force
        $targets = if ($Package) { @($Package) } else { $testPackages }
        if ($targets.Count -eq 0) { throw 'No test packages found under tests/.' }
        foreach ($name in $targets) {
            if ($name -notin $testPackages) { throw "No test package named $name." }
        }
        $budget = Enter-TestBudget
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
            Exit-TestBudget $budget
        }
    }
}
