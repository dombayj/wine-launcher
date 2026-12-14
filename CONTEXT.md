# Dombay

A Mac app for playing Windows Steam games, using Wine to run them.

## Language

**Bottle**:
A self-contained Windows environment with its own C: drive and settings, holding the programs installed in it.
_Avoid_: Prefix, container, virtual machine

**Main bottle**:
The **Bottle** a **Store** is first installed in, which its games share. Each **Store** has its own. A game that needs settings that would affect the others goes in another **Bottle** with its own copy of the **Store**; games with the same needs share it.
_Avoid_: Default bottle

**Store**:
A Windows program for getting and starting games, such as **Windows Steam**. The app's home screen lists stores, not games.
_Avoid_: Launcher (that could mean this app), client

**Windows Steam**:
The Windows version of the Steam client, installed inside a **Bottle**. It downloads and starts Windows games.
_Avoid_: Steam (on its own, when Mac Steam could be meant)

**Mac Steam**:
The Mac version of the Steam client, installed on the Mac itself. It is separate from any **Bottle** and cannot start Windows games.
