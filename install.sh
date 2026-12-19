#!/usr/bin/env bash
# WinBoat Helios kit: GPU acceleration (Helios/Venus) + Looking Glass for an
# existing WinBoat install. Run as your normal user (it asks for sudo once).
#
#   ./install.sh            install, then wait for the Windows side and finish
#   ./install.sh finish     switch to the final display setup and start Looking Glass
#   ./install.sh status     show what is configured
#   ./install.sh uninstall  put WinBoat's container back the way it was
#   ./install.sh bundle [DIR]  pack this install's builds into a prebuilt kit (see BUILDING.md)
#
# Options for install:
#   --render-node /dev/dri/renderDNNN   GPU to use (default: auto, prefers a discrete GPU)
#   --vram-gb N                         video memory for Windows (default: half the GPU's VRAM, 2-8)
#   --resolution WxH                    Windows resolution in Looking Glass (default: asks, 1920x1080)
#   --yes                               don't ask for confirmation
#
# Everything is built from source (pins.txt, host/Dockerfile) unless this is a
# prebuilt kit made with './install.sh bundle', which carries the builds in
# host/prebuilt and guest/prebuilt.
set -euo pipefail
# Globs below feed hashes (IMAGE_ID, GUEST_BUILD_ID): expand them in the same order everywhere.
export LC_COLLATE=C

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pin() { sed -n "s/^$1=//p" "$KIT/pins.txt"; }
# The host image tag follows its recipe, so a changed Dockerfile or patch gets rebuilt.
IMAGE_ID=$(cat "$KIT/host/Dockerfile" "$KIT"/host/patches/*.patch | sha256sum | cut -c1-12)
IMAGE="winboat-helios-host:$IMAGE_ID"
IMAGE_FILE="$KIT/host/prebuilt/winboat-helios-host-$IMAGE_ID.tar.zst"
LG_REF=$(pin LOOKINGGLASS_REF)
# Identifies the Windows-side build: a saved build is reused only while this matches.
GUEST_BUILD_ID=$(cd "$KIT" && cat pins.txt guest/Build.ps1 guest/patches/* guest/flipshim/flipshim.cpp | sha256sum | cut -c1-12)
WB="${WINBOAT_DIR:-$HOME/.winboat}"
COMPOSE="$WB/docker-compose.yml"
SHM="${WINBOAT_HELIOS_SHM:-/dev/shm/looking-glass}"
TMPFILES="/etc/tmpfiles.d/10-$(basename "$SHM").conf"
APPDIR="$HOME/.local/share/winboat-helios"
# Windows writes its finished build here (through WinBoat's \\host.lan\Data share
# of the home folder), so a reinstall or './install.sh bundle' can reuse it.
GUEST_BUILT="$APPDIR/guest-built"
GUEST_STAGE="$HOME/winboat-helios-guest"  # resolve_share() moves it under WinBoat's actual share
SHARED="$HOME"
PATCH=(python3 -I "$KIT/tools/patch_compose.py")
if [ -d "$KIT/tools/pylib/yaml" ]; then export WINBOAT_HELIOS_PYLIB="$KIT/tools/pylib"
elif [ -d "$APPDIR/pylib/yaml" ]; then export WINBOAT_HELIOS_PYLIB="$APPDIR/pylib"; fi

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
YES=0
confirm() {
  [ "$YES" = 1 ] && return 0
  local r; read -r -p "$1 [Y/n] " r || true
  [[ -z "$r" || "$r" =~ ^[Yy] ]]
}
compose() { docker compose --project-directory "$WB" -f "$COMPOSE" "$@"; }
winboat_creds() { "${PATCH[@]}" show --compose "$COMPOSE" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["username"] or "");print(d["password"])'; }
cname() { "${PATCH[@]}" show --compose "$COMPOSE" | python3 -c 'import json,sys;print(json.load(sys.stdin)["container_name"])'; }

# ---------------------------------------------------------------- checks
preflight() {
  bold "Checking this computer"
  command -v python3 >/dev/null || die "python3 is required"
  command -v git >/dev/null || die "git is required"
  command -v docker >/dev/null || die "Docker is required (WinBoat's Docker setup)"
  docker info >/dev/null 2>&1 || die "can't talk to Docker as $(id -un). Is the Docker service running and are you in the 'docker' group?"
  docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is required ('docker compose')"
  [ -e /dev/kvm ] || die "/dev/kvm is missing: enable virtualization (VT-x/AMD-V) in the BIOS"
  [ -f "$COMPOSE" ] || die "no WinBoat install found ($COMPOSE). Install WinBoat and let it finish installing Windows first."
  if [ -f "$WB/winboat.config.json" ] && grep -q '"containerRuntime": *"Podman"' "$WB/winboat.config.json"; then
    die "WinBoat is set to Podman; this kit supports the Docker runtime only"
  fi
  local kv; kv=$(uname -r)
  info "kernel $kv, $(docker --version | sed 's/,.*//')"
  local maj min; maj=${kv%%[^0-9]*}; min=${kv#*.}; min=${min%%[^0-9]*}; min=${min:-0}
  if [ "$maj" -lt 6 ] || { [ "$maj" -eq 6 ] && [ "$min" -lt 12 ]; }; then
    warn "kernel older than 6.12: the KVM fix for 20-40ms hitches won't be available (everything else works)"
  fi
}

# ---------------------------------------------------------------- GPU
VENDOR="" RENDER="" VRAM_MIB="" NV_UUID="" NV_CDI=""
detect_gpu() {
  bold "Finding the GPU"
  local best="" bestscore=-1 n dev vendor drv score label
  for n in /sys/class/drm/renderD*; do
    [ -e "$n" ] || continue
    dev=$(readlink -f "$n/device"); vendor=$(cat "$n/device/vendor" 2>/dev/null || echo ?)
    drv=$(basename "$(readlink -f "$n/device/driver" 2>/dev/null)" 2>/dev/null || echo ?)
    case "$vendor" in
      0x1002) label=amd score=3
              # An integrated Radeon (Ryzen APU) has a small VRAM carve-out; prefer a discrete card.
              [ "$(cat "$n/device/mem_info_vram_total" 2>/dev/null || echo 0)" -lt 4294967296 ] && score=2 ;;
      0x10de) label=nvidia score=3 ;;
      0x8086) label=intel score=1
              # Arc cards have their own VRAM; integrated ones don't.
              if [ -d "$dev/tile0/vram0" ] || ls "$dev"/drm/card*/lmem_total_bytes >/dev/null 2>&1; then score=2; fi ;;
      *) label=other score=-1 ;;
    esac
    info "/dev/dri/$(basename "$n"): $label ($drv) $(basename "$dev")"
    if [ -n "$RENDER" ]; then
      [ "/dev/dri/$(basename "$n")" = "$RENDER" ] && { best=$n; VENDOR=$label; }
    elif [ "$score" -gt "$bestscore" ]; then
      best=$n bestscore=$score VENDOR=$label
    fi
  done
  [ -n "$best" ] || die "no usable GPU render node found${RENDER:+ (asked for $RENDER)}"
  RENDER="/dev/dri/$(basename "$best")"
  [ "$VENDOR" = other ] && die "$RENDER is not an AMD, Intel or NVIDIA GPU"
  local drv; drv=$(basename "$(readlink -f "$best/device/driver")")
  [ "$VENDOR" = nvidia ] && [ "$drv" = nouveau ] && die "NVIDIA with nouveau isn't supported; the proprietary driver + NVIDIA Container Toolkit are needed"

  local total_mib=0
  case "$VENDOR" in
    amd) total_mib=$(( $(cat "$best/device/mem_info_vram_total" 2>/dev/null || echo 0) / 1048576 )) ;;
    nvidia)
      command -v nvidia-smi >/dev/null || die "nvidia-smi not found (proprietary NVIDIA driver required)"
      local bus line; bus=$(basename "$(readlink -f "$best/device")")
      line=$(nvidia-smi --query-gpu=pci.bus_id,uuid,memory.total --format=csv,noheader,nounits | awk -F', ' -v b="${bus,,}" 'tolower(substr($1,5))==b || tolower($1)==b')
      [ -n "$line" ] || line=$(nvidia-smi --query-gpu=pci.bus_id,uuid,memory.total --format=csv,noheader,nounits | awk 'NR==1')
      NV_UUID=$(echo "$line" | awk -F', ' '{print $2}'); total_mib=$(echo "$line" | awk -F', ' '{print $3}')
      [[ "$NV_UUID" == GPU-* ]] || die "could not read the GPU's UUID from nvidia-smi"
      [[ "$total_mib" =~ ^[0-9]+$ ]] || total_mib=0
      # CDI devices need CDI support in Docker too (default from Docker 28; older ones need
      # "features": {"cdi": true}); 'docker info' lists the spec directories only when it is on.
      if command -v nvidia-ctk >/dev/null && nvidia-ctk cdi list 2>/dev/null | grep -F "nvidia.com/gpu=$NV_UUID" >/dev/null &&
         docker info 2>/dev/null | grep -i 'CDI spec directories' >/dev/null; then
        NV_CDI="nvidia.com/gpu=$NV_UUID"
      elif docker info 2>/dev/null | grep -i 'Runtimes:.*nvidia' >/dev/null; then
        NV_CDI=""
      else
        die "NVIDIA needs the NVIDIA Container Toolkit set up for Docker (CDI spec or 'nvidia' runtime). See the README."
      fi ;;
    intel) # Arc cards report their own VRAM; integrated GPUs share system RAM (0 here).
      local lmem; lmem=$(cat "$best"/device/drm/card*/lmem_total_bytes 2>/dev/null | awk 'NR==1' || true)
      [[ "$lmem" =~ ^[0-9]+$ ]] && total_mib=$(( lmem / 1048576 )) ;;
  esac
  if [ -z "$VRAM_MIB" ]; then
    if [ "$total_mib" -gt 0 ]; then
      VRAM_MIB=$(( (total_mib / 2 + 512) / 1024 * 1024 ))
      [ "$VRAM_MIB" -lt 2048 ] && VRAM_MIB=2048
      [ "$VRAM_MIB" -gt 8192 ] && VRAM_MIB=8192
    else
      local ram_gib; ram_gib=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1048576 ))
      VRAM_MIB=$([ "$ram_gib" -ge 16 ] && echo 4096 || echo 2048)
    fi
  fi
  local has=""; [ "$total_mib" -ge 1024 ] && has=" (the card has $((total_mib / 1024)) GB)"
  info "using $RENDER ($VENDOR), $((VRAM_MIB / 1024)) GB video memory for Windows$has"
}

