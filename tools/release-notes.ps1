<#
.SYNOPSIS
Writes the GitHub release notes for a tagged Clipmos package.

.DESCRIPTION
Lists the feat, fix and perf Conventional Commit subjects since the previous tag, then install steps
and the archive's SHA-256 from its .sha256 file. The release workflow runs it after packaging.

.EXAMPLE
./tools/release-notes.ps1 v0.1.0 dist/Clipmos-v0.1.0-windows-x64.zip build/release-notes.md
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [string] $Tag,

    [Parameter(Mandatory, Position = 1)]
    [string] $Archive,

    [Parameter(Mandatory, Position = 2)]
    [string] $Path
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$hash = (Get-Content -LiteralPath "$Archive.sha256" -Raw).Split(' ')[0]
# Release tags only: tauri-reference marks the retired prototype, not a release.
$previous = try { git describe --tags --abbrev=0 --match 'v[0-9]*' "$Tag^" 2>$null } catch { $null }

$sections = [ordered] @{ 'Features' = '^feat(\(.+\))?!?: '; 'Fixes' = '^fix(\(.+\))?!?: '; 'Performance' = '^perf(\(.+\))?!?: ' }
$notes = [System.Collections.Generic.List[string]]::new()
# The first release would list every commit there has been, which says nothing to someone installing it.
if ($previous) {
    $subjects = @(git log "$previous..$Tag" --no-merges --format='%s')
    foreach ($section in $sections.GetEnumerator()) {
        $lines = @($subjects | Where-Object { $_ -match $section.Value } | ForEach-Object { "- $($_ -replace $section.Value, '')" })
        if ($lines.Count -eq 0) { continue }
        $notes.Add("## $($section.Key)")
        $notes.Add('')
        $notes.AddRange([string[]] $lines)
        $notes.Add('')
    }
}
$notes.AddRange([string[]] @(
    '## Install',
    '',
    'In PowerShell, to install or upgrade:',
    '',
    '```powershell',
    'irm https://github.com/ChaseHaley/Clipmos/releases/latest/download/install.ps1 | iex',
    '```',
    '',
    "Or download ``$(Split-Path $Archive -Leaf)``, extract it, and double-click ``Install Clipmos.cmd``",
    'in the Clipmos folder. Either way it installs per user to `%LOCALAPPDATA%\Programs\Clipmos` and creates a',
    'Start menu shortcut. To uninstall, quit Clipmos and run',
    '`powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\Clipmos\uninstall.ps1"`.',
    '',
    'An installed Clipmos also updates itself: click Clipmos at the top left and choose Update.',
    '',
    "SHA256: ``$hash``"
))
[IO.File]::WriteAllLines($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path), $notes)
