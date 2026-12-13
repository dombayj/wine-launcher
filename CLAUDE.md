# Wine launcher for Mac (working title)

A Mac app for running Windows programs, built on top of Wine, in the spirit of
Whisky and CrossOver. Wine runs the programs; this project is the app around it.

Background, legal notes and open questions: `wine-launcher-notes.md`.

## Status

No app code yet. The Terminal test passed on 2026-12-13: The Binding of Isaac:
Repentance+ is playable through Windows Steam on Wine 11.0. The fixes it needed
are in `wine-launcher-notes.md`. Next step: the Swift app.

## Version 1 scope

- Create, list and delete bottles
- Choose a `.exe` and run it in a bottle
- Install Windows Steam in a bottle and launch Steam games through it
- Show Wine's log when something fails
- Remember installed programs and launch them with a click

Done when clicking The Binding of Isaac: Repentance in the app starts it through
Windows Steam and it is playable. Steam is the only game store for now.
Per-bottle graphics options, winetricks and app recipes come later.

## Planned approach

- Swift and SwiftUI, as a Swift package. Only Apple's Command Line Tools are
  installed, so use `swift build`, not `xcodebuild`, unless Xcode is added.
- Start Wine as a separate process. Do not link to it.
- A bottle is a Wine prefix: one folder per bottle, selected with `WINEPREFIX`.
- Keep bottle and process logic separate from the UI so it can be tested alone.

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