# ---------------------------------------------------------------- pieces
setup_shm() {
  if [ -f "$TMPFILES" ] && [ -f "$SHM" ] && [ -O "$SHM" ]; then return; fi
  # test hook: an existing user-owned file without a boot-time rule
  if [ "${WINBOAT_HELIOS_SKIP_TMPFILES:-0}" = 1 ] && [ -O "$SHM" ]; then return; fi
  bold "Looking Glass shared memory"
  info "Looking Glass needs a shared-memory file ($SHM) that exists at every boot."
  info "This writes $TMPFILES and creates the file (needs sudo)."
  confirm "Continue?" || die "cancelled"
  if command -v systemd-tmpfiles >/dev/null; then
    # Numeric ids: tmpfiles.d splits on whitespace, and directory group names can contain spaces.
    printf 'f %s 0660 %s %s -\n' "$SHM" "$(id -u)" "$(id -g)" | sudo tee "$TMPFILES" >/dev/null
    sudo systemd-tmpfiles --create "$TMPFILES"
  else
    warn "no systemd-tmpfiles: creating $SHM for this boot only; recreate it at boot (owner $(id -un), mode 0660)"
    sudo install -o "$(id -u)" -g "$(id -g)" -m 0660 /dev/null "$SHM"
  fi
  [ -f "$SHM" ] || die "could not create $SHM"
}

