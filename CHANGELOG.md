# CHANGELOG

Changelog file for vrcd with newest tags first.

Rules:
- Separated by component: Desktop, Server, Web, Packaging, and API.
- Keep things simple and easy to read, long technical topics best left in source.
- Better to keep entries closest to the actual intent: "Server supports standard I/O"
  is clearer than "Client can start server" (37b843ed1d2d4bca6011a69dcb5e64fa581cf235).

## Unreleased

### Desktop

- Renames OTHER to TOOLS. Existing pins carry over.

## v0.7.0

Desktop redesign around a side bar you fill yourself, screen reader support,
keyboard shortcuts, per-user history, and automatic claiming of inventory
bundles.

The client is now called the desktop app, and its packages are renamed to match.

### Desktop

- The client is now the desktop app: `:desktop` subpackage, `vrcd_desktop`
  binary.
- `-c static` also links FreeType and HarfBuzz in on Linux.
- Friend panes show HISTORY: time spent together, last online and offline,
  and their last places.
- Removes the hints under the TOOLS lists.
- The feed no longer slides under you while scrolled down the newest page. It
  follows new events again once back at the top.
- ONLINE lists instances by world name, so the list no longer reshuffles and
  jumps on every update.
- A side bar you fill yourself replaces the buttons across the top. MORE lists
  every view as a square card. Its pin puts it on the bar, dragging does too.
  Dragging on the bar changes the order. Friends can be pinned from their pane.
- The sections of TOOLS are views of their own: Friends, Muted, Blocked, Groups,
  Rules, Pictures, Other and Diagnostics.
- STATUS on the bar opens your status beside any view.
- CLEAR empties the status message box.
- Opens on the first view pinned to the bar.
- The status bar shows only while not live.
- An unrelated error no longer fails a status change, self-invite or pairing
  still waiting on its answer.
- ONLINE has larger instance headings with their counts underneath, and friend
  rows show the name over the status. Same rows in Friends.
- Pictures, Other and Diagnostics rows have their text on the left and a small
  button on the right. Pictures shows where its folders are.
- Fixes Pictures and Settings running off their panels in a narrow window.
- Works with screen readers through AccessKit, which every
  package but the AArch64 AppImage carries. Connection changes, new
  notifications and the outcome of actions are read out.
- Each status has a shape as well as a colour: disc for Online, triangle for Join
  Me, diamond for Ask Me, square for Busy, ring for Offline.
- Shortcuts: Ctrl+1 to Ctrl+9 open the pins, Ctrl+0 MORE, Ctrl+F searches, Escape
  closes the pane.
- Pins have a menu to move them or take them off, and move with Alt+Up and
  Alt+Down.
- Brighter grey text. Settings has high contrast, a UI scale, and names under the
  inbox action icons.
- Fixes the picked font and text size not being saved.
- Status changes in the feed show their status mark again.
- Closing the app or switching server no longer hangs on one that does not
  answer, and is quicker otherwise.
- Gives up on connecting to a server after 10 seconds.

### Server

- Claims inventory bundles (drops, gifts) as they arrive. A bundle whose claim
  failed is not tried again. `--no-auto-claim` or `auto_claim = false` turns it
  off.
- Reads one person's history out of the event log.
- Stores your own location moves, for time spent together.
- World names looked up for an event are now stored with it, so they no longer
  go missing when the feed is replayed.
- Reads VRChat's rate limit headers over HTTP/2, `Retry-After` included. They
  were silently ignored.
- Gives up on a VRChat WebSocket connection attempt after 30 seconds.
- Shuts down faster.

### Web

- Each status has the shape it has in the desktop app, as well as a colour.
- Fixes friend rows and profiles not showing their status dot.
- ONLINE lists instances by world name instead of in no particular order.
- No longer needs libmicrohttpd.
- WebSockets are same-origin only. A reverse proxy has to pass the original
  `Host`, port included, or live updates never connect. For nginx:
  `proxy_set_header Host $http_host;`
- Removes the hints under the TOOLS lists.
- Profile panes show HISTORY: time spent together, last online and offline,
  and their last places.
- A status change, self-invite or notification answer that vrcd-server refuses
  (rate limited, for one) says so. The buttons no longer stay stuck.

### Packaging

- The amd64 .deb carries AccessKit, for screen readers.
- `vrcd-client` packages are now `vrcd-desktop`. The .deb replaces
  `vrcd-client`.

### API

- Protocol version 26: any request takes a `request_id`, sent back on its
  answers and errors.
- Protocol version 25: user history (`get_user_history`, `user_history`),
  and your own location moves are stored as `user-location`.

## v0.6.0

New client front-end on dentrite, profile editing in the client, group admin
tools, and user notes.

dentrite is a signal-driven, hybrid retained-mode UI library for D with proper
widgets, AccessKit for accessbility, dead accent keys, and only redraws on
screen when necessary.

### Client

- New front-end on dentrite. A frame is only drawn when something on screen
  changed, so an idle client costs next to nothing.
