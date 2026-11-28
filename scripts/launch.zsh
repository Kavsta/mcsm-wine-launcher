#!/bin/zsh
set -eu

repo_root=${0:A:h:h}
support_dir="$HOME/Library/Application Support/MCSM-Wine"
config_file="$support_dir/config.zsh"
if [[ -f "$config_file" ]]; then
    source "$config_file"
fi

game_dir=${MCSM_GAME_DIR:-"$HOME/Downloads/MCSM/Storymode"}
wine_root=${MCSM_WINE_ROOT:-"$HOME/Library/Application Support/FNAF4-Wine/engine-check.sDsTO3/wswine.bundle"}
frameworks=${MCSM_WINE_FRAMEWORKS:-"$HOME/Library/Application Support/Wineskin/Wrapper/Wineskin-3.0.6-2.app/Contents/Frameworks"}
wine_bin="$wine_root/bin/wine64"
wine_prefix=${MCSM_WINE_PREFIX:-"$support_dir/prefix-dxvk"}
dxvk_d3d9=${MCSM_DXVK_D3D9_DLL:-"$HOME/Library/Application Support/PixelPort/GameData/runtimes/mgp-wine/share/dxvk/i386-windows/d3d9.dll"}
executable='GameApp.exe'

if [[ ! -f "$game_dir/$executable" ]]; then
    print -u2 "Could not find $executable in $game_dir. Set MCSM_GAME_DIR in $config_file."
    exit 1
fi
if [[ ! -x "$wine_bin" ]]; then
    print -u2 "Could not find the Wine 10 executable at $wine_bin. Set MCSM_WINE_ROOT in $config_file."
    exit 1
fi
if [[ ! -f "$frameworks/libinotify.0.dylib" ]]; then
    print -u2 "Wine's companion macOS libraries are missing at $frameworks. Set MCSM_WINE_FRAMEWORKS in $config_file."
    exit 1
fi
if [[ ! -f "$dxvk_d3d9" ]]; then
    print -u2 "The 32-bit DXVK d3d9.dll could not be found at $dxvk_d3d9. Set MCSM_DXVK_D3D9_DLL in $config_file."
    exit 1
fi
if [[ ! -f "$repo_root/build/display-scaler.dylib" || ! -f "$repo_root/build/window-frame.exe" || \
      ! -f "$repo_root/build/d3d9.dll" ]]; then
    print -u2 "Build the window helpers first with $repo_root/scripts/build.zsh"
    exit 1
fi

mkdir -p "$support_dir" "$wine_prefix/drive_c/windows/syswow64"
installed_d3d9="$wine_prefix/drive_c/windows/syswow64/d3d9.dll"
installed_dxvk="$wine_prefix/drive_c/windows/syswow64/d3d9-real.dll"
if ! cmp -s "$dxvk_d3d9" "$installed_dxvk"; then
    cp "$dxvk_d3d9" "$installed_dxvk"
fi
if ! cmp -s "$repo_root/build/d3d9.dll" "$installed_d3d9"; then
    cp "$repo_root/build/d3d9.dll" "$installed_d3d9"
fi

export WINEPREFIX="$wine_prefix"
export WINEDEBUG=${MCSM_WINE_DEBUG:-'fixme-all,warn+dsound,warn+coreaudio'}
export WINEDLLOVERRIDES='d3d9=n,b;mscoree,mshtml='
export PATH="$wine_root/bin:$PATH"
export DYLD_FALLBACK_LIBRARY_PATH="$frameworks:$wine_root/lib:/usr/local/lib:/usr/lib"
export DYLD_INSERT_LIBRARIES="$repo_root/build/display-scaler.dylib${DYLD_INSERT_LIBRARIES:+:$DYLD_INSERT_LIBRARIES}"
export MCSM_DISPLAY_SCALER=1
export MCSM_DISPLAY_WIDTH=${MCSM_DISPLAY_WIDTH:-800}
export MCSM_DISPLAY_HEIGHT=${MCSM_DISPLAY_HEIGHT:-450}
export MCSM_DISPLAY_MIN_WIDTH=${MCSM_DISPLAY_MIN_WIDTH:-800}
export MCSM_DISPLAY_MIN_HEIGHT=${MCSM_DISPLAY_MIN_HEIGHT:-450}
export MCSM_DISPLAY_PREFS="$support_dir/display-mode"
export MCSM_D3D9_LOG="Z:$support_dir/d3d9-fixed.log"
export DXVK_LOG_LEVEL=${DXVK_LOG_LEVEL:-info}
export DXVK_LOG_PATH="$support_dir"

"$wine_bin" reg add 'HKCU\Software\Telltale Games\GameApp.exe' \
    /v SaveGameFolderName /t REG_SZ /d 'Minecraft - Story Mode' /f \
    > "$support_dir/registry-setup.log" 2>&1

cd "$game_dir"
launch_log="$support_dir/game-launch.log"
window_log="$support_dir/window-frame.log"
"$wine_bin" "$game_dir/$executable" > "$launch_log" 2>&1 &
game_pid=$!
frame_pid=""
if [[ ${MCSM_ENABLE_WINDOW_FRAME:-1} == 1 ]]; then
    "$wine_bin" "$repo_root/build/window-frame.exe" "$executable" > "$window_log" 2>&1 &
    frame_pid=$!
fi

cleanup()
{
    if [[ -n "$frame_pid" ]]; then
        kill "$frame_pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT HUP INT TERM

result=0
wait "$game_pid" || result=$?
if [[ -n "$frame_pid" ]]; then
    kill "$frame_pid" 2>/dev/null || true
    wait "$frame_pid" 2>/dev/null || true
fi
print -r -- "Wine exit status: $result" >> "$launch_log"
if (( result != 0 )); then
    print -u2 "Wine exited with status $result. Log: $launch_log"
fi
exit "$result"
