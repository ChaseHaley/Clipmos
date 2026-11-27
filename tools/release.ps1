<#
.SYNOPSIS
Starts a Clipmos release: checks main, tags v<Version> and pushes both.

.DESCRIPTION
From a clean main in sync with the remote: runs build.ps1 check, tags v<Version>, then pushes main and
the tag. The tag push starts .github/workflows/release.yml, which builds the package on a GitHub-hosted
runner from the tagged source and publishes the release. Versions with a suffix such as -beta.1 are
published as prereleases.

Clipmos has no Cosmos pin; it builds against the Cosmos checkout tools/cosmos.ps1 finds, as it stands. The
tag message names that checkout's commit, and the workflow builds the release against exactly that commit,
so the checkout must be clean and its commit on Cosmos main. When the commit is on local Cosmos main but not
yet on GitHub, Cosmos main is pushed first.

.EXAMPLE
./tools/release.ps1 0.1.0 -DryRun

.EXAMPLE
./tools/release.ps1 0.1.0
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidatePattern('^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$')]
    [string] $Version,

    [string] $Remote = 'origin',

    # Runs every check, then stops before tagging or pushing.
    [switch] $DryRun
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$repo = Resolve-Path (Join-Path $PSScriptRoot '..')
Set-Location $repo
$tag = "v$Version"

# Whether $Commit is on $Ref in the Cosmos checkout; git says no with exit code 1, which must not throw.
function Test-CosmosHas([string] $Commit, [string] $Ref) {
    $PSNativeCommandUseErrorActionPreference = $false
    & git -C $cosmos merge-base --is-ancestor $Commit $Ref 2>$null
    return $LASTEXITCODE -eq 0
}

# The Cosmos checkout's commit, refusing uncommitted changes, which the runner could not build.
function Get-CosmosCommit {
    if (git -C $cosmos status --porcelain) { throw "Cosmos at $cosmos has uncommitted changes; commit them to Cosmos main first." }
    return (git -C $cosmos rev-parse HEAD).Trim()
}

if ((git branch --show-current) -ne 'main') { throw 'Release from main.' }
if (git status --porcelain) { throw 'Commit or stash changes first; releases are built from a clean tree.' }
if (git tag --list $tag) { throw "$tag already exists locally." }
git fetch --quiet $Remote main --tags
if (git ls-remote --tags $Remote "refs/tags/$tag") { throw "$tag already exists on $Remote." }
if (git rev-list "HEAD..$Remote/main") { throw "$Remote/main has commits that local main lacks." }

. (Join-Path $repo 'tools/cosmos.ps1')
$cosmos = Resolve-CosmosRoot $repo ''
$cosmosCommit = Get-CosmosCommit
& pwsh -NoLogo -NoProfile -File (Join-Path $repo 'build.ps1') check
if ($LASTEXITCODE -ne 0) { throw 'build.ps1 check failed.' }
# The check built against the checkout as it was then; the tag must name what it checked.
if ((Get-CosmosCommit) -ne $cosmosCommit) { throw "Cosmos at $cosmos moved during the check; run the release again." }

git -C $cosmos fetch --quiet origin main
$cosmosPublished = Test-CosmosHas $cosmosCommit 'origin/main'
if (-not $cosmosPublished -and -not (Test-CosmosHas $cosmosCommit 'main')) {
    throw "Cosmos at $cosmos is at $cosmosCommit, which is not on its main."
}

if ($DryRun) {
    $cosmosNote = if ($cosmosPublished) { '' } else { ' after pushing Cosmos main to its origin' }
    Write-Output ("Dry run complete. A release would tag $tag at $(git rev-parse --short HEAD), built against Cosmos " +
        "$($cosmosCommit.Substring(0, 7)), and push it to $Remote$cosmosNote.")
    return
}

if (-not $cosmosPublished) { git -C $cosmos push origin main }

# .github/workflows/release.yml reads the Cosmos line.
git tag --annotate $tag --message "Clipmos $tag" --message "Cosmos $cosmosCommit"
git push $Remote main
git push $Remote $tag
Write-Output "Pushed $tag. The release workflow builds and publishes it:"
Write-Output 'https://github.com/ChaseHaley/Clipmos/actions/workflows/release.yml'
