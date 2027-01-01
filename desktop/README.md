# vrcd Desktop

VRChat event viewer, log watcher, and screenshot metadata tool. Connects to the vrcd server for live events and monitors local VRChat logs. Built on [dentrite](https://github.com/dd86k/dentrite), a retained UI on SDL3, drawn in software unless `--gl` is given.

## Usage

```
vrcd_desktop [options]
  -h, --host      Server host
  -p, --port      Server port
  -s, --secret    API secret
      --since     Catch up from event ID (0 = all)
  -v, --verbose   Trace logging, on Windows to the console it was started from
  -L, --log-file  Append the log to this file instead of the day's file
      --gl        Draw with OpenGL 3.3 (default: software)
      --tray      System tray icon, closing the window hides it
      --theme     Theme file to use instead of the built-in one, Ctrl+R reloads it
      --mock      Run on a scenario file, without VRChat (see below)
```

`--host`, `--port` and `--secret` override the active connection profile.
For `--mock`, `--log-replay`, `--page`, `--size`, `--script` and
`--screenshot`, see [Mocking and Screenshots](../README.md#mocking-and-screenshots).

Settings are persisted to `~/.config/vrcd/settings.json` (Linux) or `%APPDATA%/vrcd/settings.json` (Windows),
the event cursor of each connection profile included, so a restart catches up from where it left off.

The tray icon is off by default. `--tray` turns it on for one run, and
Settings > PREFERENCES turns it on for good. On Linux it needs GTK 3 and
libayatana-appindicator3 (or libappindicator3), and on GNOME the AppIndicator
extension.

### Side bar

The side bar holds what you pin to it, and scrolls when it is full. MORE lists
every view: press a card to open it, press its pin or drag it onto the bar to
pin it. Drag on the bar to change the order. A friend is pinned from their
pane, which then opens from the bar beside any view. STATUS opens yours the
same way.

A right click on a pin, or the menu key, moves it or takes it off without
dragging.

### Shortcuts

| Key | Action |
|---|---|
| Ctrl+1 to Ctrl+9 | Press that pin, from the top |
| Ctrl+0 | MORE |
| Ctrl+F | Search the view, or friends where there is nothing to search |
| Escape | Close the pane. In a text box, clear or leave it |
| Alt+Up, Alt+Down | Move the focused pin |
| Tab, Shift+Tab | Next and previous control |

### Accessibility

Settings > PREFERENCES > Appearance has the font and text size, a UI scale for
everything else (read at startup), high contrast, and names under the inbox
action icons. High contrast edits the built-in theme, so it does nothing with
`--theme`. Screen readers need AccessKit, see Requirements.

The app opens on the first view pinned.

### "Open in VRChat"

OPEN, in the pane of a friend or an instance, asks a *running* VRChat client to
join an instance directly, by writing a `vrchat://launch?...` URI to VRChat's
`VRChatURLLaunchPipe` named pipe (a seamless in-client transition, no invite
notification). When VRChat is not running, the game is launched into the
instance instead.

On Windows this works out of the box. On Linux the pipe lives in the game's
wineserver, which runs inside a pressure-vessel container, so the write has
to come from a Wine process attached to that same wineserver. Only one extra
piece is needed for that: a Windows build of `vrcd-pipehelper.exe` (the
`pipehelper` subpackage, cross-built from Linux with `pipehelper/build.sh`).
The desktop app embeds it when built after it, and writes it to `~/.config/vrcd/`
before running it, since Wine needs a file. A copy next to the `vrcd_desktop` binary
takes precedence. The AppImage and .deb packages embed it.

No Steam launch options are involved. A wineserver's socket directory
(`/tmp/.wine-<uid>/server-<dev>-<inode>`) is shared with the host, so Wine
started on this side against the game's prefix attaches to the running
wineserver rather than starting its own, and finds the pipe there. The
app reads the prefix and the exact Proton build the game runs under from
`/proc/<pid>` (`environ` and `exe`), so the Proton version does not have to
be configured and cannot drift out of sync.

Earlier versions instead ran the helper inside the container through Steam's
launcher service, which needed `STEAM_COMPAT_LAUNCHER_SERVICE=proton` in the
game's launch options. That option makes Proton wrap the game's own Wine
process in `steam-runtime-launcher-service`, which breaks VRChat's video
players (they resolve URLs by spawning `yt-dlp.exe`), so it is no longer
used. If you still have it in your launch options, remove it.

If the helper is missing, or the IPC attempt fails, the app falls back to
a server-side self-invite (`POST /invite/myself/to/{location}`), which is
also available directly with SELF-INVITE.


## Architecture

```
+--------------------+    +------------------------------------+
| Network Thread     +-+  | Main Thread                        |
+--------------------+ |  |                                    |
                       +--->MessageQueue -> Link.pump -> views |
+--------------------+ |  | (mutex)        (signals)           |
| Log Watcher Thread +-+  |                                    |
+--------------------+    +------------------------------------+
```

- **Main thread** -- dentrite's loop. A frame is drawn only when something on screen changed.
- **Network thread** -- blocking receive from the server, pushes JSON-L messages to the queue and wakes the loop with an SDL event
- **Log watcher thread** -- polls VRChat's `output_log.txt` every second, putting what it reads into the same queue

Each frame starts with `Link.pump`, which drains the queue and sets the link's
signals in one batch. The views are built once and read those signals, so only
what depends on a signal that moved is laid out and drawn again.

## Modules

| Module | Purpose |
|--------|---------|
| `main.d` | Options, logging, the window and its loop |
| `link.d` | Link to vrcd-server: settings, connection, log watcher, and the signals the views read |
| `views.d` | The side bar, the views and their panes, MORE, and the sign-in dialogs |
| `bar.d`, `tile.d` | What is pinned to the side bar, and the tile that can be dragged onto it |
| `vrcd.theme` | Built-in theme |
| `access.d` | Status shapes, and what only screen readers hear |
| `fonts.d`, `fontpref.d` | Font files on the system, and the font and contrast settings |
| `faces.d`, `imagedisk.d` | Profile pictures, and pictures kept on disk across restarts |
| `tray.d`, `logring.d` | Tray icon, and the log lines Diagnostics shows |
| `connection.d`, `stream.d`, `embedded.d` | JSON-L connection over TCP, TLS, or a pipe to an embedded vrcd-server |
| `state.d` | Message queue and the types the connection, link and views share |
| `profiles.d`, `groups.d`, `content.d`, `inbox.d`, `feeddetail.d` | Profiles, groups, STUFF, inbox and feed entries as vrcd-server hands them out |
| `settings.d`, `config.d`, `directories.d` | Settings file, and the VRChat and Steam folders |
| `logwatcher.d` | VRChat log watcher: players, locations, pictures taken |
| `png.d` | PNG metadata reading, writing and stripping |
| `notifications.d` | VR notifications: XSOverlay and WayVR (UDP), OVR Toolkit (WebSocket, Windows), `notify-send` (Linux) |
| `ytdlp.d`, `utils.d` | VRChat's bundled yt-dlp, and system helpers |

Log directories:
- **Windows:** `%LOCALAPPDATA%Low\VRChat\VRChat`
- **Linux:** `~/.steam/steam/steamapps/compatdata/438100/pfx/drive_c/users/steamuser/AppData/LocalLow/VRChat/VRChat`

## Requirements

- **OS:** Linux (Ubuntu 25.04 or newer / equivalent) or Windows 10+
- **SDL3:** 3.2.0 or newer
- **FreeType** and **HarfBuzz**
- **SDL3_image** (optional): pictures other than PNG. Loaded at run time when present
- **AccessKit** (optional): screen readers, `libaccesskit.so` or `accesskit.dll` from accesskit-c 0.23.2. Loaded at run
  time when present, `DENTRITE_ACCESSKIT` names the file if it is elsewhere. Every package
  but the AArch64 AppImage carries it, upstream has no Linux build for that
- **DMD**, **GDC**, or **LDC** (D compiler) and **DUB** for building

Fonts are looked for in a `fonts` folder beside the binary first, then in the
system's. For Unicode coverage outside Latin/Greek/Cyrillic (Thai, Arabic, CJK,
etc.), install the matching Noto fonts:

```bash
# Debian/Ubuntu, but they likely already have them
sudo apt install fonts-noto fonts-noto-cjk
```

Or put them in that `fonts` folder (any platform): `NotoSans-Regular.ttf`, `NotoSansThai-Regular.ttf`, `NotoSansArabic-Regular.ttf`, `NotoSansHebrew-Regular.ttf`, `NotoSansDevanagari-Regular.ttf`, `NotoSansCJK-Regular.ttc`, `NotoColorEmoji.ttf`.

## Dependencies

Pulled by DUB when building:

| Package | Purpose |
|---------|---------|
| `dentrite` | UI: SDL3 platform, software and OpenGL 3.3 renderers, FreeType and HarfBuzz text |
| `bindbc-sdl` | SDL3 bindings, for the events the threads wake the loop with |
| `ddlogger` | Logging |

System packages:

| | Build | Run |
|---|---|---|
| Ubuntu | `libsdl3-dev`, `libfreetype-dev`, `libharfbuzz-dev` | `libsdl3-0`, `libfreetype6`, `libharfbuzz0b` |
| Alpine | `sdl3-dev`, `freetype-dev`, `harfbuzz-dev` | `sdl3`, `freetype`, `harfbuzz` |

Under `-c static` none of the three are needed on Linux, see below. On Windows, dentrite
links from its `deps` folder and puts the DLLs there beside the binary.
`dub run dentrite:deps` fills it, see [Building](#building), and so does
`packaging/fetch-deps-windows.ps1`.

OpenSSL 3.x shared libraries (`libssl.so.3`, `libcrypto.so.3`) are loaded dynamically at run time for TLS support. They are not a build dependency.

## Building

On Windows, or for `-c static`, build SDL3, FreeType and HarfBuzz first:

```bash
cd desktop && dub run dentrite:deps && cd ..
```

Once is enough until the dentrite version in `dub.sdl` changes. It has to run from
`desktop/`, since the root package does not use dentrite. It needs CMake and a C++
compiler (Visual Studio Build Tools on Windows), and on Linux SDL's
[development packages](https://wiki.libsdl.org/SDL3/README-linux).

```bash
dub build :desktop              # SDL3 as a shared library (default)
dub build :desktop -c static    # SDL3 linked in, and FreeType and HarfBuzz on Linux
dub test :desktop
```

| Configuration | SDL3 | Notes |
|---------------|------|-------|
| `application` (default) | shared library | Updated with the rest of the system |
| `static` | linked in | For hosts with no SDL3 new enough, or a self-contained binary. Needs `dub run dentrite:deps`, see above. On Linux, FreeType and HarfBuzz are linked in too |

Which one a build used is logged at startup as `SDL3 binding: dynamic` or `SDL3 binding: static`.

> **Note:** If you get linking issues on Windows, try with LDC: `--compiler=ldc2`
