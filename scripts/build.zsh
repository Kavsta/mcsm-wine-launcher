#!/bin/zsh
set -eu

repo_root=${0:A:h:h}
build_dir="$repo_root/build"
mkdir -p "$build_dir"

xcrun clang -arch x86_64 -fobjc-arc -dynamiclib -O2 -Wall -Wextra -Werror \
    -framework AppKit -framework QuartzCore -framework CoreGraphics \
    "$repo_root/src/display-scaler.m" -o "$build_dir/display-scaler.dylib"

mingw_cc=${MINGW_CC:-x86_64-w64-mingw32-gcc}
if ! command -v "$mingw_cc" >/dev/null 2>&1; then
    print -u2 "Missing $mingw_cc. Install the Windows cross-compiler with: brew install mingw-w64"
    exit 1
fi

"$mingw_cc" -municode -std=c11 -O2 -Wall -Wextra \
    "$repo_root/src/window-frame.c" -o "$build_dir/window-frame.exe" -luser32

mingw32_cc=${MINGW32_CC:-i686-w64-mingw32-gcc}
if ! command -v "$mingw32_cc" >/dev/null 2>&1; then
    print -u2 "Missing $mingw32_cc. Install the 32-bit MinGW compiler with: brew install mingw-w64"
    exit 1
fi

"$mingw32_cc" -shared -std=c11 -O2 -Wall -Wextra -Wno-cast-function-type \
    -Wl,--kill-at "$repo_root/src/d3d9-resolution-proxy.c" \
    -o "$build_dir/d3d9.dll"

print "Built Minecraft: Story Mode window helpers in $build_dir"