- Text is drawn with FreeType and HarfBuzz, which the client now needs in
  place of SDL3_ttf.
- Font picker in Settings.
- Edit your bio, links, pronouns and languages from PROFILE.
- Feed columns can be resized and hidden, and are remembered.
- Values in a pane can be copied.
- TOOLS > DIAGNOSTICS shows the log since launch, limited to 1000 lines.
- The sign-in prompt can be put aside with LATER and brought back from
  Settings, leaving it for another front-end to answer.
- `--gl` draws with OpenGL 3.3 (software by default), replacing `--hardware`.
- `--theme` loads a theme file, Ctrl+R to reloads.
- `--debug` offers fake notifications under TOOLS, like the web front-end.
- `--page` can open an announcement, and `--script` plays input before
  `--screenshot`.
- Removes `--cli` and `--version`, which did nothing.
- BOOP BACK offers your uploaded emoji again, and exclusive ones.
- Group admin (ADMIN on a group you moderate): answer join requests, search
  members, give and take roles, kick, ban and unban, and read the audit log.
- Add or edit your private note on someone from their profile. The note is
  VRChat's, so it also shows in-game.

### Server

- Answering a notification before the server has signed in to VRChat reports
  the failure instead of leaving the notification waiting.
- Mock scenarios can ask for a sign-in (`signIn`).
- Boops can be sent with an exclusive emoji.
- Group admin: join requests, members, bans and the audit log, a page at a
  time, and the actions on them.
- Mock scenarios can carry a group's admin lists (`groupAdmin`).
- Writes your private note on a user to VRChat and tells every front-end.

### Web

- Friends and Friends+ instances are no longer labelled the wrong way round.
- BOOP BACK offers exclusive emoji.
- Group admin, same as the client.
- Instance panes show the world: picture, author, description, and a link to
  its page on vrchat.com. A print opens its world the same way.
- Add or edit your private note on someone from their profile.

### API

- Protocol version 21: `notification_action` takes `inventory_item_id` on a
  `boop`.
- Protocol version 22: group admin (`get_group_admin`, `group_admin`), and
  `group` carries the group's roles and your permissions.
- Protocol version 23: `world` carries the world's details (author,
  description, picture) and `success`.
- Protocol version 24: user notes (`set_note`, `set_note_result`,
  `user_note`).

### Packaging

- Windows builds FreeType and HarfBuzz into the client, SDL3_ttf is gone.
- The Linux client embeds the pipe helper used to open instances in VRChat
  under Proton, when it was built.
- Flatpak, AppImage and Debian packages follow the new client.

## v0.5.0

User notification promotion rules, improved yt-dlp toggle, new theme, better
notification layouts, and world rejoin option in PROFILE.

### Client

- Notification rules (TOOLS): get a notification for events VRChat does not
  notify about, like an unfriend or a friend coming online. A rule can be
  narrowed to some friends or a status, and quieted after firing.
- "Notify When Online" on a friend's profile.
- Text falls back to other fonts for characters the main one lacks, emoji
  included.
- Smoother thumbnails, and text is drawn faster.
- Folders and links are opened through SDL.
- Disabling yt-dlp should now last across world loads.
- No more join/leave notifications for yourself.
- Groups (TOOLS > Groups): see your groups, represent one, choose who sees
  you in it, toggle announcements, join or leave. A group notification opens
  its group.
- Group announcements can be read in full, from the group's page or from the
  announcement in the inbox.
- New theme. Text fields no longer blend into the background, and empty ones
  show a hint.
- Feed filters: All On and All Off moved to the top, and Close is visible
  again at the bottom.
- Optional system tray icon (`--tray`, or Settings > Window).
- "Friend Update" is hidden from the feed by default. Status changes show the
  new status as a badge.
- Inbox: a friend request shows who sent it inline, and other senders are
  links to their profile or group.
- Inbox: the tab badge counts unread notifications, cleared on viewing.
- Inbox: newest or oldest first, remembered.
- Send or cancel a friend request from a stranger's profile.
- Rejoin your last instance from your own profile, even after VRChat closed.
- Feed: credit and image update events have their own filters, and queue,
  badge and instance closure events show their details.
- Adds `--mock`, `--log-replay` and `--screenshot` for testing without VRChat.

### Server

- Turns events matching the notification rules into notifications, kept in
  the inbox.
- New "status-change" event when a friend changes their status or status
  message.
- Fix a location change being dropped from the log when the same update also
  changed an avatar or profile.
- Member-side group actions, and a group list kept current from group events.
- Serves a group's current announcement.
- Notifications made by rules survive a restart.
- Sends and cancels friend requests.
- Remembers your last instance across restarts.
- Adds a `--mock` option that serves a scenario file without VRChat.

### Web

- Notification rules (TOOLS > RULES), and NOTIFY WHEN ONLINE on a friend.
- Browser alerts for rule notifications while the page is open (needs HTTPS).
- Groups (TOOLS > GROUPS), same as the client.
- Group announcements can be read in full, same as the client.
- ADD FRIEND and CANCEL REQUEST on a stranger's pane.
- Rejoin your last instance from the PROFILE tab.

