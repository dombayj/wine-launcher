# Notes: a Mac app for playing Windows Steam games, built on Wine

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
- [ ] Show Wine's log when something fails
- [ ] Home screen of game stores; clicking Steam installs it with the fixes the first time, then opens it
- [ ] Install Windows Steam in a bottle and launch Steam games through it

Done when: clicking Steam in our app opens Windows Steam, and The Binding of Isaac: Repentance started from there is playable.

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

- Can a new bottle reuse the Steam sign-in? Idea: sign in once in a starter bottle with Steam and the fixes but no games, then copy it (with Steam closed) for each new bottle. Not tested. Every copy holds a saved login, so bottles must never be shared.

## Decided

- 2026-12-13: Personal use first. If it works for the chosen games, publish it as open source on GitHub.
- 2026-12-13: Target Steam games. First: The Binding of Isaac: Repentance. Then online games without kernel-level anti-cheat, such as Pummel Party and RV There Yet?. Fear & Hunger is also on the list.
- 2026-12-13: Run games through Windows Steam inside a bottle, as CrossOver does. Steam is the only game store for now.
- 2026-12-14 (partly replaced below): The app is for Windows Steam games only. It opens on the games, not on bottles, and does not offer to run other programs.
- 2026-12-14: The app groups games into bottles. Games share the main bottle unless one needs a setting that would affect the others; games with the same needs share a bottle. The app decides from a small built-in list. After version 1, the user can override it with "Move to its own bottle". Version 1 needs only the main bottle, but the code must support several.
- 2026-12-14 (replaced below): Version 1 shows installed games only, read from Steam's own `appmanifest_*.acf` files, plus an "Open Steam" button. Games are installed in Steam's window. Installing from a pasted store link comes later, when a game first needs its own bottle, so the app can pick the bottle before the install.
- 2026-12-14: Version 1 uses the tested Wine 11.0_1 copy from `~/wine-lab`, placed once in the app's own folder; if it is missing, the app says so. Downloading Wine from inside the app comes before publishing. The app stays on one exact Wine version and never updates it automatically.
- 2026-12-14: The existing `~/wine-lab/bottles/steam` is moved into the app as the main bottle, after a fresh backup of the Isaac saves and the user's go-ahead. The app's own Steam setup is tested separately in a temporary bottle without games, which is then deleted.
- 2026-12-14: Windows Steam is shown normally, as in CrossOver. The app makes the games work on macOS; it does not hide or replace Steam. Fixes must be stored in the bottle, so a game works the same when started from Steam's own window.
- 2026-12-14: The home screen shows game stores (Steam; later perhaps Epic Games, Ubisoft and others), not games. The first click installs the store with all the Mac fixes, then opens it normally; the user downloads and starts games there. This replaces the two earlier decisions of the same day to open on the games and to list installed games.
- 2026-12-14: Version 1 supports only Steam and shows no "coming soon" stores. Each store has its own main bottle and its own installer, fixes and way to open. Test Epic Games from the Terminal before adding it.
- 2026-12-14: Unlike CrossOver, a bottle gets no access to the Mac's files: no `Z:`, no other disks, no links to the user's folders. `Z:` may be needed briefly during setup. The app checks this every time it opens a store. Folders the user chooses, such as a games folder on an external disk, come after version 1. This is not a sandbox and the app must not claim it is.
- 2026-12-14: Every time the user opens Steam, the app first checks the black-window fix. If a Steam update replaced the helper, the app keeps Steam's new file as `steamwebhelper_real.exe`, puts a correctly padded helper back and shows "Repairing Steam…". Steam's updates are not blocked. If the fix no longer works, the app says so.
- 2026-12-14: The app always saves Wine's log and keeps the last 10. When it detects a failure (Wine missing, setup failed, fix not applied, Steam closing within seconds) it shows a plain sentence with "Try again" and "Show log". "Show log" is always available, since black windows and freezes cannot be detected reliably. Error lines alone do not mean failure: the working Isaac run logged 18. Logs are never sent anywhere.
- 2026-12-14: "Remove Steam" confirms with the real size and number of games, closes Steam and waits for it to finish, copies the saves (the Windows user folder and Steam's `userdata`) to a backup outside the bottle, then moves the bottle to the Trash. It must never delete files while Steam is running, so Steam Cloud cannot treat them as deleted saves.
- 2026-12-14: Setup works as in CrossOver: the app creates the bottle and downloads Steam's installer from Valve, the user clicks through that installer, then the app applies the Mac fixes and opens Steam to sign in. The app must handle a cancelled installer or a changed install folder: if Steam is not in the expected place, say so, remove the unfinished bottle and offer "Try again".
- 2026-12-14: Retina mode is always on in version 1 (`RetinaMode`=`y`, `LogPixels`=192), as tested with Isaac. It applies to a whole bottle. A switch per bottle, like CrossOver's High Resolution Mode, comes later, when a heavier game needs it.
- 2026-12-14: The app is called Dombay (first named Osman, renamed the same day). Check that the name is free before publishing. It targets Apple Silicon with macOS 15 or later.

## Terminal test progress (2026-12-13)

Everything is in `~/wine-lab`, outside this repo.

- Wine 11.0_1 (Gcenx build, unsigned) runs. 32-bit and 64-bit Windows commands and Notepad work in `bottles/test`.
- Windows Steam works in `bottles/steam`, and Isaac: Repentance+ v1.9.7.20 reaches its file select screen with mods loaded. The user played it and it runs well, apart from occasional short freezes (cause unknown).
- Fix for Steam's black window: a small program (`helper/webhelper.c`) replaces `bin/cef/cef.win64/steamwebhelper.exe` and starts the original, renamed `steamwebhelper_real.exe`, with `--disable-gpu --single-process`. It is padded to the original's size because Steam checks sizes at startup. A Steam update may undo it. Steam's own `-cef-*` options were not enough.
- Fix for Isaac's empty window: Steam's overlay hung the game. Turning it off in Steam still loaded it, so it is blocked with a DLL override: `HKCU\Software\Wine\AppDefaults\isaac-ng.exe\DllOverrides`, `gameoverlayrenderer` = empty.
- Wine links a new bottle's Desktop, Documents, Downloads, Music, Pictures and Videos to the real Mac folders. Replaced with private folders in both bottles; the app must do this for every new bottle. Drive `Z:` (the whole Mac) removed from `bottles/steam` by deleting its `dosdevices/z:` link; this is not a sandbox.
- Retina mode is on in `bottles/steam` for testing: `HKCU\Software\Wine\Mac Driver` `RetinaMode`=`y`, with `HKCU\Control Panel\Desktop` `LogPixels`=192 because windows otherwise shrink to half size.
- Postponed: a separate Standard Mac account as a sandbox. Until then, Wine can reach the Mac's files.

## Agents for the app code

Decided on 2026-12-14. This replaces the same day's decision to postpone agents.
Their instructions are in `.claude/agents/`.

- Manager (Opus 5.5): the main Claude Code chat. Splits up the work, checks results and commits.
- Coder (Sonnet 5.5): writes the logic and its tests.
- Reviewer (Opus 5.5): reports bugs and risks. Never changes project files.
- Wine/Steam tester (Opus 5.5): tests setup and fixes in a temporary bottle. Never changes project files.
- UI designer (Opus 5.5): designs the screens and writes their SwiftUI code.

The reviewer and tester can use the Terminal, so the manager checks git after each of their runs.

The manager asks the user before starting. After that the agents keep going while all
is well. The manager stops and asks about anything vague or risky. If usage runs out,
the agents stop until the user says to continue.

First job: create, list and delete bottles, with tests and no UI.

## Checkpoint (2026-12-14)

- Bottle logic: done and reviewed.
- Running Wine: done, reviewed, and checked with real Wine in temporary bottles. All 136
  tests pass.
- Steam setup, open and close: written in `Sources/DombayCore/Steam`, reviewed twice and
  fixed. Not run with real Steam yet. See "Steam work in progress" below.

Found with real Wine 11.0_1:

- Wine recreates links to mounted disks (`d:`, `d::`) at every start, even after they are
  removed. The app removes them repeatedly while Wine runs, so a program can see a disk
  briefly. `z:` and the links to the Mac's folders do not come back.
- Creating `dosdevices` and the private user folders before `wineboot` stops Wine from
  ever making `z:` or the links to the Mac's folders.
- Without `z:`, starting a program by a Mac path outside the bottle crashes Wine. Copy
  Steam's installer into `drive_c` and start it by its `C:\` path.
- During a Steam session, keep `keepDrivesSecure` running the whole time.
- Crashed Wine processes can get stuck until the Mac is restarted.
- Wine's menu builder writes menu entries and icons to `~/.local/share`, outside the bottle.
  It is switched off in the environment and in each bottle's registry. Files from earlier
  runs are still there; ask the user before removing them.
- Cancelling or timing out a run also ends the program it started. Start Steam without a
  timeout, and never cancel that run.
- `prepare` took 14 to 24 seconds. Its log always shows some errors (menu builder 126,
  RpcSs, services 1053 and 1115); they are harmless.
- Windows exit codes above 255 are not reported correctly.

Decided: bottle names cannot contain `:`. Setting up a bottle that is in use is refused,
and never stops what is running in it.
Logs are limited to 50 MB each, keeping the start and the newest part.

Decided by the user (2026-12-14): quitting the app closes things from the inside out: first
Steam, then the bottle's remaining Wine programs, then Dombay. CrossOver's guide does not say
what quitting CrossOver does to running programs; it has "Quit All Applications" per bottle,
which becomes "Force Quit" if that fails.

Still open:

- Whether `steam.exe -shutdown` closes Steam cleanly under Wine. Valve documents the
  option; no source was found that tests it with Wine.
- If Dombay crashes or is force-quit while Steam runs, nothing removes links to Mac disks or
  limits the log until Dombay is opened again and takes over.
- Deleting a bottle does not check whether it is in use. Stop its programs first.
- Not tested with real Wine: `prepare` failing or being cancelled halfway, and a full disk.

## Steam work in progress (updated 2026-12-15, evening)

Steam setup, open and close passed a second review, and all its findings are fixed. The app
(`Sources/Dombay`, `Sources/DombayUI`) is on the `bottles` branch. All 364 tests pass
(`swift test`, about 90 seconds). Nothing has run against real Steam yet. Keep the Mac awake
during tests: sleep makes them fail or look stuck.

Build the app: compile `helper/webhelper.c` with `x86_64-w64-mingw32-clang -O2 -municode
-mwindows` from `~/wine-lab/tools/llvm-mingw`, then run `scripts/make-app.sh <webhelper.exe>`.
For trying it out, set `DOMBAY_DATA_FOLDER` to a temporary folder that holds
`Wine/Wine Stable.app`. Do not change the helper in the working Steam.

Done on 2026-12-15: progress bar; Wine download and Rosetta check; install.sh; full setups with real
Steam from nothing; Isaac started from the Steam that Dombay set up. After a Force Quit or crash
Steam checks checksums, so Dombay puts Steam's own file back, lets Steam check, and then puts the fix
back (`.dombay-steam-unclean`). Checked with real Steam: 17 seconds.

Version 0.1 was published on 2026-12-15 (public repository, `install.sh`, release v0.1).

First try on another Mac (M3, macOS 26.6.2): setup froze after "update complete, launching Steam",
with `virtual_setup_exception nested exception on signal stack` in Wine's log. Probable cause, not
proven: WineHQ bug 60494 (32-bit programs crash or hang at random under Rosetta), see
https://github.com/Gcenx/macOS_Wine_builds/issues/172. Isaac is 32-bit too and could be affected.
0.1.1 restarts a frozen Steam during setup, up to 3 times. A real setup on the M2 still works (113 s,
no restarts); the freeze itself could not be reproduced there.

Next:

1. WAITING: the user will test 0.1.1 when they are back. It is committed and built
   (`build/Dombay.zip`) but NOT pushed or published; that needs the user's OK. The install command
   gives 0.1 until then.
2. After publishing, try it on the M3. If it fails, get the newest file from Dombay's Logs folder.
3. Undecided: delete an unfinished setup for good instead of moving it to the Trash.
4. Later: a license, the Rosetta timeline, a fix that changes no Steam file, "Remove Steam".

Known gaps: `steam.exe -shutdown` starts Steam if it has just gone; after Steam is killed hard, some
Wine programs can stay without being noticed.

Steam account, checked on 2026-12-15: Dombay has no code that reads or sends passwords or sign-in
data; its only download is Steam's installer from Valve. But Steam's agreement says users may not
modify its software or "tamper with the execution of Steam" without Valve's permission, and our
replaced web helper can be seen as that. No case of a ban for it was found, and no statement from
Valve that allows it either. Look for a fix that changes no Steam file before publishing.
`--single-process` also turns off part of the protection of Steam's built-in browser, so buy and
browse in a normal browser.

The user saw the home page on 2026-12-15 and likes it.

Known gap: after a failed first update the message mentions Force Quit, but the screen offers
it only while quitting.

The real Steam test must check: `steam.exe -shutdown`; `tasklist` with Steam running, closed
and restarting; that a repeated `-shutdown` is harmless; how long the first update takes and which files change; drive links during
all of it; cancelling at each step; and the registry settings afterwards.

Chosen by the manager, told to the user, who can still change them: a program still running
when Dombay quits is named and offered Keep Waiting or Force Quit; if Steam updates itself
while open, Dombay asks the user to restart it; an existing "Steam" bottle that Dombay did
not leave unfinished is never replaced.

Real `wine tasklist /fo csv /nh` prints `"start.exe","32","Console","1","0 K"`, and its own
`tasklist.exe` line is always there.

## DirectX 11 for Pummel Party (2026-12-16)

On branch `pummel-party-directx11`, not published. Reviewed twice; 395 tests pass; checked with real Wine
and Steam, including a bottle set up by 0.1.1. Still to do: the user plays Pummel Party from Dombay itself.

- Cause: Wine 11.0's own Direct3D 11 stops at feature level 9_3 here, so Unity games end with
  "InitializeEngineGraphics failed".
- DXMT 0.80 and 0.81 do not work with Gcenx's Wine 11.0_1 or 11.23: they need parts of `winemac.so` that
  these builds hide. They would need our own patched Wine. Plan B.
- Fix: DXVK-macOS 1.10.3 (`d3d11.dll`, `d3d10core.dll`; Wine's `dxgi.dll` stays), native for
  `PummelParty.exe` only and `builtin` for everything else. The real game runs with it in a copy of the
  Steam bottle, `~/wine-lab/bottles/pummel-test` (open it with `~/wine-lab/pummel-test.sh`; it holds a saved
  Steam sign-in). Dombay does this each time it opens Steam, not during setup. The download stops after
  20 seconds and a failure never stops Steam. More games: one line in `DirectX11Setup.games`.
- Known limit: this DXVK silently ignores geometry shaders. 32-bit DirectX 11 was unreliable in tests.
- Speed: about 10 fps at 2940x1912 on the M2, much faster at 1710x1068 or 1280x832. `RetinaMode` applies to
  the whole bottle; Wine does not read it per program.
- Short freezes: probably new shaders being prepared, about 0.25 s each in a test, the first time only.
  DXVK's async option removed them in the test. Decided by the user: async stays off, because DXVK's makers
  warn of bans. The many swap chain rebuilds in the log happen while the game is in the background and are
  harmless.

Before publishing: raise the version (still 0.1.1); fix cancelled downloads leaving
`CFNetworkDownload_*.tmp` in the Mac's temporary folder (the Wine download in 0.1 too); fix the log saying
"Wine could not be downloaded" when DXVK's site returns an error.

Seen, not new: closing Steam about 8 seconds after a new bottle's first open can take 21 seconds and
force the remaining programs to stop.