fetch_pyyaml() {
  local dest=$1 tmp; tmp=$(mktemp -d)
  git clone -q --depth 1 --branch "$(pin PYYAML_REF)" "$(pin PYYAML_REPO)" "$tmp/pyyaml" 2>/dev/null || { rm -rf "$tmp"; die "could not download PyYAML"; }
  mkdir -p "$dest"; rm -rf "$dest/yaml"
  cp -r "$tmp/pyyaml/lib/yaml" "$tmp/pyyaml/LICENSE" "$dest/"; rm -rf "$tmp"
}

ensure_yaml() {
  python3 -I -c 'import os, sys; p = os.environ.get("WINBOAT_HELIOS_PYLIB"); p and sys.path.insert(0, p); import yaml' 2>/dev/null && return
  info "python3 has no YAML module; fetching PyYAML $(pin PYYAML_REF) (pure Python) into $APPDIR/pylib"
  fetch_pyyaml "$APPDIR/pylib"
  export WINBOAT_HELIOS_PYLIB="$APPDIR/pylib"
}

load_image() {
  if docker image inspect "$IMAGE" >/dev/null 2>&1; then info "host image $IMAGE is already built"; return; fi
  if [ -f "$IMAGE_FILE" ]; then
    bold "Loading the prebuilt host image (a minute or two)"
    command -v zstd >/dev/null || die "zstd is required to unpack the image (install the 'zstd' package)"
    (cd "$(dirname "$IMAGE_FILE")" && sha256sum -c --quiet "$(basename "$IMAGE_FILE").sha256") || die "image file is damaged (checksum mismatch); copy it again"
    zstd -dc "$IMAGE_FILE" | docker load
    return
  fi
  bold "Building the host image from source (20-40 minutes, about 6 GB of build space)"
  info "QEMU and virglrenderer with the kit's patches, on top of WinBoat's helios-windows image."
  docker build -t "$IMAGE" -f "$KIT/host/Dockerfile" "$KIT/host" || die "the host image build failed (output above)"
}

build_client() {
  # Builds the Looking Glass viewer in a Debian 12 container and copies it to $1.
  local dest=$1 tag="winboat-helios-lg-client:${LG_REF:0:12}" cid
  bold "Building the Looking Glass viewer from source (a few minutes)"
  docker build -t "$tag" --build-arg LG_REPO="$(pin LOOKINGGLASS_REPO)" --build-arg LG_REF="$LG_REF" \
    -f "$KIT/host/looking-glass-client.Dockerfile" "$KIT/host" || die "the Looking Glass viewer build failed (output above)"
  cid=$(docker create "$tag")
  rm -rf "$dest"; mkdir -p "$dest"
  docker cp "$cid:/out/." "$dest" >/dev/null; docker rm "$cid" >/dev/null
}

pick_spice_port() {
  SPICE_PORT=5930
  local cur; cur=$(grep -oE '127\.0\.0\.1:[0-9]+:5930/tcp' "$COMPOSE" | head -1 | cut -d: -f2 || true)
  if [ -n "$cur" ]; then SPICE_PORT=$cur; return; fi
  while ss -Hltn "sport = :$SPICE_PORT" 2>/dev/null | grep . >/dev/null; do SPICE_PORT=$((SPICE_PORT + 1)); done
}

