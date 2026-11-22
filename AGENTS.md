# Clipmos agent entry point

Clipmos is the owner's native Windows game clipper and montage editor, written in Odin
on Cosmos, his framework for a family of native Windows apps. `tools/cosmos.json` pins
the Cosmos commit; builds use the sibling `../Cosmos` checkout, or the folder named by
`COSMOS_ROOT` or `build.ps1 -Cosmos`.

Project knowledge and work tracking live in the Obsidian vault, not this repository.

Vault root: `C:\Users\chale\Obsidian Vaults\Main\Main`

Before project work, read these files from the vault:

- `Clipmos/Clipmos.md`: project home and current position.
- `AIODev/System/Organization.md`: note types, statuses, linking, and maintenance.
- `AIODev/System/Idea capture.md`: when to start owner requests and how to track them.
- `AIODev/Engineering Standards.md`: follow its links to applicable engineering rules.

Clipmos work is tracked as AIODev work items in the shared `WORK-NNN` sequence until
the owner gives Clipmos its own. Follow `AIODev/System/Idea capture.md#Purpose` for
owner requests.

`src` is the app's `package main`, imported as the `clipmos` collection. Tests live in
`tests/<name>`; packages whose name ends in `_headless` run on Cosmos's headless
platform. Developer tools live in `tools`. Use `./build.ps1 check`, `build`, `run` and
`test`.

`reference` holds the retired Tauri prototype. Use it for features, protocols, edge
cases and layout only. The look and feel comes from Cosmos `ui` and the family themes,
never from the prototype's CSS or icons. The folder is deleted once the port is done;
the `tauri-reference` tag keeps it.

The product is always called Clipmos: its data lives under `%LOCALAPPDATA%\Clipmos`,
recordings under `%USERPROFILE%\Videos\Clipmos\buffer`, and the CS2 config is
`gamestate_integration_clipmos.cfg`.

Testing follows `C:\Users\chale\.agents\testing.md`: test headless first, and ask the
owner before using his desktop.

The vault is a Git repository. Follow AIODev/System/Organization.md#Version control:
read a note before changing it, never reuse an existing ID or filename, leave others'
uncommitted changes alone, and commit your note changes in the vault before ending
the turn.

Commit completed, validated work with Conventional Commits. Never push.
