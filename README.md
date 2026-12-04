# PaneLaunch

An independent macOS launcher for separate Claude Desktop profiles, with optional per-window proxies.

Each window can retain its own login. Add, rename, remove, or restore windows in the launcher. The official desktop client must already be installed. PaneLaunch uses the installed app for the main window and creates local app copies for additional windows. The PaneLaunch package contains only the launcher and its helper.

## Install

Download the installer from [GitHub Releases](https://github.com/hellojeffwu/panelaunch/releases). On an Apple silicon Mac running macOS 13 or later, open the PaneLaunch installer (`.pkg`). Follow the macOS Installer prompts to install PaneLaunch in Applications. If you have the installer disk image (`.dmg`), open it first and double-click the package inside. Install the official Claude Desktop app separately.

## Use

1. Open PaneLaunch and create a window.
2. Open that window and sign in through the official desktop app.
3. If a sign-in link opens the wrong window, enable **Choose a window for sign-in links** before signing in, then select the intended window in PaneLaunch.

Open a window’s **More Options → Advanced Settings** to set a proxy. HTTP, HTTPS, and SOCKS5 are supported, with optional username and password authentication. Credentials are kept in the macOS Keychain. Changes take effect the next time the corresponding desktop window launches.

**Remove Window** offers a choice to keep the window’s data for restoration or move the local data of an independent, stopped window to Trash.

## Build

Authorized builds require Apple Command Line Tools and macOS 13 or later.

```sh
./build.sh
```

The script produces `PaneLaunch.app` with an ad-hoc signature for local use. Run `./build-installer.sh` to create the guided installer and its disk image in `dist/`. These local builds require Developer ID signing and Apple notarization for standard distribution to other Macs.

## Source and permission

PaneLaunch is source-available. Individuals can download and run official releases free of charge for personal, noncommercial use. You can share a link to the original repository or release.

Commercial use, building from source, modification, and redistribution require prior written permission, subject to applicable law and GitHub's platform rights. Authorized redistributions must retain the copyright and license notices, credit PaneLaunch, and link to the original repository. See [LICENSE](LICENSE) and contact the repository owner to request permission.
