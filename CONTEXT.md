# Wine launcher

A Mac app for playing Windows Steam games, using Wine to run them.

## Language

**Bottle**:
A self-contained Windows environment with its own C: drive and settings, holding the programs installed in it.
_Avoid_: Prefix, container, virtual machine

**Windows Steam**:
The Windows version of the Steam client, installed inside a **Bottle**. It downloads and starts Windows games.
_Avoid_: Steam (on its own, when Mac Steam could be meant)

**Mac Steam**:
The Mac version of the Steam client, installed on the Mac itself. It is separate from any **Bottle** and cannot start Windows games.
