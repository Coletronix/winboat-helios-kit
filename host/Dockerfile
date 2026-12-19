# syntax=docker/dockerfile:1
# helios-windows with the host stack rebuilt from the winboat-devenv pins that
# the guest drivers were built against (nix/pins.nix @ c63d4bb):
#   venus-protocol fe08e82, virglrenderer 34ef854 (winboat-org fork main),
#   qemu-helios 6577af9 (helios-11.1.1).
# The stock helios-windows:6.03.8 image ships upstream virglrenderer 986b5fc
# + 2 patches and an older qemu-helios, which lacks e.g. the fork's
# "preserve export contracts" fix (DMA_BUF export flags added to explicit
# opaque allocations -> NVIDIA Xid 31 UNSUPPORTED_KIND on shared imports).
# Additions over the devenv recipe: SPICE (Looking Glass input/audio) and
# process render workers (a hung context cannot stall the server or QEMU),
# and an RCU expedite on virtio-gpu blob unmap (otherwise every unmap stalls
# all GPU command processing for up to ~50ms while QEMU polls the grace period),
# and KVM_X86_QUIRK_SLOT_ZAP_ALL disabled (otherwise every blob map/unmap
# zaps all guest SPTEs: a VM-wide 20-40ms stall; HELIOS_KVM_SLOT_ZAP_ALL=1 reverts),
# and VKR_UMA_SPLIT_HOST_VISIBLE=1 for integrated GPUs whose memory types are all
# device-local and host-visible (non-LLC Intel: shared images were put in
# host-visible memory and read back with the wrong layout),
# and a fix for RADV writing the wrong sType into vkGetPhysicalDeviceFragmentShadingRatesKHR
# results (the reply encoder asserted: every vkd3d-proton D3D12 device on AMD lost its context).
ARG BASE="ghcr.io/winboat-org/helios-windows:6.03.8"
ARG PROTOCOL_REF="fe08e82c3819e8ee3c547b1ea810fde61f46fa78"
ARG VIRGL_REF="34ef8546174c9a5b8c308239c6725422aa3879c5"
ARG QEMU_REF="6577af923eac07522b4a6879854f1469c48c5801"

