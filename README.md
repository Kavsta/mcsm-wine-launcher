# Minecraft: Story Mode launcher for macOS

This repository contains the macOS Wine launcher and small display helpers for the Windows version of Minecraft: Story Mode. It does not include the game, game assets, saves, Wine, or DXVK.

## Start the game

After building the helpers once, start the game by double-clicking:

`launchers/Play Minecraft Story Mode.command`

You can also launch it from Terminal in the repository folder:

```sh
./scripts/launch.zsh
```

If you have just cloned the repository, or changed the helper source, build the helpers first:

```sh
./scripts/build.zsh
```

The build output goes into the ignored `build/` folder. You do not need to build again every time you start the game.

## Requirements and setup

- macOS with Xcode Command Line Tools (`xcrun clang`).
- Homebrew `mingw-w64`, which supplies both `x86_64-w64-mingw32-gcc` and `i686-w64-mingw32-gcc` (`brew install mingw-w64`).
- The existing Wine 10 bundle, its companion macOS frameworks, and the 32-bit DXVK `d3d9.dll`.
- Your own Windows game installation. The default location is `~/Downloads/MCSM/Storymode`.

The launcher defaults to the Wine and DXVK locations used on the original setup Mac. If those locations or the game folder differ, copy `config.example.zsh` to `~/Library/Application Support/MCSM-Wine/config.zsh` and edit the paths. Create the `MCSM-Wine` folder first if needed.

The launcher creates a separate Wine prefix at `~/Library/Application Support/MCSM-Wine/prefix-dxvk`, installs the proxy and DXVK DLL there, and writes logs and display preferences in `~/Library/Application Support/MCSM-Wine`. It sets Telltale's save-folder name to `Minecraft - Story Mode`.

## Display helpers

- `display-scaler.dylib` keeps the game at the configured 16:9 aspect ratio. **Zoom to Fit** is the default; **Stretch to Fill** is also available in the macOS **Display** menu. Shortcuts: **⌘⇧1** and **⌘⇧2**.
- `window-frame.exe` adds the standard resizable macOS window controls and fullscreen support.
- `d3d9.dll` forwards Direct3D 9 calls to the installed DXVK DLL, preserving the game's requested backbuffer dimensions while using windowed swapchains.

By default, the display helper uses an 800 × 450 (16:9) reference size. Set `MCSM_DISPLAY_WIDTH` and `MCSM_DISPLAY_HEIGHT` in the config file to change it.

## License

The launcher helper code is licensed under the Mozilla Public License 2.0. The game and its assets are not included or redistributed here.
