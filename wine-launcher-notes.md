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

Done when: a simple Windows program installs, opens, and reopens from our app.

## Later

- Per-bottle settings: Windows version, graphics option
- One-click install of common extras (fonts, Visual C++ runtimes) with winetricks
- Steam support
- Automatic setup recipes for specific apps
- Downloading and updating Wine from inside the app

## Suggested order

1. Run one small `.exe` with Wine from the Terminal, with no app of ours.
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

- Which Windows app or game do we test first?
- Is this for personal use, or to share or sell?
- Which Mac and macOS version are we building for?
