# How the kit is built

Git holds only sources and recipes. `./install.sh` builds the Linux side, and `guest/Setup.cmd` builds the
Windows side inside the WinBoat VM. A prebuilt kit (`./install.sh bundle`) packs those builds for people who
would rather trust you than build.

## Linux side (`install.sh`)

| Piece | Recipe | Result |
|---|---|---|
| Host image | `docker build -f host/Dockerfile host/` | `winboat-helios-host:<id>`. `<id>` is a hash of `host/Dockerfile` and `host/patches/*`, so any change to them builds a new image. |
| Looking Glass viewer | `docker build -f host/looking-glass-client.Dockerfile --build-arg LG_REF=… host/`, then `/out` is copied out of the image | `~/.local/share/winboat-helios/looking-glass/` (its `VERSION` holds the commit) |
| PyYAML | Only if `python3` has no `yaml` module: PyYAML's pure-Python `lib/yaml` at `PYYAML_REF` | `~/.local/share/winboat-helios/pylib/` |

`host/Dockerfile` starts from WinBoat's `ghcr.io/winboat-org/helios-windows:6.03.8` and rebuilds
venus-protocol, virglrenderer and qemu-helios at the revisions the Helios guest drivers are built against
(the `ARG`s at its top). It adds the patches in `host/patches/`, SPICE (Looking Glass input and audio)
and process render workers.

## Windows side (`guest/Setup.ps1`, `guest/Build.ps1`)

`Setup.ps1` first downloads `ci/windows/local/Install-LocalToolchain.ps1` from Helios at `HELIOS_REF` and
runs it. That script installs Git, PowerShell 7, Python + meson, LLVM, VS 2022 Build Tools, the Windows SDK
and WDK (26100), the Vulkan SDK, Rust (pinned nightly) and cargo-make, at the versions winboat-devenv locks.
Then `Build.ps1` runs in PowerShell 7:

1. Helios at `HELIOS_REF`. Its `Get-PinnedSources.ps1` fetches DXVK, vkd3d-proton, Mesa, venus-protocol and
   winboat-devenv at their pins.
2. `guest/patches/helios-umd.diff` and `dxvk-helios.diff` are applied.
3. Helios `Build-Driver.ps1`: kernel driver, D3D11/D3D12 user-mode drivers with DXVK/vkd3d-proton
   built in (x64 + x86), test-signed with a certificate made for this build.
4. Helios `Build-Mesa.ps1`: the Venus Vulkan driver and Zink OpenGL (x64 + x86).
5. The payload is assembled the way Helios' `New-LocalBundle.ps1` does it. winboat-devenv's installer is
   built with cargo and packs the payload into `HeliosSetup.exe`.
6. Looking Glass at `LOOKINGGLASS_REF`: `idd/LGIdd.sln` with MSBuild + WDK (display driver, helper service,
   `LGIddInstall.exe`), test-signed by the WDK.
7. The IVSHMEM driver: Red Hat's signed build, from the package Looking Glass' own CI uses. It is checked
   against the hashes in `pins.txt`.
8. flipshim with `cl.exe`, x64 and x86.

Everything lives under `C:\hb` (downloads, sources, build trees), so a re-run reuses what is there.
The result goes to `C:\hb\build-out`, then to the kit's `prebuilt\` folder. It's also saved to the
Linux side (`~/.local/share/winboat-helios/guest-built`) together with a `BUILD_ID`: a hash of `pins.txt`,
`guest/Build.ps1`, `guest/patches/*` and the flipshim source. `install.sh` reuses a saved build only while
that hash matches.

To build without installing (for example to make a prebuilt kit), run in Windows, as administrator:

```
powershell -ExecutionPolicy Bypass -File \\host.lan\Data\winboat-helios-guest\Setup.ps1 -BuildOnly
```

OpenCL: `Build.ps1 -ClvkDll <path>` adds a CLVK build (for example the clvk-helios CI artifact). Without it,
the kit has no OpenCL driver.

## Prebuilt kits

After a full install on your computer:

```
./install.sh bundle            # or: ./install.sh bundle /some/folder
```

This writes `dist/winboat-helios-kit-<git describe>/` and a `.tar` of it (about 450 MB):

| Path | What |
|---|---|
| (everything in git) | the kit itself, at your checkout's current state |
| `host/prebuilt/winboat-helios-host-<id>.tar.zst` (+ `.sha256`) | the host image (`docker save`) |
| `host/prebuilt/looking-glass/` | the viewer |
| `guest/prebuilt/` | `HeliosSetup.exe`, `LookingGlass/`, `flipshim/`, `BUILD_ID` |
| `tools/pylib/` | PyYAML, so the kit works offline |

Its `install.sh` loads the image instead of building it, copies the viewer, and Windows skips the build.
The builds have to match the checkout: `bundle` refuses if the image, viewer or Windows build is for
different pins.

## Updating a pin

Change `pins.txt` (or an `ARG` in `host/Dockerfile`), commit, and run `./install.sh` again. The host image tag
and the Windows `BUILD_ID` change with it, so both get rebuilt. Re-run `Setup.cmd` in Windows to build
and install the new drivers.
