---
icon: lucide/apple
---

# macOS App

Downtify has a desktop shell for macOS: a normal `.app` with its own window, icon and Dock entry. It runs the same server and the same web interface on your Mac, so no Docker and no browser tab are needed.

::: info Built on your Mac
There is no download for it. You build the app from this repository on the Mac you want to run it on (`macos/build.sh`). The app is signed locally (ad-hoc), which is enough to open it on that Mac; it is not notarized for other Macs.
:::

## What the app does

- Starts the Downtify server from inside the app bundle, on **127.0.0.1** (this Mac only), with its port from **Settings → Server** (default `8000`).
- Shows the full web interface in a native window — every page, the player, settings and the mobile-app pairing work as in the browser.
- Stops the server when you quit the app (or close the window).
- Opens links to other sites (Spotify, YouTube, Bandcamp, buy links) in your default browser.
- Saves downloads — CSV exports, backups, M3U files, diagnostics — to your **Downloads** folder and shows the file in Finder.
- File pickers work: upload `cookies.txt`, cover art, backups and so on straight from the app.
- Remembers the window's size and position.
- Carries its own `ffmpeg` and `ffprobe`: downloads and transcoding work without Homebrew or any other install.

## Sign-in

The app opens **straight on the home page**: there is no password. While it listens on 127.0.0.1 only, the app starts the server with `DOWNTIFY_DISABLE_AUTH=true` (see [Users & Sign-in](users.md#turning-accounts-off)), so accounts and the sign-in page are off.

Start it with `DOWNTIFY_DISABLE_AUTH=false` to get the sign-in page back (`admin` / `downtify` on a new install):

```bash
open -a Downtify --env DOWNTIFY_DISABLE_AUTH=false
```

## Data folders

| What                    | Where                                         |
| ----------------------- | --------------------------------------------- |
| Database and settings   | `~/Library/Application Support/Downtify`      |
| Downloaded music        | `~/Music/Downtify`                            |
| Server log              | `~/Library/Logs/Downtify/server.log`          |

`DATABASE_DIR`, `DOWNLOAD_DIR` and the other [environment variables](../getting-started/environment-variables.md) work as usual when they are set at launch (see below); otherwise the app uses the folders above.

## Requirements

- macOS 13 (Ventura) or later, on the Mac that runs the app.
- Xcode Command Line Tools: `xcode-select --install` (for `clang`, `iconutil`, `codesign`).
- Node.js and npm (to build the web interface).
- Python 3.11 to 3.14 (`python3`).
- `deno` is optional; yt-dlp uses it for some YouTube formats: `brew install deno`.

`ffmpeg` and `ffprobe` are already in the app (see [Build and open it](#build-and-open-it)); you do not need to install them. The app's `Contents/Resources/bin` folder is first in the server's `PATH`, and Homebrew's folders (`/opt/homebrew/bin`, `/usr/local/bin`) come after it, so tools installed with Homebrew (`deno`) are found even though Finder starts apps with a short `PATH`.

## Build and open it

From the repository root:

```bash
./macos/build.sh
open macos/build/Downtify.app
```

`make mac-app` runs the same script. It builds the web interface, installs the Python dependencies into a virtualenv inside the bundle (from `requirements.txt`), copies the server and the interface into the app, downloads static `ffmpeg` and `ffprobe` builds for this Mac's processor (from ffmpeg.martin-riedl.de, signed builds), rounds the icon to the macOS shape, compiles the native shell (Objective-C) and signs the app locally. The downloaded tools are kept under `macos/build/.cache`, so later builds do not download them again. Then drag `macos/build/Downtify.app` to **Applications** if you like; it runs from anywhere.

Options:

- `macos/build.sh --clean` — build the app from nothing (reinstalls the Python packages).
- `macos/build.sh --skip-web` — reuse the existing `frontend/dist` instead of rebuilding it.
- `PYTHON=/path/to/python3 macos/build.sh` — pick the Python that creates the virtualenv.

The first start takes a few seconds while the server opens its database. After an update of the repository, run `./macos/build.sh` again to refresh the app.

## Changing the port

The port is **Settings → Server → Port** (admins). **Save and restart** restarts the server on the new port, and the app follows it: the window reloads on the new address. The port is remembered across launches, so bookmarks and pairings stay valid.

If the app cannot reach the server, it shows the reason and the path of the log file, with a **Show Log** button.

## Phones and other devices

By default the app listens on **127.0.0.1** only: nothing on your network can reach it. To let phones or other computers connect (mobile apps, Subsonic apps, the web page from another device), start it with `HOST=0.0.0.0`:

```bash
open -a Downtify --env HOST=0.0.0.0
```

Quit the app first if it is already running; `open` then starts a new instance with that variable. You can also start the app's binary directly, which inherits your shell's environment:

```bash
HOST=0.0.0.0 /Applications/Downtify.app/Contents/MacOS/Downtify
```

When the app is reachable from the network, the sign-in page is on (the automatic no-sign-in setting only applies while it listens on 127.0.0.1). Sign in as `admin` / `downtify` first and change the password. On a network you trust, add `--env DOWNTIFY_DISABLE_AUTH=true` to keep no sign-in.

Only a Mac that is on your own network should listen on all addresses. See [Mobile apps](mobile-apps.md) for pairing and [Server Settings](server.md) for the port.

## Limitations

- **This Mac only.** The app bundles a virtualenv built for the Mac's Python and processor; build it on the Mac where you run it. Moving the `.app` to another Mac with the same setup usually works, but it is not a universal build.
- **Not notarized.** Apple's Gatekeeper blocks an app downloaded from the internet that is not signed with a Developer ID and notarized. A locally built app has no such problem. To share a build, sign it with a Developer ID certificate (`codesign`) and notarize it (`notarytool`), then staple the ticket.
- **English-only shell.** The window, menus and alerts of the app are in English; the interface inside is in every [language](internationalization.md) the web app has.
- **No login item.** Add the app under **System Settings → General → Login Items** if it should start when you sign in.