install_client() {
  bold "Installing the Looking Glass viewer"
  mkdir -p "$APPDIR" "$HOME/.local/bin" "$HOME/.config/looking-glass" "$HOME/.local/share/applications"
  if [ -x "$KIT/host/prebuilt/looking-glass/looking-glass-client" ]; then
    rm -rf "$APPDIR/looking-glass"; cp -r "$KIT/host/prebuilt/looking-glass" "$APPDIR/looking-glass"
  elif [ "$(cat "$APPDIR/looking-glass/VERSION" 2>/dev/null)" = "$LG_REF" ]; then
    info "viewer $LG_REF is already built"
  else
    build_client "$APPDIR/looking-glass"
  fi
  local missing; missing=$(ldd "$APPDIR/looking-glass/looking-glass-client" | awk '/not found/{print $1}' | tr '\n' ' ')
  [ -z "$missing" ] || warn "the viewer needs these libraries; install them with your package manager: $missing"
  local launcher="$HOME/.local/bin/winboat-lg"
  if [ -f "$launcher" ] && ! grep -q winboat-helios "$launcher"; then mv "$launcher" "$launcher.bak"; fi
  cat > "$launcher" <<'EOF'
#!/bin/sh
# Looking Glass viewer for WinBoat + Helios (winboat-helios kit).
# Frame gaps >40ms are logged to ~/.cache/winboat-lg-hitch.log; set LG_HITCH_LOG= to disable.
export LG_HITCH_LOG="${LG_HITCH_LOG-$HOME/.cache/winboat-lg-hitch.log}"
# Phase-locked anti-judder (Wayland only); LG_ANTIJUDDER=0 disables.
export LG_ANTIJUDDER="${LG_ANTIJUDDER-1}"
exec "$HOME/.local/share/winboat-helios/looking-glass/looking-glass-client" "$@"
EOF
  chmod +x "$launcher"
  local ini="$HOME/.config/looking-glass/client.ini"
  if [ -f "$ini" ] && ! grep -q winboat-helios "$ini"; then
    warn "keeping your existing $ini; make sure shmFile=$SHM and [spice] port=$SPICE_PORT"
  else
    # Keep an escape key the user picked in an earlier copy of this file.
    local esc; esc=$(grep -m1 '^escapeKey=' "$ini" 2>/dev/null || true)
    sed -e "s/^port=.*/port=$SPICE_PORT/" -e "s|^shmFile=.*|shmFile=$SHM|" "$KIT/host/client.ini" |
      awk -v esc="$esc" '{ print } /^\[input\]/ && esc != "" { print esc }' > "$ini"
  fi
  cat > "$HOME/.local/share/applications/winboat-looking-glass.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=WinBoat (Looking Glass)
Comment=Windows desktop with GPU acceleration
Exec="$launcher"
Icon=computer
Categories=System;
EOF
  info "start it with: winboat-lg   (or 'WinBoat (Looking Glass)' in your app menu)"
  case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) warn "$HOME/.local/bin is not on your PATH; run $launcher" ;; esac
}

resolve_share() {
  # Windows reaches the kit through WinBoat's shared folder (\\host.lan\Data), which is the
  # home folder by default but can be another folder, or turned off.
  local sh; sh=$("${PATCH[@]}" show --compose "$COMPOSE" | python3 -c 'import json,sys;print(json.load(sys.stdin)["shared"] or "")')
  if [ -z "$sh" ]; then
    [ "${1:-}" = soft ] && { warn "WinBoat's shared folder is off; using $GUEST_STAGE"; return 0; }
    die "WinBoat's shared folder is off (no ':/shared' volume in $COMPOSE). Turn on folder sharing in WinBoat's settings, then run this again."
  fi
  SHARED=$(realpath -m "$sh")
  GUEST_STAGE="$SHARED/winboat-helios-guest"
}

