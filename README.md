# Minecraft: Story Mode launcher for macOS

This repository contains the macOS Wine launcher and small display helpers for the Windows version of Minecraft: Story Mode. It does not include the game, game assets, saves, Wine, or DXVK.

## Run it on this Mac

Wine, its macOS support files, DXVK, and the game are already installed here. The launcher uses those existing locations by default; you do not need to download Wine or edit the zsh config on this Mac.

Build the small helper programs once. Open Terminal and run:

```sh
cd "$HOME/Downloads/MCSM/Minecraft story Mode Recompiled"
./scripts/build.zsh
```

When it prints `Built Minecraft: Story Mode window helpers`, start the game by double-clicking `launchers/Play Minecraft Story Mode.command` in Finder. To start it from Terminal instead, run `./scripts/launch.zsh` from the repository folder.

You do not need to run the build before every launch. Build again only after cloning the repository or changing the helper source. Build files are kept in the ignored `build/` folder and are not uploaded to GitHub.

## Set up another Mac

This repository does not download or include the Windows game, Wine, Wine's companion macOS frameworks, or DXVK. You need your own game installation, a Wine 10 bundle with its companion frameworks, and the 32-bit DXVK `d3d9.dll`. The default game location is `~/Downloads/MCSM/Storymode`.

To compile the helpers, install Xcode Command Line Tools and Homebrew `mingw-w64` (the build needs both the 64-bit and 32-bit MinGW compilers):

```sh
xcode-select --install
brew install mingw-w64
```

From the repository folder, copy the example config and open it for editing:

```sh
mkdir -p "$HOME/Library/Application Support/MCSM-Wine"
cp config.example.zsh "$HOME/Library/Application Support/MCSM-Wine/config.zsh"
open -e "$HOME/Library/Application Support/MCSM-Wine/config.zsh"
```

Set `MCSM_GAME_DIR`, `MCSM_WINE_ROOT`, `MCSM_WINE_FRAMEWORKS`, and `MCSM_DXVK_D3D9_DLL` to the local paths. They should point to the folder containing `GameApp.exe`, the Wine bundle containing `bin/wine64`, the frameworks folder containing `libinotify.0.dylib`, and the 32-bit DXVK `d3d9.dll`, respectively. The launcher reads this config automatically.

Then build once and start the game:

```sh
./scripts/build.zsh
./scripts/launch.zsh
```

The launcher creates a separate Wine prefix at `~/Library/Application Support/MCSM-Wine/prefix-dxvk`, installs the proxy and DXVK DLL there, and writes logs and display preferences in `~/Library/Application Support/MCSM-Wine`. It sets Telltale's save-folder name to `Minecraft - Story Mode`.

## Display helpers

- `display-scaler.dylib` keeps the game at the configured 16:9 aspect ratio. **Zoom to Fit** is the default; **Stretch to Fill** is also available in the macOS **Display** menu. Shortcuts: **⌘⇧1** and **⌘⇧2**.
- `window-frame.exe` adds the standard resizable macOS window controls and fullscreen support.
- `d3d9.dll` forwards Direct3D 9 calls to the installed DXVK DLL, preserving the game's requested backbuffer dimensions while using windowed swapchains.

By default, the display helper uses an 800 × 450 (16:9) reference size. Set `MCSM_DISPLAY_WIDTH` and `MCSM_DISPLAY_HEIGHT` in the config file to change it.

## License

The launcher helper code is licensed under the Mozilla Public License 2.0. The game and its assets are not included or redistributed here.
