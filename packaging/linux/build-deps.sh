#!/bin/sh
# Ubuntu 22.04 only: its glibc 2.35 is the oldest the AppImage runs on, as linuxdeploy bundles every library but glibc.
# SDL3, SDL3_ttf and FFmpeg 8 are not packaged there, and its Vulkan headers are too old, so these build from source.
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl xz-utils file build-essential cmake ninja-build pkg-config nasm \
  portaudio19-dev libsqlite3-dev liblua5.4-dev libarchive-dev libvulkan-dev libasound2-dev libfreetype-dev libharfbuzz-dev \
  libx11-dev libxext-dev libxrandr-dev libxcursor-dev libxfixes-dev libxi-dev libxss-dev libxtst-dev libxkbcommon-dev \
  libwayland-dev libegl-dev libdrm-dev libgbm-dev libdecor-0-dev libdbus-1-dev libudev-dev libibus-1.0-dev libpulse-dev libpipewire-0.3-dev
src=$(mktemp -d)
fetch() {
  curl -fsSLo "$src/archive" "$1"
  echo "$2  $src/archive" | sha256sum -c -
  tar -xf "$src/archive" -C "$src"
}
# Over libvulkan-dev's headers, which sokol_gfx finds first even with these in /usr/local.
fetch https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/vulkan-sdk-1.4.363.0.tar.gz 4a078be12bef21cfebc09d878b77a63cff9d68f899254a0b00d0e37ef73e7f7e
cmake -S "$src/Vulkan-Headers-vulkan-sdk-1.4.363.0" -B "$src/vulkan-headers" -G Ninja -DCMAKE_INSTALL_PREFIX=/usr
cmake --build "$src/vulkan-headers" --target install
fetch https://github.com/libsdl-org/SDL/releases/download/release-3.4.22/SDL3-3.4.22.tar.gz 60311d7eb782ba4db8dcf29c01c25e04071973a464a31dd96016dcdbe3ec9427
# Without SDL_RPATH=OFF, sdl3.pc lists an rpath flag, which zig's pkg-config reader refuses.
cmake -S "$src/SDL3-3.4.22" -B "$src/sdl3" -G Ninja -DCMAKE_BUILD_TYPE=Release -DSDL_TESTS=OFF -DSDL_RPATH=OFF
cmake --build "$src/sdl3" --target install
fetch https://github.com/libsdl-org/SDL_ttf/releases/download/release-3.2.2/SDL3_ttf-3.2.2.tar.gz 63547d58d0185c833213885b635a2c0548201cc8f301e6587c0be1a67e1e045d
cmake -S "$src/SDL3_ttf-3.2.2" -B "$src/sdl3_ttf" -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build "$src/sdl3_ttf" --target install
fetch https://ffmpeg.org/releases/ffmpeg-8.0.tar.xz b2751fccb6cc4c77708113cd78b561059b6fa904b24162fa0be2d60273d27b8e
(cd "$src/ffmpeg-8.0" && ./configure --enable-shared --disable-static --disable-programs --disable-doc --disable-network --disable-encoders --disable-muxers && make -j"$(nproc)" install)
ldconfig
