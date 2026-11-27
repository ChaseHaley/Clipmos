<#
.SYNOPSIS
Installs the pinned Odin that builds Clipmos releases.

.DESCRIPTION
Downloads the archive, refuses it unless its SHA-256 matches the pin below, and extracts it under
-Destination. Writes the directory holding odin.exe; with -GitHubPath it also puts it on the PATH of the
GitHub Actions steps that follow. MSVC and the Windows SDK come from the machine.

.EXAMPLE
./tools/toolchain.ps1 -Destination build/toolchain
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $Destination,

    [switch] $GitHubPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Odin dev-2026-09 is commit a2fb372, the nightly Clipmos and Cosmos are developed against.
$url = 'https://github.com/odin-lang/Odin/releases/download/dev-2026-09/odin-windows-amd64-dev-2026-09.zip'
$sha256 = '8ed8abd95b82e0af1eb7e86cb75f380fd8bde104947721817b35929f5fc19388'

New-Item -ItemType Directory -Force $Destination | Out-Null
$archive = Join-Path $Destination (Split-Path $url -Leaf)
Write-Host "Downloading $url"
Invoke-WebRequest $url -OutFile $archive
$actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actual -ne $sha256) { throw "$archive has SHA-256 $actual; tools/toolchain.ps1 pins $sha256." }
$root = Join-Path $Destination 'odin'
Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
Expand-Archive -LiteralPath $archive -DestinationPath $root
$exe = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter 'odin.exe')
if ($exe.Count -ne 1) { throw "Expected one odin.exe in $archive." }
$directory = $exe[0].DirectoryName
if ($GitHubPath) { Add-Content -LiteralPath $env:GITHUB_PATH -Value $directory }
Write-Output $directory
