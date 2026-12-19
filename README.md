# WinBoat GPU kit (Helios + Looking Glass)

This adds GPU acceleration to a normal [WinBoat](https://www.winboat.app) install. Windows uses your real
graphics card for Direct3D 11/12, OpenGL and Vulkan. You also get a smooth full Windows desktop in a window
on Linux (Looking Glass). WinBoat keeps working as before: it still manages the VM, and its app windows still work.

Everything is built from source on your own computer: the Linux parts in Docker, the Windows drivers inside
the WinBoat VM. Nothing prebuilt is downloaded except the build tools themselves, the WinBoat base image
and Red Hat's signed IVSHMEM driver.

It has been used day to day on an NVIDIA RTX 4070, and tested on Intel Arrow Lake integrated graphics and an
AMD Radeon RX 6700 XT.

## What you need

- WinBoat installed with the **Docker** runtime (not Podman). Its Windows installation must have finished, and
  Windows must have started at least once.
- A GPU on the Linux host:
  - **AMD**: Radeon RX Vega, RX 5000 series or newer, on the normal `amdgpu` driver. Nothing extra to install.
    Older cards are untested.
  - **Intel**: Arc, or integrated graphics from Skylake (6th gen) onward. Integrated graphics works, but it's slow
    for games.
  - **NVIDIA**: the proprietary driver plus the
    [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
    set up for Docker. nouveau isn't supported.
- `git` and `python3`. Most distros have them; otherwise install them with your package manager.
- Linux 6.12 or newer is recommended. Older kernels work but keep a source of short (20–40 ms) stutters.
- Disk space:
  - **Linux:** about 10 GB for the builds and the host image.
  - **Windows VM:** about 35 GB free on C: for the build tools and build trees.
- Time: the first install takes 1–2 hours, most of it the Windows build. You don't need to watch it.

## Install

1. Get the kit and run the installer:

   ```
   git clone https://github.com/Coletronix/winboat-helios-kit.git
   cd winboat-helios-kit
   ./install.sh
   ```

   It shows the GPU it found and how much video memory Windows gets, and asks for a Windows resolution.
   Your Looking Glass window scales this, so pick your monitor's resolution or something smaller.
   It then asks for your password once (sudo). That sets up a small shared-memory file for Looking Glass
   at every boot.

   Then it builds the host image (QEMU and virglrenderer with this kit's fixes; 20–40 minutes) and the
   Looking Glass viewer (a few minutes), and restarts WinBoat's container. Windows shuts down cleanly first.

2. When the terminal says **"Now the Windows part"**, it waits for Windows to start and opens a
   **WinBoat Helios setup** window from Windows (over Remote Desktop, the way WinBoat opens Windows apps;
   this needs FreeRDP 3, which WinBoat uses too).

   If that window doesn't appear, the terminal says so. Then open the Windows desktop from WinBoat, press
   **Win+R**, paste the path the terminal printed and press Enter:

   ```
   \\host.lan\Data\winboat-helios-guest\Setup.cmd
   ```

   Click **Yes** if Windows asks for permission (and **Run** if it asks about a file from the network).

   The window installs the build tools (Visual Studio Build Tools, Windows SDK and WDK, LLVM, Rust,
   Python, Git, the Vulkan SDK) and builds the Helios GPU driver, Mesa and the Looking Glass display driver.
   This takes about an hour, depending on your CPU and connection. Leave the window open.

   When the build is done, Windows restarts **twice by itself** and installs the GPU driver and the
   Looking Glass display (about 10 minutes). You don't need to do anything else in Windows.

3. Leave the Linux terminal open. It notices when Windows is done, restarts the container one last time,
   and offers to start Looking Glass. If you closed it, run `./install.sh finish`.

Start Looking Glass any time with `winboat-lg`, or **WinBoat (Looking Glass)** in your app menu.

The Windows build is saved on Linux in `~/.local/share/winboat-helios/guest-built`. If you install again with
the same version of the kit, it is reused instead of rebuilt.

## Prebuilt kits

`./install.sh bundle` packs a finished install into a prebuilt kit: the host image, the viewer and the
Windows build, plus the kit itself. On another computer, unpack it and run its `./install.sh`; nothing is
built then, and the Windows part takes about 10 minutes. See [BUILDING.md](BUILDING.md).

**Only install a prebuilt kit from someone you trust.** It contains a kernel driver that is signed only
with the builder's own test certificate, and Windows' test-signing mode gets turned on to load it.

## Using it

- **Scroll Lock** captures and releases the keyboard and mouse in the Looking Glass window. Hold it and press F1
  to see the other shortcuts. To use a different key, add `escapeKey=<key>` under `[input]` in
  `~/.config/looking-glass/client.ini` (`looking-glass-client -m help` lists the key names).
- **Looking Glass and WinBoat's app windows don't mix.** WinBoat apps and the WinBoat desktop use Remote Desktop,
  which takes over the Windows session, so Looking Glass shows a frozen or black picture. (Windows signs in
  automatically for Looking Glass; the kit adds a task that hands that session over when a Remote Desktop
  connection comes in, so WinBoat apps still open; right after Windows starts, an app may need a second try.) When you're done with WinBoat apps, double-click
  **Return to Looking Glass** on the Windows desktop (or restart Windows).
- **Games: turn on VSync or cap the frame rate (60 fps works well).** An uncapped game keeps the GPU fully busy.
  Windows' own desktop then stutters, and so does Looking Glass.
- **Older DirectX 11 games** (Unreal Engine 3 era, for example) present frames in an old way that's slow on this
  setup. Copying `dxgi.dll` from `C:\ProgramData\WinBoatHelios\kit\prebuilt\flipshim\x64` (or `x86` for 32-bit
  games) next to the game's `.exe` often makes them much faster. It logs to `%TEMP%\flipshim.log`; delete the
  dll to undo. **Don't use it with online games that have anti-cheat.** Those usually refuse to run in a VM anyway.
- Edge and Chrome use the GPU for WebGL. WebGPU falls back to software.
- **Intel graphics: Direct3D 12 doesn't work yet.** Windows refuses the device because Intel's Linux Vulkan
  driver lacks some 96-bit texture formats that Direct3D 12 requires. Direct3D 11, OpenGL and Vulkan work.
- OpenCL isn't included (its driver, CLVK, isn't built by the kit yet).

## Updating

With a newer version of the kit, run its `./install.sh` again. On Linux that updates the host image,
the viewer and the container settings; the Windows drivers stay as they are. To update those too,
run `Setup.cmd` again in Windows (Win+R, `\\host.lan\Data\winboat-helios-guest\Setup.cmd`). It builds
the new drivers, then replaces the installed ones. Save your work and close programs first: replacing
the GPU driver closes everything that uses the GPU, and the screen goes black for a moment.
Windows usually restarts two or three times to finish the update; the rest happens by itself.

## If something goes wrong

- `./install.sh status` shows what's set up.
- Linux side: `docker logs WinBoat`, and stutter logs in `~/.cache/winboat-lg-hitch.log`.
- Windows side:
  - `C:\ProgramData\WinBoatHelios\build.log` (the Windows build)
  - `C:\ProgramData\WinBoatHelios\setup.log`
  - `C:\ProgramData\Helios\logs\`
  - If setup stops, a note appears on the Windows desktop.
- **The Windows build failed.** The end of `build.log` says why; network hiccups are the usual cause. Run
  `Setup.cmd` again: downloads, installed tools and finished build steps are reused.
- Wrong GPU picked, or the GPU memory amount needs changing:

  ```
  ./install.sh --render-node /dev/dri/renderD129 --vram-gb 4
  ```

  This re-applies the settings; the Windows part doesn't need repeating.
- **Looking Glass shows nothing and Windows has no "Looking Glass Indirect Display Device".** In Windows, run
  this as administrator, then start the viewer again:

  ```
  "C:\Program Files\Looking Glass (IDD)\LGIddInstall.exe" install
  ```
- AMD/Intel only: if games crash while loading, open `~/.winboat/docker-compose.yml`, change
  `VKR_HIDE_DEVICE_LOCAL_HOST_VISIBLE: '0'` to `'1'`, then run `docker compose up -d` in `~/.winboat`.
- If the Windows desktop goes black or freezes, wait a few seconds; Windows usually recovers by itself.
  If it doesn't, restart the VM from WinBoat.

## Uninstall

1. In Windows, uninstall the GPU driver by running this as administrator:

   ```
   powershell -ExecutionPolicy Bypass -File C:\ProgramData\Helios\Uninstall-Helios.ps1
   ```

   The build tools can be removed in Windows' *Installed apps*, and the build trees by deleting `C:\hb`.

2. On Linux, run `./install.sh uninstall`. That restores WinBoat's normal container image and settings, and
   removes the Looking Glass viewer.

## What's in here

| Path | What |
|---|---|
| `install.sh` | Linux installer: builds the host image and viewer, edits WinBoat's compose file (`tools/patch_compose.py`), and waits for Windows. |
| `pins.txt` | The source revisions everything is built from. |
| `host/Dockerfile`, `host/patches/` | Host image: WinBoat's `helios-windows` container with qemu-helios and virglrenderer rebuilt from the Helios pins, plus the kit's fixes (below). |
| `host/looking-glass-client.Dockerfile` | Builds the Looking Glass viewer on Debian 12, so it runs on most distros. |
| `guest/Setup.cmd`, `guest/Setup.ps1` | Windows setup: builds (unless prebuilt), installs Helios, then Looking Glass. |
| `guest/Build.ps1`, `guest/patches/` | The Windows build. |
| `guest/flipshim/` | Source of the optional `dxgi.dll` for older DirectX 11 games. |

The fixes, and where they live:

| Fix | Where |
|---|---|
| Non-LLC Intel iGPUs: the Helios kernel driver mapped GPU memory with the wrong cache mode (black screen, driver restarts) | [Coletronix/helios](https://github.com/Coletronix/helios) `local-build` |
| Non-LLC Intel iGPUs: shared images landed in host-visible memory with the wrong layout (garbled icons) | `host/patches/virglrenderer-uma-split-host-visible.patch` |
| AMD: RADV's variable-rate-shading reply crashed the Venus encoder, so every D3D12 app failed | `host/patches/virglrenderer-fragment-shading-rate-stype.patch` |
| 20–40 ms VM-wide stalls on every GPU buffer map/unmap | `host/patches/qemu-kvm-disable-slot-zap-all.patch`, `qemu-rcu-expedite-blob-unmap.patch` |
| Looking Glass display driver on Helios (D3D11 readback, Helios adapter), and its installer crashing before it created the display | [Coletronix/LookingGlass](https://github.com/Coletronix/LookingGlass) `helios-local` |
| D3D11 frame pacing (CPU running frames ahead without limit) | `guest/patches/helios-umd.diff`, `dxvk-helios.diff` |

Upstream projects: [WinBoat](https://github.com/TibixDev/winboat), [winboat-org](https://github.com/winboat-org)
(Helios, qemu-helios, virglrenderer, Mesa, DXVK, vkd3d-proton), [Looking Glass](https://github.com/gnif/LookingGlass).
Each keeps its own license; the patches here are under the license of the project they patch.