### Packaging

- The AppImage ships AppStream metadata.
- The pipehelper is cross-built from Linux, so the AppImage bundles it and it
  is available as its own download.
- AArch64 AppImage (untested).

### API

- Protocol version 15: notification rules (`get_promotions`, `set_promotions`,
  `promotions`), and `vrcd.promoted` entries in the inbox.
- Protocol version 16: `set_promotions` takes a `request_id`.
- Protocol version 17: `status-change` event, rules take `statuses`.
- Protocol version 18: groups (`get_groups`, `get_group`, `group_action`,
  `groups`).
- Protocol version 19: `get_group_announcement`.
- Protocol version 20: `friend_request`, `friend_request_result`.
- `self` carries `lastLocation` and `lastWorldName`.

## v0.4.1

### Web

- Fixed the page failing to load (`card is not defined`).

## v0.4.0

### Client

- A missing SDL3 is now reported: a message box on Windows, stderr on Linux.
- Errors are printed to the console. `--verbose` prints everything there,
  starting with where the log file is.
- Notifications tab shows how many are pending.
- Boops can be answered with a boop, optionally with an emoji (built-in or
  uploaded).
- Supports high-DPI displays.
- The "Open in VRChat" button shows an activity indicator.
- On Windows, the "Open in VRChat" button no longer blocks the UI.
- No more join/leave notifications for the people already in a room you enter
  or leave.

### Server

- Can send a boop in reply to one.

### Web

- Boops can be answered with a boop, optionally with an emoji (built-in or
  uploaded).

### API

- Protocol version 14: `notification_action` takes `boop`.

## v0.3.0

### Client

- Now uses SDL3.
- Can run its own server, so setting one up separately is optional.
- Windows zip, AppImage and Flatpak now carry the server for this.
- Save multiple server connections and switch between them.
- New PROFILE tab, and profiles can be opened for anyone, friend or not.
- Stickers and emoji are split between your uploads and the exclusive ones
  VRChat gave you.
- STUFF items can be downloaded as the original image to your Downloads folder.
- Window icon now shows up when launched from a menu or installed.
- Fix a crash when the server connection drops (Linux).

### Server

- Fix the VRChat connection dropping every two minutes while no events arrive.
- Reconnects to VRChat faster (2 seconds instead of 30).
- Friend state is refreshed every 30 minutes instead of every 2 hours, and
  after a long disconnect.
- A sign-in prompt left unanswered no longer stops the server; it asks again.
- Supports communicating over standard I/O (`--stdio`).
- Import friend history from a VRCX database (`--import-vrcx`). Only the time
  vrcd was not recording is filled in, and an import can be undone
  (`imports` command, `--undo-import`).
- Fix a crash when a client or VRChat disconnects mid-transfer (Linux).

### Web

- Stickers and emoji are split the same way as in the client.
- DOWNLOAD button on STUFF items.
- Sessions stay signed in while the page is in use, fixing pictures going
  blank after 12 hours.
- Guard against a browser disconnect crashing vrcd-web on some platforms.

### Packaging

- The client .deb recommends vrcd-server.

### API

- APIv9: `catch_up` accepts a `limit`, so new setups aren't flooded on first sync.
- APIv10: The server keeps the notification inbox, so notifications that
  arrived while no client was open still show up.
- APIv11: `get_inventory` can filter by item type and flag.
- APIv12: Events are ordered by time rather than by ID; `catch_up` takes an
  `epoch`, and clients get `events_reset` when history was rewritten.
- APIv13: Imports (`import_begin`, `import_events`, `import_end`,
  `import_abort`, `get_imports`, `import_undo`).
- `auth_cancelled`: Sent when a sign-in prompt expires unanswered, so clients
  can take it down before the server asks again.
- `get_stats` includes the database path (`db_path`).

## v0.2.0

Way too many things changed to list.

New things:
 - Web subpackage: Useful for mobile!
	- Friend list, muted/blocked management, profile viewing and editing
	- Notification inbox
	- Status setting, profile picture cropping, inventory/items/stickers hookup
	- Image proxy with shared cache fast-path, PWA support (manifest + service worker)
 - Inventory management for both client and web.
 - Show instance info in VRChat for Windows and Linux (needs pipehelper next to executable).
 - server: ddcurl upgrades (brotli/gzip support), reauth delegation, sticker upload fixes
 - server: World cache DB persistence, additional WS logging, crash fixes
 - So, so many bug fixes.

## v0.1.0

- Add DAP (Drop-A-Portal) integration.
- Add support for setting status.
- Add tracking for bio/pronoun/links changes as "profile-change" events.
- Add support for Flatpak and DEB packaging.
- Add "friend-traveling" synthetic event.
- Add "totp_secret" server config.
- Add Steam Screenshots folder button in client.
- Add backfilling for client.
- Rename "Debugging" to "Diagnostics" in client, tools section header.
- Various improvements to server and client.

## v0.0.1

Initial release.