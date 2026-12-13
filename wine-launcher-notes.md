# Notes: a Mac app for running Windows programs, built on Wine

Started 2026-12-13. Written from general knowledge; items under "Check first" have not been verified yet.

## The idea

Make our own Mac launcher on top of Wine, as Whisky and CrossOver did.
Wine does the hard part (running Windows programs). We build the friendly app around it.

Not the plan: copying or cracking CrossOver, or rewriting Wine.

## How the pieces fit

1. **Our app**: the windows and buttons the user sees (Swift and SwiftUI).
2. **Wine**: translates Windows system calls for macOS.
3. **Graphics translation**: turns DirectX into Apple's Metal.
   - DXMT: DirectX 11 to Metal
   - DXVK + MoltenVK: DirectX to Vulkan to Metal
   - D3DMetal: Apple's own, includes DirectX 12, proprietary
4. **Rosetta 2**: runs Intel (x86) code on Apple Silicon Macs.

A **bottle** is just a folder holding a fake Windows C: drive and settings.
Wine calls it a "prefix" and finds it through the `WINEPREFIX` setting.

## Version 1: keep it small

- [ ] Create, list and delete bottles
- [ ] Choose a `.exe` and run it in a bottle
- [ ] Show Wine's log when something fails
- [ ] Remember installed programs and launch them with a click
- [ ] Install Windows Steam in a bottle and launch Steam games through it

Done when: clicking The Binding of Isaac: Repentance in our app starts it through Windows Steam and it is playable.

## Later

- Per-bottle settings: Windows version, graphics option
- One-click install of common extras (fonts, Visual C++ runtimes) with winetricks
- Automatic setup recipes for specific apps
- Downloading and updating Wine from inside the app

## Suggested order

1. Run one small `.exe` with Wine from the Terminal, then Windows Steam and Isaac, with no app of ours.
2. Make a basic app that runs that same command.
3. Add bottles.
4. Add logs and error messages.
5. Try one simple game, then add graphics options.

## Hard parts

- Each game can fail for its own reason; compatibility takes endless testing.
- Kernel-level anti-cheat generally will not work.
- macOS updates can break things.
- Maintenance is the real cost. Whisky is no longer maintained.

## Legal

- Wine is LGPL: if we distribute it, include the license and provide the source, including our changes.
- Use our own name, icon, design and code.
- Whisky's code is open source, but follow its license before reusing any of it.
- Do not bundle D3DMetal until Apple's terms have been read.
- Do not bypass CrossOver's trial or licensing.

## Check first

- [ ] Which Wine build for Mac is best maintained now
- [ ] Apple's plans for Rosetta 2, since Intel-based Wine builds depend on it
- [ ] Current license terms for D3DMetal and Whisky
- [ ] Whether Sikarugir already does what we want

## Open questions

- Retina mode: should it be on or off for games, and is it set per bottle or per game?
- Which Mac and macOS version are we building for?

## Decided

- 2026-12-13: Personal use first. If it works for the chosen games, publish it as open source on GitHub.
- 2026-12-13: Target Steam games. First: The Binding of Isaac: Repentance. Then online games without kernel-level anti-cheat, such as Pummel Party and RV There Yet?. Fear & Hunger is also on the list.
- 2026-12-13: Run games through Windows Steam inside a bottle, as CrossOver does. Steam is the only game store for now.

## Terminal test progress (2026-12-13)

Everything is in `~/wine-lab`, outside this repo.

- Wine 11.0_1 (Gcenx build, unsigned) runs. 32-bit and 64-bit Windows commands and Notepad work in `bottles/test`.
- Windows Steam works in `bottles/steam`, and Isaac: Repentance+ v1.9.7.20 reaches its file select screen with mods loaded. The user played it and it runs well, apart from occasional short freezes (cause unknown).
- Fix for Steam's black window: a small program (`helper/webhelper.c`) replaces `bin/cef/cef.win64/steamwebhelper.exe` and starts the original, renamed `steamwebhelper_real.exe`, with `--disable-gpu --single-process`. It is padded to the original's size because Steam checks sizes at startup. A Steam update may undo it. Steam's own `-cef-*` options were not enough.
- Fix for Isaac's empty window: Steam's overlay hung the game. Turning it off in Steam still loaded it, so it is blocked with a DLL override: `HKCU\Software\Wine\AppDefaults\isaac-ng.exe\DllOverrides`, `gameoverlayrenderer` = empty.
- Wine links a new bottle's Desktop, Documents, Downloads, Music, Pictures and Videos to the real Mac folders. Replaced with private folders in both bottles; the app must do this for every new bottle. Drive `Z:` (the whole Mac) removed from `bottles/steam` by deleting its `dosdevices/z:` link; this is not a sandbox.
- Retina mode is on in `bottles/steam` for testing: `HKCU\Software\Wine\Mac Driver` `RetinaMode`=`y`, with `HKCU\Control Panel\Desktop` `LogPixels`=192 because windows otherwise shrink to half size.
- Postponed: a separate Standard Mac account as a sandbox. Until then, Wine can reach the Mac's files.

## Next: agents for the app code

Not set up yet. Plan, before building bottles in Swift:

- Manager: the main Claude Code chat. Splits up the work and makes the final check.
- Coder: an agent in `.claude/agents/` that writes the code and tests.
- Reviewer: an agent in `.claude/agents/` with no file-editing tools. Reports bugs and risks to the manager.
- First job: create, list and delete bottles, with tests and no UI.
