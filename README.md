# ![speech bubble logo with D-like lettering](res/vrcd-logo-32.png) vrcd

A little companion suite for VRChat to help you track friend activity,
inject metadata into photos, and receive VR/desktop notifications.

It features a server-client architecture, to avoid having multiple connections to VRC APIs.

> [!WARNING]
> Status: Most features present. Stable for daily use; Under active development.
> 
> Otherwise, get ready to frequently pull, upgrade dependencies, and build!

Desktop app features:
- Relatively light app using software rendering; Hardware option available.
- VR friendly UI, with a side bar you fill yourself: pin the views and friends you use most.
- Embed world and player metadata into VRChat photos automatically.
- Strip VRChat and other metadata from VRChat photos.
- VR overlay notifications (XSOverlay/WayVR, OVR Toolkit) and desktop notifications.
- [Drop a Portal](https://dropaport.al/) integration.
- Working "Show in VRChat" button in Linux.

Server features:
- Record incoming VRChat events.
- Event-stream API with 'catch-up' and 'back-fill' actions to know what you missed.

Feel free to join the official [VRCD VRChat group](https://vrc.group/VRCD.7796) (`VRCD.7796`)!

Related projects:
- [vrcd-server-container](https://github.com/ArcaneDisgea/vrcd-server-container) by ArcaneDisgea.

## Desktop App Screenshots

Taken from the mock scenario (see [Mocking and Screenshots](#mocking-and-screenshots)).

### Feed Page

![Feed with event's date, type, user, and detail columns](packaging/flatpak/screenshots/1-main.png)

### Online Page

![List of instances and friends in each of them with status color indicators](packaging/flatpak/screenshots/2-online.png)

### Inbox

![Notification inbox with a friend request, an invite, and a group invite](packaging/flatpak/screenshots/3-inbox.png)

### Stuff

![Gallery section of the user content page](packaging/flatpak/screenshots/4-stuff.png)

### More

![Every view as a square card, the pinned ones marked](packaging/flatpak/screenshots/5-more.png)

### Profile

![Own profile with bio, languages, and join date](packaging/flatpak/screenshots/6-profile.png)

### Friend Profile

![Friend profile with bio, links, location, and languages](packaging/flatpak/screenshots/7-user.png)

### Group

![Group page with description, rules, links, and membership details](packaging/flatpak/screenshots/8-group.png)

## Web Screenshots

![Online list](packaging/flatpak/screenshots/10-web-online.png)

## Installing

See [Compiling](#compiling).

After connecting to the server, the authentication will be forward to the
first connected front-end. After connecting, you should be good to go!

### Linux: pipehelper

The pipehelper subpackage is used to make "Open in VRChat" button work.

To make it work, you need a Windows build of it.

- From Linux, `pipehelper/build.sh` cross-builds
  `pipehelper/vrcd-pipehelper.exe` with LDC and lld-link (no Windows SDK needed).
- On Windows, `dub build :pipehelper` does the same.

Then build the desktop app: it embeds `pipehelper/vrcd-pipehelper.exe` when the
file exists, and writes it to `~/.config/vrcd` when first needed. A copy placed
next to the `vrcd_desktop` executable takes precedence.

No Steam launch options are needed: the desktop app runs the helper with the Proton
build VRChat itself is running under, against the game's prefix, which attaches
it to the wineserver holding the launch pipe.

If the helper is missing, or the IPC attempt fails, the desktop app falls
back to a server-side self-invite.

### Linux: AArch64

An AArch64 AppImage is built alongside the x86_64 one. It is untested.
VRChat runs there as x86_64 Proton under an emulator like FEX. Known caveats:

- "Open in VRChat" finds Proton's wine through `/proc/<pid>/exe` of the game
  process. Under FEX that is likely the FEX interpreter, in which case the
  desktop app falls back to a self-invite.
- Log and Pictures folders come from the Steam library layout
  (`steamapps/compatdata/438100`), assumed unchanged.

# For Developers

## Architecture

```text
             + ~ ~ ~ ~ ~ ~ ~ ~+
             | VRChat servers |
             +~ ~ ~ ~ ~ ~ ~ ~ +
                      ^
          HTTP requests / WS events
                      v
             +----------------+
             | vrcd-server    |
             | - VRC API sync |
             | - Friend state |
             +----------------+
                      ^
                    JSON-L
                      v
          +-----------+-----------+
          v                       v
+-----------------+      +----------------+                +----------+
| vrcd-desktop(s) |      | vrcd-web       | <- HTTP/WS ->  | Browser  |
| - Picture meta  |      | - Serves HTML  |                | - Notifs |
| - Notifications |      | - Same link    |                | - etc. ! |
+-----------------+      +----------------+                +----------+
```

Targets:
- **[Server](server/)**: Stays connected to VRChat's WebSocket 24/7, records events to SQLite, and serves them over TCP.
- **[Desktop](desktop/)**: Connects to the server, watches local VRChat logs, and injects metadata into photos.
- **[Web](web/)**: Connects to the server, and allows you to browse vrcd using a Web browser.

Targets Windows and Linux.

## Compiling

Needs a D compiler with front-end version 2.104 (DMD >=2.104, GDC >=14, LDC >=1.34).

See each component's README for dependencies, configuration, and architecture details.

In short:
- Desktop app needs SDL3, FreeType and HarfBuzz, and optionally SDL3_image and OpenSSL. `dub build :desktop -c static` links SDL3 in, and FreeType and HarfBuzz on Linux. Windows and static builds need `dub run dentrite:deps` once, from `desktop/`.
- Server needs the sqlite library, and optionally OpenSSL. libcurl is loaded at run time by default, and only needed at build time with `dub build :server -c static`.

```bash
# Upgrade dependencies for every subpackage
dub upgrade -s

# Build, test, and run server (might be best to setup config first)
# For more info, see server/README.md
dub test :server
dub build :server
# Will live at ./server/vrcd_server

# Build, test, and run desktop app
# For more info, see desktop/README.md
# Windows or -c static: build SDL3, FreeType and HarfBuzz once
cd desktop && dub run dentrite:deps && cd ..
dub test :desktop
dub build :desktop
# Lives at ./desktop/vrcd_desktop

# Ditto
dub test :web
dub build :web
# Lives at ./web/vrcd_web
```

See [API.md](./API.md) for server-client API details.

### Mocking and Screenshots

The server can serve a fixed scenario instead of VRChat, so the front-ends can
be worked on without a VRChat session, and the same screenshot comes out twice.
The database is in memory and nothing is sent to VRChat: anything that would
change something there answers "Read-only in mock".

```bash
# Every desktop app page as a PNG under ./screenshots/ (builds first, -n skips that)
tools/screenshots.sh
# Only some pages, named or not
tools/screenshots.sh feed inbox groups
# Refresh the README pictures
tools/screenshots.sh -o packaging/flatpak/screenshots 1-main=feed 2-online=online \
    3-inbox=inbox 4-stuff=stuff:gallery 5-more=more 6-profile=profile \
    7-user=user:usr_00000000-0000-4000-8000-000000000001 \
    8-group=group:grp_00000000-0000-4000-8000-0000000000d1

# Click around in a real window, settings are left alone
desktop/vrcd_desktop --mock server/mock/basic.json --log-replay server/mock/basic_log.txt

# The server on its own, listening as configured, for other front-ends
server/vrcd_server --mock server/mock/basic.json
```

Desktop app options for this:
- `--mock FILE`: run the embedded server on a scenario. Default settings, none
  saved, pictures kept out of the disk cache, and the clock frozen at the
  scenario's `now`.
- `--log-replay FILE`: read a VRChat log as new lines once caught up, instead
  of watching the real ones.
- `--page TARGET`: open on a view (`online`, `inbox`, `feed`, `friends`,
  `groups`, `stuff`, `profile`, `rules`, `muted`, `blocked`, `pictures`,
  `tools`, `diagnostics`, `settings`, `more`), a STUFF section
  (`stuff:prints`), `user:ID`, `group:ID` or `announcement:ID`. Without it,
  the first view pinned to the side bar.
- `--screenshot FILE.png`, `--size WxH`, `--screenshot-delay MS`: save one
  frame once caught up, then quit. The window is hidden and drawn at scale 1.
- `--script STEPS`: input played before the screenshot, such as
  `click:300,240;wait:5`. `--help` lists the steps.

Times are drawn in the local time zone, so set `TZ=UTC` for repeatable
pictures (the script does).

The scenario is [server/mock/basic.json](server/mock/basic.json), and its keys
are described at the top of
[server/source/server/mock.d](server/source/server/mock.d). In short: VRChat's
own shapes for `self`, `friends`, `users`, `notifications`, `groups`,
`moderations`, `files`, `prints` and `inventory`, plus `events` at offsets from
`now` (`"at": "-5m"` is history, `"+10s"` arrives live). Pictures are
`server/mock/images/<file id>.png`, linked from the data by VRChat image URLs.
They are drawn as SVG in `server/mock/art/`. After changing one, run
`tools/mock-images.sh` (needs `rsvg-convert`).

[server/mock/signin.json](server/mock/signin.json) is a scenario with nothing
but a delegated sign-in (`signIn`): credentials, then a 2FA code. It refuses
the password `wrong` and any code that is not six digits, so the retry errors
show too.

### Packaging

```bash
./packaging/package-appimage.sh   # desktop AppImage, with the server, host arch
./packaging/package-deb.sh all    # desktop and server .deb
./packaging/package-deb.sh --static server # Package server as static build
```

On Windows, in PowerShell (no MSYS2 or Git Bash needed):

```powershell
powershell -executionpolicy bypass packaging/fetch-deps-windows.ps1   # Fetches SDL3, libcurl, builds sqlite3, FreeType, HarfBuzz
powershell -executionpolicy bypass packaging/package-windows.ps1      # Zips desktop and server
```

The first script downloads the DLLs the two binaries load at run time, since
Windows ships none of them, compiles the sqlite3 amalgamation into
`sqlite3.lib` for the server to link against, and has dentrite's
`tools/deps.d` build static FreeType and HarfBuzz into `deps/` in
dentrite's dub package folder, beside the `SDL3.lib` it links. The builds need
Visual Studio Build Tools with the C++ workload and are found through
`vswhere`, so a plain PowerShell prompt is enough. Having run it once, a plain
`dub build :desktop` works too.

`sqlite3.lib` is dropped in the repository root, not under `packaging/deps/`,
because that is where the linker looks: `pragma(lib, "sqlite3")` becomes
`/DEFAULTLIB:sqlite3`, and after `/LIBPATH` and `LIB` the linker falls back to
the working directory, which is wherever `dub` was invoked. Having run the fetch
script once, a plain `dub build :server` from the root works too.

The zips are self-contained: the desktop app carries SDL3, SDL3_image and AccessKit,
and the server carries libcurl (`sqlite3` is linked in). The desktop zip also
carries the server and its libcurl, for "Use local server". libcurl comes from
curl.se and is built against the Windows certificate store, so no CA bundle is
shipped with it. The pipe helper is not in the desktop zip, because talking to
VRChat's launch pipe is in-process on Windows.

### Issues

- Using LDC 1.41 on Windows will lead to compiling issues: undefined PAGESIZE in core.thread.fiber

# Contributing

I'm unsure how I want to handle contributions at this moment, sorry.

However, feel free to submit bugs in Issues and feature suggestions in Discussions, thanks.
It is apprciated.

# Disclaimer

This software is provided as-is without any warranty and is not affiliated with VRChat.

VRCD does not modify the game client in any shape, nor does it reflect the views
or opinions of VRChat. It is only an external tool using the VRChat API.

Users are still responsible for complying with VRChat's Terms of Service.

VRChat is copyrighted work of VRChat Inc.

# License

All components are licensed BSD-3-Clause-Clear.
