flipshim: makes older DirectX 11 games present frames the modern way (flip model).

On this VM, old-style (DISCARD/blt) presents are copied by the CPU one frame at a time,
which can halve the frame rate. Copy x64\dxgi.dll (64-bit games) or x86\dxgi.dll
(32-bit games) next to the game's .exe. It logs to %TEMP%\flipshim.log.

Undo: delete the dxgi.dll, or create an empty file named flipshim.off next to it.
Do not use it with games that have anti-cheat.