# A path under $SHARED as Windows sees it (\\host.lan\Data\...), or nothing if it isn't shared.
unc_of() {
  local p; p=$(realpath -m "$1")
  case "$p/" in "$SHARED"/*) ;; *) return 0 ;; esac
  p=${p#"$SHARED"}; p=${p#/}
  printf '\\\\host.lan\\Data%s' "$( [ -n "$p" ] && printf '\\%s' "$(sed 's|/|\\|g' <<<"$p")" )"
}

stage_guest() {
  rm -rf "$GUEST_STAGE"; cp -r "$KIT/guest" "$GUEST_STAGE"; cp "$KIT/pins.txt" "$GUEST_STAGE/"
  local prebuilt=""
  if [ -f "$GUEST_STAGE/prebuilt/HeliosSetup.exe" ]; then
    prebuilt=bundle
  elif [ "$(tr -d '\r\n' 2>/dev/null < "$GUEST_BUILT/BUILD_ID")" = "$GUEST_BUILD_ID" ]; then
    # A Windows build from an earlier run of this same kit version: reuse it.
    cp -r "$GUEST_BUILT" "$GUEST_STAGE/prebuilt"; prebuilt=saved
  fi
  mkdir -p "$GUEST_BUILT"
  local creds save; creds=$(winboat_creds); save=$(unc_of "$GUEST_BUILT")
  [ -n "$save" ] || warn "$GUEST_BUILT is outside WinBoat's shared folder; Windows won't save its build for reuse"
  # The file carries the Windows password: create it private (no world-readable window).
  ( umask 077
  {
    printf '[display]\r\nResolution=%s\r\n' "$RESOLUTION"
    # Where Windows saves its build for reuse (through WinBoat's shared folder, \\host.lan\Data).
    printf '[build]\r\nId=%s\r\nSaveTo=%s\r\n' "$GUEST_BUILD_ID" "$save"
    # Windows writes these files when Setup.cmd starts, when its part is done, or when it fails.
    printf '[setup]\r\nStartedFile=%s\\started.txt\r\nDoneFile=%s\\done.txt\r\nFailedFile=%s\\failed.txt\r\n' \
      "$(guest_unc)" "$(guest_unc)" "$(guest_unc)"
    # WinBoat's Windows account, for automatic sign-in (Looking Glass needs a signed-in session).
    # Setup.cmd deletes the password line from its copy after using it; install.sh deletes it
    # from this one when it finishes.
    if [ "${1:-}" != nopassword ]; then
      printf '[account]\r\nUsername=%s\r\nPassword=%s\r\n' "$(sed -n 1p <<<"$creds")" "$(sed -n 2p <<<"$creds")"
    fi
  } > "$GUEST_STAGE/settings.ini" )
  GUEST_PREBUILT=$prebuilt
}

scrub_stage_password() {
  [ -f "$GUEST_STAGE/settings.ini" ] && sed -i '/^Password=/d' "$GUEST_STAGE/settings.ini" || true
}

recreate() {
  bold "Restarting the WinBoat container ($1)"
  info "Windows gets a normal shutdown first; this can take up to 2 minutes."
  compose up -d --force-recreate
  local c st=""; c=$(cname)
  for _ in $(seq 60); do
    st=$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null || true)
    [ "$st" = running ] && break
    if [ "$st" = exited ] || [ "$st" = dead ]; then docker logs --tail 30 "$c"; die "the container $c stopped while starting (log above)"; fi
    sleep 2
  done
  [ "$st" = running ] || { docker logs --tail 30 "$c" 2>&1 || true; die "the container $c did not start (status: ${st:-missing})"; }
  sleep 5
  st=$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null || true)
  [ "$st" = running ] || { docker logs --tail 30 "$c"; die "the container $c stopped right after starting (log above)"; }
  if docker logs "$c" 2>&1 | grep 'KVM_X86_QUIRK_SLOT_ZAP_ALL disabled' >/dev/null; then info "KVM hitch fix: active"; else info "KVM hitch fix: not available on this kernel"; fi
  if docker logs "$c" 2>&1 | grep -iE 'render device .* unavailable|exit 8[78]' >/dev/null; then
    docker logs --tail 20 "$c"; die "the container could not use $RENDER"
  fi
}

guest_unc() { unc_of "$GUEST_STAGE"; }

find_freerdp() {
  # FreeRDP 3 (for /args-from), the way WinBoat finds it: native, else the Flatpak.
  if command -v xfreerdp3 >/dev/null; then RDP=(xfreerdp3)
  elif command -v xfreerdp >/dev/null && xfreerdp --version 2>/dev/null | grep -q 'version 3'; then RDP=(xfreerdp)
  elif command -v flatpak >/dev/null && flatpak info com.freerdp.FreeRDP >/dev/null 2>&1; then RDP=(flatpak run --command=xfreerdp com.freerdp.FreeRDP)
  else return 1; fi
}

launch_guest_setup() {
  # Opens Setup.cmd in Windows over Remote Desktop, the way WinBoat opens Windows apps.
  # WinBoat's Windows has UAC off (dockur's answer file), so it runs elevated without a prompt.
  local RDP c port api creds; find_freerdp || return 1
  [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ] || return 1
  c=$(cname)
  port=$(docker port "$c" 3389/tcp 2>/dev/null | awk -F: 'NR==1{print $NF}')
  api=$(docker port "$c" 7148/tcp 2>/dev/null | awk -F: 'NR==1{print $NF}')
  [ -n "$port" ] && [ -n "$api" ] || return 1
  info "Waiting for Windows to start..."
  python3 -I - "$api" <<'PY' || return 1
import sys, time, urllib.request
for _ in range(120):
    try:
        if urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/health", timeout=3).status == 200:
            sys.exit(0)
    except Exception:
        pass
    time.sleep(3)
sys.exit(1)
PY
  sleep 15 # let Windows finish signing in (it signs in by itself once the kit was installed before)
  creds=$(winboat_creds)
  # Arguments go through stdin so the password isn't visible in the process list.
  rdp_args() { printf '%s\n' "/v:127.0.0.1:$port" "/u:$(sed -n 1p <<<"$creds")" "/p:$(sed -n 2p <<<"$creds")" /cert:ignore "$@"; }
  local attempt pid
  for attempt in 1 2 3; do
    info "Opening the Windows setup window (attempt $attempt)..."
    # If Windows is signed in on its own screen, a Remote Desktop sign-in fails unless that
    # session is released first. The kit's release task does that when a connection comes
    # in, but it can be too slow for the same connection: so connect once just to trigger it.
    rdp_args /auth-only | timeout 30 "${RDP[@]}" /args-from:stdin >> "$APPDIR/setup-rdp.log" 2>&1 || true
    sleep $((attempt * 5))
    rdp_args "/app:program:C:\\Windows\\System32\\cmd.exe,name:WinBoat Helios setup,cmd:\"/c $(guest_unc)\\Setup.cmd\"" |
      "${RDP[@]}" /args-from:stdin >> "$APPDIR/setup-rdp.log" 2>&1 &
    pid=$!
    for _ in $(seq 45); do
      [ -f "$GUEST_STAGE/started.txt" ] && return 0
      kill -0 "$pid" 2>/dev/null || break
      sleep 2
    done
    kill "$pid" 2>/dev/null || true
    sleep 5
  done
  return 1
}

# The host's time zone name (e.g. Europe/Berlin), or nothing if it can't be told.
host_tz() {
  local tz=""
  command -v timedatectl >/dev/null && tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [ -n "$tz" ] || tz=$(readlink /etc/localtime 2>/dev/null | sed -n 's|.*/zoneinfo/||p' || true)
  [ -z "$tz" ] && [ -r /etc/timezone ] && tz=$(head -1 /etc/timezone)
  [[ "$tz" =~ ^[A-Za-z0-9_+/-]+$ ]] && printf '%s' "$tz" || true
}

