# Looking Glass viewer (client) for the kit, built from Coletronix/LookingGlass.
# Debian 12 (glibc 2.36) so the result runs on most distributions; X11 + Wayland,
# no -march=native. The few libraries that distributions often lack are copied
# into /out/lib and found through RPATH $ORIGIN/lib.
#
#   docker build --build-arg LG_REF=<commit> -f looking-glass-client.Dockerfile .
#   (install.sh does this and copies /out out of the image)
FROM debian:bookworm
RUN apt-get update && apt-get install -y --no-install-recommends \
    cmake ninja-build gcc g++ pkg-config binutils-dev libfontconfig-dev fonts-dejavu-core \
    libegl-dev libgl-dev libgles-dev libspice-protocol-dev nettle-dev \
    libx11-dev libxcursor-dev libxi-dev libxinerama-dev libxpresent-dev libxss-dev libxrandr-dev \
    libxkbcommon-dev libwayland-dev wayland-protocols libdecor-0-dev \
    libpipewire-0.3-dev libpulse-dev libsamplerate0-dev ca-certificates git patchelf \
    && rm -rf /var/lib/apt/lists/*
ARG LG_REPO=https://github.com/Coletronix/LookingGlass.git
ARG LG_REF
RUN test -n "$LG_REF" \
 && git init -q /src && git -C /src remote add origin "$LG_REPO" \
 && git -C /src fetch -q --depth 1 origin "$LG_REF" \
 && git -C /src checkout -q --detach FETCH_HEAD \
 && git -C /src submodule update -q --init --recursive --depth 1
WORKDIR /src/client/build
RUN cmake -G Ninja -DCMAKE_BUILD_TYPE=Release -DOPTIMIZE_FOR_NATIVE=OFF -DENABLE_BACKTRACE=OFF \
      -DENABLE_X11=ON -DENABLE_WAYLAND=ON -DENABLE_LIBDECOR=ON -DENABLE_OPENGL=ON -DENABLE_EGL=ON \
      -DENABLE_PIPEWIRE=ON -DENABLE_PULSEAUDIO=ON .. && ninja && strip looking-glass-client
RUN mkdir -p /out/lib && cp looking-glass-client /out/ \
 && for l in libXpresent.so.1 libXss.so.1 libXinerama.so.1 libsamplerate.so.0 libnettle.so.8 libhogweed.so.6; do cp -L /usr/lib/x86_64-linux-gnu/$l /out/lib/; done \
 && patchelf --set-rpath '$ORIGIN/lib' /out/looking-glass-client \
 && git -C /src rev-parse HEAD > /out/VERSION