FROM ${BASE} AS builder
RUN apt-get update && apt-get install --no-install-recommends -y \
      build-essential bison ca-certificates flex git libaio-dev libcap-ng-dev libdrm-dev \
      libepoxy-dev libfdt-dev libgbm-dev libglib2.0-dev libgnutls28-dev libjpeg-dev \
      libpixman-1-dev libpng-dev libseccomp-dev libslirp-dev liburing-dev libusb-1.0-0-dev \
      libusbredirparser-dev libvulkan-dev libzstd-dev meson ninja-build pkgconf python3-yaml \
      python3-mako python3-venv zlib1g-dev libspice-server-dev libspice-protocol-dev \
      libx11-dev check \
    && rm -rf /var/lib/apt/lists/*

ARG PROTOCOL_REF
RUN git init -q /src/venus-protocol \
    && git -C /src/venus-protocol fetch -q --depth=1 https://github.com/winboat-org/venus-protocol.git "$PROTOCOL_REF" \
    && git -C /src/venus-protocol checkout -q --detach FETCH_HEAD \
    && meson setup /src/venus-protocol/build /src/venus-protocol --prefix=/opt/helios --libdir=lib --buildtype=release \
    && meson install -C /src/venus-protocol/build \
    && DESTDIR=/out meson install -C /src/venus-protocol/build

ARG VIRGL_REF
RUN git init -q /src/virglrenderer \
    && git -C /src/virglrenderer fetch -q --depth=1 https://github.com/winboat-org/virglrenderer.git "$VIRGL_REF" \
    && git -C /src/virglrenderer checkout -q --detach FETCH_HEAD
COPY patches/virglrenderer-hide-device-local-host-visible.patch \
     patches/virglrenderer-uma-split-host-visible.patch \
     patches/virglrenderer-fragment-shading-rate-stype.patch \
     patches/virglrenderer-dgc-object-types.patch /src/
RUN cd /src/virglrenderer \
    && patch -p1 < /src/virglrenderer-hide-device-local-host-visible.patch \
    && patch -p1 < /src/virglrenderer-uma-split-host-visible.patch \
    && patch -p1 < /src/virglrenderer-fragment-shading-rate-stype.patch \
    && patch -p1 < /src/virglrenderer-dgc-object-types.patch \
    && PKG_CONFIG_PATH=/opt/helios/lib/pkgconfig:/opt/helios/share/pkgconfig:/opt/helios/lib/x86_64-linux-gnu/pkgconfig \
       meson setup /src/virglrenderer/build /src/virglrenderer --prefix=/opt/helios --libdir=lib \
         --buildtype=debugoptimized --wrap-mode=nodownload -Dplatforms=egl -Dvenus=true \
         -Dvulkan-dload=false -Dtests=false -Dvideo=false -Dtracing=none -Ddrm-renderers=[] \
         -Drender-server-worker=process \
    && meson compile -C /src/virglrenderer/build \
    && meson install -C /src/virglrenderer/build \
    && DESTDIR=/out meson install -C /src/virglrenderer/build

ARG QEMU_REF
RUN git init -q /src/qemu-helios \
    && git -C /src/qemu-helios fetch -q --depth=1 https://github.com/winboat-org/qemu-helios.git "$QEMU_REF" \
    && git -C /src/qemu-helios checkout -q --detach FETCH_HEAD \
    && (git -C /src/qemu-helios submodule update -q --init --depth=1 third_party/Vulkan-Headers \
        || (mkdir -p /src/qemu-helios/third_party/Vulkan-Headers && cp -r /usr/include /src/qemu-helios/third_party/Vulkan-Headers/include))
COPY patches/qemu-rcu-expedite-blob-unmap.patch patches/qemu-kvm-disable-slot-zap-all.patch \
     patches/qemu-vhost-skip-gpu-hostmem.patch /src/
RUN cd /src/qemu-helios \
    && patch -p1 < /src/qemu-rcu-expedite-blob-unmap.patch \
    && patch -p1 < /src/qemu-kvm-disable-slot-zap-all.patch \
    && patch -p1 < /src/qemu-vhost-skip-gpu-hostmem.patch \
    && PKG_CONFIG_PATH=/opt/helios/lib/pkgconfig:/opt/helios/share/pkgconfig:/opt/helios/lib/x86_64-linux-gnu/pkgconfig ./configure \
      --prefix=/opt/helios --target-list=x86_64-softmmu --enable-kvm --enable-opengl \
      --enable-virglrenderer --enable-vnc --enable-spice --disable-docs --disable-gtk \
      --disable-libnfs --disable-modules --disable-sdl --disable-werror --disable-rust \
    && ninja -C build \
    && DESTDIR=/out ninja -C build install \
    && strip /out/opt/helios/bin/qemu-system-x86_64

FROM ${BASE}
RUN apt-get update && apt-get install --no-install-recommends -y libspice-server1 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=builder /out/opt/helios/ /opt/helios/
ARG QEMU_REF
ARG VIRGL_REF
ARG PROTOCOL_REF
LABEL io.helios.qemu.commit="${QEMU_REF}" \
      io.helios.virglrenderer.commit="${VIRGL_REF}" \
      io.helios.venus-protocol.commit="${PROTOCOL_REF}" \
      io.helios.qemu.vhost-skip-gpu-hostmem="1" \
      io.helios.qemu.spice="1" io.helios.virgl.worker="process" \
      io.helios.qemu.rcu-expedite="1" \
      io.helios.qemu.kvm-slot-zap-all="off" \
      io.helios.vkr.hide-dl-hv="env" \
      io.helios.vkr.uma-split="env" \
      io.helios.vkr.fsr-stype-fix="1"