winboat_running() { pgrep -x winboat >/dev/null 2>&1; }

# ---------------------------------------------------------------- commands
cmd_install() {
  preflight
  resolve_share
  detect_gpu
  if [ -z "${RESOLUTION:-}" ]; then
    RESOLUTION=1920x1080
    if [ "$YES" != 1 ]; then
      local r; read -r -p "Windows resolution for Looking Glass [1920x1080]: " r || true
      [ -n "$r" ] && RESOLUTION=$r
    fi
  fi
  [[ "$RESOLUTION" =~ ^[0-9]{3,5}x[0-9]{3,5}$ ]] || die "resolution must look like 2560x1440"
  echo
  bold "About to:"
  if docker image inspect "$IMAGE" >/dev/null 2>&1 || [ -f "$IMAGE_FILE" ]; then
    info "- load the Helios host image ($IMAGE)"
  else
    info "- build the Helios host image from source ($IMAGE, 20-40 minutes)"
  fi
  info "- change $COMPOSE (a backup goes to $WB/backup/)"
  info "- restart the WinBoat container (Windows shuts down cleanly first)"
  info "- install the Looking Glass viewer to $APPDIR (built from source unless prebuilt)"
  confirm "Go ahead?" || die "cancelled"
  if winboat_running; then warn "the WinBoat app is open; please quit it until this finishes"; confirm "Continue anyway?" || die "cancelled"; fi

  local rerun=0
  if "${PATCH[@]}" show --compose "$COMPOSE" | grep '"kit": true, "helios": "Y", "bootstrap": "N"' >/dev/null; then
    rerun=1; info "the kit is already installed; re-applying the settings (the Windows part is not repeated)"
  fi
  setup_shm
  load_image
  pick_spice_port
  install_client
  mkdir -p "$WB/backup"
  local bak; bak="$WB/backup/$(date +%Y%m%d-%H%M%S)-before-helios-kit-docker-compose.yml"
  cp "$COMPOSE" "$bak"; info "compose backup: $bak"
  "${PATCH[@]}" apply --compose "$COMPOSE" --image "$IMAGE" --vendor "$VENDOR" --render-node "$RENDER" \
    --vram-mib "$VRAM_MIB" --bootstrap "$([ $rerun = 1 ] && echo N || echo Y)" --nvidia-cdi "$NV_CDI" --nvidia-uuid "$NV_UUID" \
    --shm "$SHM" --spice-port "$SPICE_PORT" --tz "$(host_tz)"
  if [ $rerun = 1 ]; then
    [ "$RES_GIVEN" = 1 ] && warn "--resolution only takes effect during the Windows part; change it in Windows' display settings instead"
    recreate "new settings"
    stage_guest nopassword
    # The Windows drivers are not touched by a re-run, whether or not a build for this kit
    # version exists; Setup.cmd updates them (it does nothing to them if they are current).
    info "To update the Windows drivers to this kit version too, run this in Windows (Win+R)"
    info "after saving your work:  $(guest_unc)\\Setup.cmd"
    if [ -n "$GUEST_PREBUILT" ]; then
      info "(a ready Windows build is included, so that takes about 10 minutes and restarts Windows)"
    else
      info "(Windows builds the new drivers first, which takes a while)"
    fi
    cmd_finish
    return
  fi
  recreate "with Helios, setup mode"
  stage_guest

  echo
  if [ -n "$GUEST_PREBUILT" ]; then
    bold "Now the Windows part (about 10 minutes, Windows restarts twice by itself)."
  else
    bold "Now the Windows part. Windows builds its drivers from source first (about 30 GB of build"
    bold "tools, roughly an hour the first time), then restarts twice by itself."
  fi
  if launch_guest_setup; then
    info "Setup is running in the 'WinBoat Helios setup' window. You don't need to do anything;"
    info "the window closes when Windows restarts."
  else
    warn "couldn't open the setup window automatically (details: $APPDIR/setup-rdp.log)"
    info "1. Open WinBoat and start the Windows desktop (or any Windows app window)."
    info "2. In Windows, press Win+R, paste this and press Enter:"
    echo
    printf '       %s\\Setup.cmd\n' "$(guest_unc)"
    echo
    info "3. Click 'Yes' if Windows asks for permission, and follow the window."
  fi
  echo
  bold "Waiting for Windows to finish (Ctrl+C to stop waiting; then run './install.sh finish' later)..."
  # A file Windows writes at the end. (Watching the shared memory isn't enough: a Looking
  # Glass display driver left over from an earlier install writes to it at every boot.)
  # (No stale failed.txt to clear: stage_guest made the folder fresh, and removing it here
  # would lose a failure Windows already reported while the setup window was opening.)
  while [ ! -f "$GUEST_STAGE/done.txt" ]; do
    if [ -f "$GUEST_STAGE/failed.txt" ]; then
      scrub_stage_password
      warn "Windows reports that its setup failed:"
      sed 's/^/    /' "$GUEST_STAGE/failed.txt" >&2 || true
      die "see C:\\ProgramData\\WinBoatHelios\\setup.log in Windows; fix it, run Setup.cmd again, then './install.sh finish'"
    fi
    sleep 10
  done
  info "Windows reports that its part is done."
  sleep 20
  cmd_finish
}

