# Clipmos

Clipmos is a game clipper and montage editor for Windows. It records your games through
[OBS Studio](https://obsproject.com) into a rolling buffer, marks rounds, kills and other moments from
Counter-Strike 2's game state, saves clips around them and cuts clips into montages.

## Install

In PowerShell, to install or upgrade:

```powershell
irm https://github.com/ChaseHaley/Clipmos/releases/latest/download/install.ps1 | iex
```

Each release's `install.ps1` downloads that release's zip and refuses it unless its SHA256 matches.
To install from the zip instead, download `Clipmos-<version>-windows-x64.zip` from
[Releases](https://github.com/ChaseHaley/Clipmos/releases), extract it and double-click
`Install Clipmos.cmd` in the Clipmos folder.

The installer is per user: it copies Clipmos to `%LOCALAPPDATA%\Programs\Clipmos` and creates a Start
menu shortcut. Settings and logs live in `%LOCALAPPDATA%\Clipmos`, recordings in `Videos\Clipmos`.

On first start, Clipmos's setup checklist finds OBS, or links to its download, and sets it up to
record for Clipmos.

## Update

An installed Clipmos updates itself: click Clipmos at the top left and choose Update. It installs the
latest release while Clipmos keeps running, then offers to restart into it. Running the install line
again also updates; Clipmos keeps running the previous version until it restarts.

## Uninstall

Quit Clipmos and run:

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\Clipmos\uninstall.ps1"
```

It removes the installed files, the Start menu shortcut and Start Clipmos with Windows, and keeps your
settings and recordings.

## License

Clipmos's own code is under the [MIT License](LICENSE). Release packages also include mpv and FFmpeg,
which are licensed under the GPL, so a release package as a whole is distributed under the GPL version 3;
see [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt).

## Building and releasing

Clipmos is written in [Odin](https://odin-lang.org) on [Cosmos](https://github.com/ChaseHaley/Cosmos),
which it expects checked out beside this repository. With Odin `dev-2026-09` and the MSVC C++ tools
installed, `./build.ps1 build` builds `build/clipmos.exe` and `./build.ps1 package` the release zip.

`./tools/release.ps1 <version>` tags a clean `main` and pushes it; the Release workflow then builds the
package on GitHub and publishes it with its `install.ps1`.
