# Dombay

Dombay lets you play Windows games from Steam on a Mac. It installs Windows Steam for you and runs it
with Wine, a free program that runs Windows programs on other systems. You use Steam as usual: sign in,
download a game, press Play.

This is an early version. Steam is the only store, and only The Binding of Isaac: Repentance and Pummel
Party have been tried so far.

## What you need

- A Mac with an Apple chip (M1 or newer)
- macOS 15 or later
- At least 4 GB of free space, plus room for your games
- Your own Steam account

## How to install it

Open the Terminal app, paste this line and press Return:

    curl -fsSL https://raw.githubusercontent.com/dombayj/wine-launcher/main/install.sh | bash

It downloads Dombay, checks it, puts it in your Applications folder and opens it. It needs nothing
installed first, and it never asks for your password. If your Mac does not have Rosetta yet, it
explains this and lets you read and accept Apple's licence yourself. Then click Steam.

Read the script first if you like: [install.sh](install.sh).

### Update

Run the same line again. If Dombay is open, quit it first. Your Steam, games and saves stay as they are.

### Uninstall

Delete `Dombay.app` from your Applications folder. This keeps your Steam, games and saves. If you also
delete the folder `~/Library/Application Support/Dombay`, you delete Steam, your games and their saves
that are in it.

### Install by hand instead

1. Go to the Releases page of this repository and download `Dombay.zip`.
2. Open the zip. It contains `Dombay` and a file called "Read me first".
3. Move Dombay to your Applications folder.
4. Open Dombay. macOS will block the first launch, because the app is not registered with Apple. Try to
   open it once, then go to System Settings > Privacy & Security, scroll down and click "Open Anyway".
5. Click Steam.

## What the first setup does

- It downloads Wine (185 MB) from its publisher and checks that the file is the right one.
- If your Mac does not have Rosetta yet, Dombay tells you. Open the Terminal app, paste
  `softwareupdate --install-rosetta`, press Return, then try again. Dombay does not accept Apple's
  licence for you.
- It downloads Windows Steam (about 340 MB). Steam's own installer opens: click through it and keep its
  folder as it is.
- It applies the fixes that Steam needs on a Mac, downloads DXVK (3 MB) for DirectX 11 in Pummel Party,
  then opens Steam. Sign in with your own account.

After that, clicking Steam just opens it. Games are downloaded and started inside Steam's own window.

## Limits you should know about

- Steam is the only store for now.
- Only The Binding of Isaac: Repentance and Pummel Party have been tried, on one Mac. Other games may or
  may not work. Other games that need DirectX 11 will probably not start yet.
- Pummel Party is slow at full resolution. Choose about 1710x1068 or 1280x832 in its video settings. Short
  freezes are normal the first time something new appears. Playing online has not been tested.
- Games with anti-cheat usually do not work, and may be risky for your account. Avoid them.
- Wine is not a sandbox. A Windows program can reach your Mac's files. Only run games you trust.

## Account risk

Dombay replaces one of Steam's own files (steamwebhelper.exe) so that its window is not black. Steam's
agreement does not allow changing its software without Valve's permission. We found no case of a ban for
this, but Valve has not approved it either, so the risk is low but not zero.

Do not buy things or browse in Steam's built-in browser here. Use a normal browser, because the fix turns
off part of its protection.

## Build it yourself

To build from source you need Apple's Command Line Tools (run `xcode-select --install` in the Terminal).

- Build: `swift build`
- Test: `swift test`
- Make the app: `scripts/make-app.sh <path to webhelper.exe>`. This creates `build/Dombay.app`.
- Make the zip for a release: `scripts/make-release.sh <path to webhelper.exe>`. This creates
  `build/Dombay.zip`.

The helper, `webhelper.exe`, is not in the repository. Compile `helper/webhelper.c` with
[llvm-mingw](https://github.com/mstorsjo/llvm-mingw), a free Windows cross-compiler:

    x86_64-w64-mingw32-clang -O2 -municode -mwindows helper/webhelper.c -o webhelper.exe

Without the helper the app opens, but Steam cannot be set up.

## Credits

- [Wine](https://www.winehq.org) is free software under the LGPL. Its source code is at winehq.org.
  Dombay downloads the Wine build made by Gcenx from github.com/Gcenx/macOS_Wine_builds.
- [DXVK](https://github.com/doitsujin/dxvk), under the zlib licence, gives Pummel Party DirectX 11. Dombay
  downloads the Mac version made by Gcenx from github.com/Gcenx/DXVK-macOS.
- Dombay is not connected with Valve, Steam or CodeWeavers. Steam is a trademark of Valve.