cmd_finish() {
  [ -f "$COMPOSE" ] || die "no WinBoat compose file at $COMPOSE"
  local st; st=$("${PATCH[@]}" show --compose "$COMPOSE")
  echo "$st" | grep '"kit": true'  >/dev/null|| die "the kit isn't installed yet; run ./install.sh first"
  resolve_share soft
  scrub_stage_password
  if echo "$st" | grep '"bootstrap": "Y"' >/dev/null; then
    "${PATCH[@]}" set-bootstrap --compose "$COMPOSE" --value N
    recreate "final display setup"
  fi
  bold "Done."
  local key; key=$(sed -n 's/^escapeKey=KEY_//p' "$HOME/.config/looking-glass/client.ini" 2>/dev/null | head -1 || true)
  info "Looking Glass: run 'winboat-lg'. ${key:-SCROLLLOCK} captures/releases mouse and keyboard."
  info "Note: opening WinBoat apps (RDP) takes over the Windows session; Looking Glass shows the"
  info "desktop again after you close them and run 'Return to Looking Glass' on the Windows desktop."
  if command -v winboat-lg >/dev/null || [ -x "$HOME/.local/bin/winboat-lg" ]; then
    if [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ] && confirm "Start Looking Glass now?"; then
      setsid nohup "$HOME/.local/bin/winboat-lg" >/dev/null 2>&1 < /dev/null &
    fi
  fi
}

cmd_status() {
  [ -f "$COMPOSE" ] || die "no WinBoat compose file at $COMPOSE"
  "${PATCH[@]}" show --compose "$COMPOSE" | python3 -c '
import json,sys; d=json.load(sys.stdin)
for k in ("image","kit","helios","bootstrap","render_node","vram_mib"): print(f"  {k:12} {d[k]}")'
  local c; c=$(cname)
  echo "  container    $(docker inspect -f '{{.State.Status}} (image {{.Config.Image}})' "$c" 2>/dev/null || echo missing)"
  echo "  host image   $(docker image inspect -f '{{.Id}}' "$IMAGE" >/dev/null 2>&1 && echo loaded || echo 'not loaded')"
  echo "  shm          $(ls -l "$SHM" 2>/dev/null || echo missing)"
  echo "  kvm fix      $(docker logs "$c" 2>&1 | grep 'SLOT_ZAP_ALL disabled'  >/dev/null&& echo active || echo 'not active')"
  echo "  viewer       $([ -x "$APPDIR/looking-glass/looking-glass-client" ] && echo installed || echo missing)"
}

