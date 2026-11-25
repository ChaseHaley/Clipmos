# Where Clipmos finds Cosmos, the framework it builds on. Clipmos builds against whatever that checkout
# holds, so updating Cosmos updates the next Clipmos build. Dot-sourced by build.ps1.

# The Cosmos checkout to build against: $Explicit, then COSMOS_ROOT, then Cosmos beside the folder that
# holds $Repository's main checkout, which every worktree of it shares through the common git directory.
function Resolve-CosmosRoot([string] $Repository, [string] $Explicit) {
    $root = $Explicit
    if (-not $root) { $root = $env:COSMOS_ROOT }
    if (-not $root) {
        $common = & git -C $Repository rev-parse --path-format=absolute --git-common-dir
        if ($LASTEXITCODE -ne 0 -or -not $common) { throw "Cannot find the git directory of $Repository." }
        $root = Join-Path (Split-Path (Split-Path $common.Trim() -Parent) -Parent) 'Cosmos'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $root 'tools/build-common.ps1'))) {
        throw "No Cosmos checkout at $root. Clone https://github.com/ChaseHaley/Cosmos.git there, or pass -Cosmos or set COSMOS_ROOT."
    }
    return (Resolve-Path -LiteralPath $root).Path
}
