# Dombay: a Wine launcher for Mac

A Mac app for playing Windows Steam games, built on top of Wine, in the spirit of
Whisky and CrossOver. Wine runs the games; this project is the app around it.

Background, legal notes and open questions: `wine-launcher-notes.md`.

## Status

The Swift package `DombayCore` has the bottle logic and the code that runs Wine, with
tests; there is no app to open yet. The Terminal test passed on 2026-12-13: The Binding of Isaac:
Repentance+ is playable through Windows Steam on Wine 11.0. The fixes it needed
are in `wine-launcher-notes.md`. Next step: see "Checkpoint" in
the notes.

## Version 1 scope

- Create, list and delete bottles (version 1 itself needs only Steam's main bottle)
- Home screen of game stores. Clicking Steam the first time installs Windows Steam
  with all the Mac fixes, then opens it; after that it just opens it
- Show Wine's log when something fails

Done when clicking Steam in the app opens Windows Steam, and The Binding of Isaac:
Repentance started from there is playable. Steam is the only game store for now.
Each store gets its own main bottle and its own separate piece of code, so more
stores can be added later.
The app opens on the stores, not on bottles. Games are downloaded and started
inside the store's own window. Running other programs is out of scope.
Show Windows Steam normally; do not hide or replace it. Keep fixes in the bottle, so
games also work when started from Steam's own window.
Per-bottle graphics options, winetricks, app recipes and moving a game to its own
bottle come later.

## Planned approach

- Swift and SwiftUI, as a Swift package. Only Apple's Command Line Tools are
  installed, so use `swift build`, not `xcodebuild`, unless Xcode is added.
- Start Wine as a separate process. Do not link to it.
- App data goes in `~/Library/Application Support/Dombay/`: bottles, Wine, logs and
  save backups.
- Target Apple Silicon with macOS 15 or later.
- Build order: bottles with tests, running Wine, Steam setup and fixes, home screen.
- A bottle is a Wine prefix: one folder per bottle, selected with `WINEPREFIX`.
- Keep bottle and process logic separate from the UI so it can be tested alone.

## Commands

- Build: `swift build`
- Test: `swift test` (Swift Testing; works with only the Command Line Tools)

## Development Mac (checked 2026-12-13)

- Apple M2, macOS 15.4.1, Swift 6.1.2, Rosetta 2 present
- Homebrew and `gh` installed; Wine and Xcode not installed

## Rules

- Always set `WINEPREFIX` explicitly; never fall back to the default `~/.wine`.
- Before deleting a bottle, check that its path is inside the app's bottles
  folder, and ask the user to confirm.
- Pass program paths as process arguments, never through a shell string.
- Wine is not a sandbox: a Windows program can reach the user's Mac files.
  Test only with programs from trusted sources.
- Do not commit Wine builds, bottles or Windows programs.

## Legal

- Wine is LGPL: distributing it means including its license and providing the
  source, with any changes.
- Use our own name, icon, design and code. Check Whisky's license before reusing
  any of its code.
- Do not bundle Apple's D3DMetal until its license terms have been read.
- Do not copy CrossOver's closed parts or bypass its trial or licensing.

## Still to verify

- Best maintained Wine build for Mac
- Apple's Rosetta 2 timeline, since Intel Wine builds depend on it