cmd_uninstall() {
  [ -f "$COMPOSE" ] || die "no WinBoat compose file at $COMPOSE"
  bold "This puts WinBoat's container back to its normal image and settings."
  info "The Windows drivers stay installed; remove them in Windows with"
  info "  C:\\ProgramData\\Helios\\Uninstall-Helios.ps1   (run as administrator)"
  info "BEFORE this step if you want Windows to go back to its basic display driver."
  confirm "Continue?" || die "cancelled"
  resolve_share soft
  mkdir -p "$WB/backup"
  cp "$COMPOSE" "$WB/backup/$(date +%Y%m%d-%H%M%S)-before-helios-kit-uninstall-docker-compose.yml"
  local old; old=$("${PATCH[@]}" remove --compose "$COMPOSE" --shm "$SHM")
  info "image back to $old"
  compose up -d --force-recreate
  rm -rf "$APPDIR/looking-glass" "$GUEST_STAGE"
  rm -f "$HOME/.local/share/applications/winboat-looking-glass.desktop"
  if grep -q winboat-helios "$HOME/.local/bin/winboat-lg" 2>/dev/null; then rm -f "$HOME/.local/bin/winboat-lg"; fi
  info "Left in place: $SHM setup ($TMPFILES), the Docker images ($IMAGE and"
  info "winboat-helios-lg-client:*; remove with 'docker image rm') and the saved Windows build"
  info "($GUEST_BUILT)."
}

cmd_bundle() {
  # A prebuilt kit: this checkout plus the host image, the viewer and the Windows build
  # this computer made, so other people can install without building (and without
  # having to trust anything but you).
  git -C "$KIT" rev-parse --git-dir >/dev/null 2>&1 || die "run 'bundle' from a git checkout of the kit"
  command -v zstd >/dev/null || die "zstd is required"
  docker image inspect "$IMAGE" >/dev/null 2>&1 || die "the host image $IMAGE isn't built; run ./install.sh first"
  [ "$(cat "$APPDIR/looking-glass/VERSION" 2>/dev/null)" = "$LG_REF" ] || die "the Looking Glass viewer for $LG_REF isn't built; run ./install.sh first"
  [ "$(tr -d '\r\n' 2>/dev/null < "$GUEST_BUILT/BUILD_ID")" = "$GUEST_BUILD_ID" ] ||
    die "no Windows build for this kit version in $GUEST_BUILT (Windows saves it there after building in Setup.cmd)"
  local ver; ver=$(git -C "$KIT" describe --always --dirty)
  local out; out=$(realpath -m "${BUNDLE_DIR:-$KIT/dist}")
  local name="winboat-helios-kit-$ver" d
  d="$out/$name"
  case "$d/" in "$KIT"/*) [[ "$d/" == "$KIT/dist/"* ]] || die "put the bundle in dist/ or outside the checkout" ;; esac
  bold "Packing $name"
  [[ "$ver" == *-dirty ]] && warn "the checkout has uncommitted changes; the bundle includes them"
  local untracked; untracked=$(git -C "$KIT" ls-files --others --exclude-standard)
  [ -z "$untracked" ] || die "these files aren't tracked by git and would be left out of the bundle (git add or remove them):
$untracked"
  rm -rf "$d" "$out/$name.tar"; mkdir -p "$d"
  (cd "$KIT" && git ls-files -z | tar --null -T - -cf -) | tar -x -C "$d"
  echo "$ver" > "$d/VERSION"
  mkdir -p "$d/host/prebuilt"
  info "host image (a few minutes)"
  docker save "$IMAGE" | zstd -q -T0 -12 -o "$d/host/prebuilt/winboat-helios-host-$IMAGE_ID.tar.zst"
  (cd "$d/host/prebuilt" && sha256sum "winboat-helios-host-$IMAGE_ID.tar.zst" > "winboat-helios-host-$IMAGE_ID.tar.zst.sha256")
  cp -r "$APPDIR/looking-glass" "$d/host/prebuilt/looking-glass"
  cp -r "$GUEST_BUILT" "$d/guest/prebuilt"
  fetch_pyyaml "$d/tools/pylib"
  tar -C "$out" -cf "$out/$name.tar" "$name"
  (cd "$out" && sha256sum "$name.tar" > "$name.tar.sha256")
  info "folder: $d"
  info "archive: $out/$name.tar ($(du -h "$out/$name.tar" | cut -f1))"
  info "Unpacked anywhere, its ./install.sh uses these builds instead of building."
}

CMD=install RESOLUTION="" GUEST_PREBUILT="" RES_GIVEN=0
need_val() { [ $# -ge 2 ] && [ -n "$2" ] && [[ "$2" != -* ]] || die "$1 needs a value (see --help)"; }
while [ $# -gt 0 ]; do
  case "$1" in
    install|finish|status|uninstall) CMD=$1 ;;
    bundle) CMD=bundle; if [ $# -ge 2 ] && [[ "$2" != -* ]]; then BUNDLE_DIR=$2; shift; fi ;;
    --render-node) need_val "$@"; RENDER=$2; shift ;;
    --vram-gb) need_val "$@"; [[ "$2" =~ ^[1-9][0-9]?$ ]] || die "--vram-gb takes a whole number of GB (1-99)"
      VRAM_MIB=$(( $2 * 1024 )); shift ;;
    --resolution) need_val "$@"; RESOLUTION=$2; RES_GIVEN=1; shift ;;
    --yes|-y) YES=1 ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
  shift
done
command -v python3 >/dev/null || die "python3 is required"
command -v git >/dev/null || die "git is required"
ensure_yaml
"cmd_$CMD"
