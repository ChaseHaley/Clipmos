# Removes what install.ps1 added for the current user: the program files install.ps1 lists in its
# files.txt receipt and the Start menu shortcut, and the Start with Windows value Clipmos's settings write.
# Settings and app data (%LOCALAPPDATA%\Clipmos) and recordings (%USERPROFILE%\Videos\Clipmos) are kept.
# Run it with:
#   powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\Clipmos\uninstall.ps1"
[CmdletBinding()]
param(
    [string] $Destination = (Join-Path $env:LOCALAPPDATA 'Programs\Clipmos'),
    [string] $ShortcutPath = (Join-Path ([Environment]::GetFolderPath('Programs')) 'Clipmos.lnk'),
    [string] $RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
)

& {
    $ErrorActionPreference = 'Stop'
    $installed = Join-Path $Destination 'clipmos.exe'
    $receipt = Join-Path $Destination 'files.txt'
    if (-not (Test-Path -LiteralPath $receipt -PathType Leaf)) {
        throw "No Clipmos install receipt at $receipt, so nothing was removed."
    }
    $running = @(Get-Process -Name clipmos -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $installed })
    if ($running.Count -gt 0) {
        throw 'Clipmos is running. Quit it, then uninstall again.'
    }

    # Only the files the receipt names, never the whole folder, so anything else kept there survives, and the
    # previous versions install.ps1 moved aside under .replaced while they ran.
    $names = @(Get-Content -LiteralPath $receipt | Where-Object { $_ -ne '' })
    foreach ($name in $names + 'files.txt') {
        Remove-Item -LiteralPath (Join-Path $Destination $name) -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath (Join-Path $Destination '.replaced') -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($directory in @($names | ForEach-Object { Split-Path $_ } | Where-Object { $_ } | Sort-Object -Unique -Descending) + '') {
        $path = Join-Path $Destination $directory
        if ((Test-Path -LiteralPath $path) -and -not (Get-ChildItem -LiteralPath $path -Force)) {
            Remove-Item -LiteralPath $path
        }
    }

    # The shortcut is install.ps1's own; one pointing anywhere else is left alone.
    if ($ShortcutPath -and (Test-Path -LiteralPath $ShortcutPath)) {
        $target = (New-Object -ComObject WScript.Shell).CreateShortcut($ShortcutPath).TargetPath
        if ($target -eq $installed) { Remove-Item -LiteralPath $ShortcutPath }
    }

    # Start with Windows is removed only when it starts this install; another Clipmos's value is left alone.
    $command = (Get-ItemProperty -LiteralPath $RunKey -Name Clipmos -ErrorAction SilentlyContinue).Clipmos
    if ($command) {
        $command = $command.Trim()
        $program = if ($command.StartsWith('"')) { $command.Substring(1).Split('"')[0] } else { $command.Split(' ')[0] }
        if ($program -eq $installed) { Remove-ItemProperty -LiteralPath $RunKey -Name Clipmos }
    }

    $left = @(if (Test-Path -LiteralPath $Destination) { Get-ChildItem -LiteralPath $Destination -Recurse -File })
    Write-Output "Removed Clipmos from $Destination."
    if ($left.Count -gt 0) { Write-Output "Kept $($left.Count) files there that the install did not list." }
    Write-Output "Kept your data in $(Join-Path $env:LOCALAPPDATA 'Clipmos')"
    Write-Output "and recordings in $(Join-Path ([Environment]::GetFolderPath('MyVideos')) 'Clipmos'); delete them to remove everything."
}
