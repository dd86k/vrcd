/// Server connection
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.connection;

import core.sync.mutex;
import std.json;
import std.conv : to;
import std.socket;
import std.string : indexOf, strip;

import bindbc.sdl;
import ddlogger;

import desktop.state;
import desktop.stream;

/// Callback for received events.
alias EventCallback = void delegate(JSONValue event);

/// Minimum server protocol version for the moderation API
/// (get_moderations, moderate_user, unfriend).
enum long PROTOCOL_MODERATION = 3;

/// Minimum server protocol version for the notification listing
/// (get_notifications).
enum long PROTOCOL_NOTIFICATIONS = 4;

/// Minimum server protocol version for the forced roster refresh
/// (refresh_friends). Below this, REFRESH can only ask for the snapshot
/// the server already has.
enum long PROTOCOL_REFRESH = 6;

/// Minimum server protocol version for full user profiles (`get_user`), which
/// is everything a profile page shows that the roster does not carry -- and
/// the only way to see somebody who is not a friend at all.
enum long PROTOCOL_PROFILES = 7;

/// Minimum server protocol version for editing your own profile (`set_profile`).
enum long PROTOCOL_PROFILE_EDIT = 8;

/// Minimum server protocol version for filtered inventory listings
/// (`get_inventory` with `types`/`not_flags`), which is how the exclusive
/// stickers and emoji are told apart from the props in the Items section.
enum long PROTOCOL_INVENTORY_FILTER = 11;

/// Minimum server protocol version for answering a boop with one
/// (`notification_action` with `boop`).
enum long PROTOCOL_BOOP = 14;

/// Minimum server protocol version for notification promotion rules
/// (`get_promotions`, `set_promotions`).
enum long PROTOCOL_PROMOTIONS = 15;

/// Minimum server protocol version for `set_promotions` echoing a
/// `request_id`, which is how a save tells its own answer from another's.
enum long PROTOCOL_PROMOTION_IDS = 16;

/// Minimum server protocol version for `status-change` events and rules
/// that require a status (`statuses`).
enum long PROTOCOL_STATUS_RULES = 17;

/// Minimum server protocol version for groups (`get_groups`, `get_group`,
/// `group_action`).
enum long PROTOCOL_GROUPS = 18;

/// Minimum server protocol version for `get_group_announcement`.
enum long PROTOCOL_ANNOUNCEMENTS = 19;

/// Minimum server protocol version for `friend_request`.
enum long PROTOCOL_FRIEND_REQUESTS = 20;

/// Minimum server protocol version for booping with an inventory emoji
/// (`notification_action` with `inventory_item_id`).
enum long PROTOCOL_BOOP_ITEMS = 21;

/// Minimum server protocol version for group admin (`get_group_admin`,
/// `group_admin`) and group pages carrying roles and permissions.
enum long PROTOCOL_GROUP_ADMIN = 22;

/// Minimum server protocol version for writing your note on someone (`set_note`, `user_note`).
enum long PROTOCOL_NOTES = 24;

/// Minimum server protocol version for one person's history (`get_user_history`, `user_history`).
enum long PROTOCOL_HISTORY = 25;

/// Minimum server protocol version for `request_id` echoed on every answer, `error` included.
enum long PROTOCOL_REQUEST_IDS = 26;

/// How many events to ask a catch-up for.
///
/// The feed keeps `FEED_CAPACITY` entries and back-fills the rest a page at a
/// time from `fetch_older`, so asking for more than it can hold is time spent
/// on the wire for events that get dropped on arrival.
enum int CATCH_UP_LIMIT = 1000;

/// TCP connection to the vrcd server.
/// Handles auth, catch-up, and live event streaming via JSON-L.
/// Supports optional TLS encryption when compiled with the openssl dependency.
class ServerConnection
{
    private string host;
    private ushort port;
    private string secret;
    private bool useTls;
    private bool tlsSkipVerify;
    private string tlsCaCert;
    private string tlsClientCert;
    private string tlsClientKey;
    private Stream stream;
    /// Set when the server is this process's own child: connect() adopts
    /// this instead of opening a socket. Everything past the handshake is
    /// identical, which is the point of reusing the transport abstraction.
    private Stream embeddedStream;
    private void* sslCtx;
    private string recvBuffer;
    private bool authenticated;
    private string lastConnectError;
    private EventCallback onEvent;
    private void delegate(string) onError;
    private Mutex sendMutex;

    /// Protocol version reported by the server in auth_ok. Zero when unknown.
    long serverVersion;

    this(string host, ushort port, string secret,
        bool useTls = false, bool tlsSkipVerify = false,
        string tlsClientCert = null, string tlsClientKey = null,
        string tlsCaCert = null)
    {
        this.host = host;
        this.port = port;
        this.secret = secret;
        this.useTls = useTls;
        this.tlsSkipVerify = tlsSkipVerify;
        this.tlsCaCert = tlsCaCert;
        this.tlsClientCert = tlsClientCert;
        this.tlsClientKey = tlsClientKey;
        this.sendMutex = new Mutex();
    }

    /// Set callback for incoming events.
    void setEventCallback(EventCallback cb)
    {
        this.onEvent = cb;
    }

    /// Set callback for errors.
    void setErrorCallback(void delegate(string) cb)
    {
        this.onError = cb;
    }

    /// Talk to a server this process launched, over its stdio, instead of
    /// opening a socket. Must be set before connect().
    void setEmbeddedStream(Stream s)
    {
        embeddedStream = s;
    }

    /// Connect to the server and authenticate.
    /// Returns true on success.
    bool connect()
    {
        if (embeddedStream)
            return connectEmbedded();

        logDebugging("connect: attempting %s:%d (secretLen=%d tls=%s)", host, port, secret.length, useTls);
        TcpSocket tcpSock = new TcpSocket();
        try
        {
            tcpSock.connect(new InternetAddress(host, port));
        }
        catch (SocketException e)
        {
            logError("Failed to connect to %s:%d: %s", host, port, e.msg);
            lastConnectError = e.msg;
            return false;
        }

        // Wrap in TLS if requested, or use plain TCP.
        if (useTls && tlsAvailable())
        {
            if (sslCtx is null)
            {
                try sslCtx = createClientTLSContext(tlsSkipVerify, tlsClientCert, tlsClientKey, tlsCaCert);
                catch (Exception e)
                {
                    logError("TLS context creation failed: %s", e.msg);
                    lastConnectError = "TLS context: " ~ e.msg;
                    tcpSock.close();
                    return false;
                }
            }
            try stream = new TLSClientStream(tcpSock, sslCtx, host, tlsSkipVerify == false);
            catch (Exception e)
            {
                logError("TLS handshake failed with %s:%d: %s", host, port, e.msg);
                lastConnectError = "TLS handshake: " ~ e.msg;
                tcpSock.close();
                return false;
            }
        }
        else
        {
            if (useTls)
                logWarn("TLS requested but not available, connecting without TLS");
            stream = new PlainStream(tcpSock);
        }

        logInfo("Connected to %s:%d%s", host, port, useTls ? " (TLS)" : "");

        return handshake();
    }

    /// Adopt the pipe to an embedded server and run the same handshake.
    ///
    /// The server answers `auth` without checking the token here: reaching
    /// it over a pipe means being the process that launched it, which no
    /// secret would strengthen.
    private bool connectEmbedded()
    {
        stream = embeddedStream;
        logInfo("Connected to embedded server");
        return handshake();
    }

    private bool handshake()
    {
        // Send auth.
        sendMessage(JSONValue([
            "type": JSONValue("auth"),
            "token": JSONValue(secret),
        ]));

        // Wait for auth response.
        JSONValue resp = readOneMessage();
        if (resp.type == JSONType.null_)
        {
            logError("Server closed connection during authentication");
            lastConnectError = "Server closed connection during authentication";
            return false;
        }

        string msgType;
        if (const(JSONValue)* v = "type" in resp)
            msgType = v.str;
        if (msgType == "auth_ok")
        {
            authenticated = true;
            if ("server_version" in resp && resp["server_version"].type == JSONType.integer)
                serverVersion = resp["server_version"].get!long;
            logInfo("Authenticated (server v%d)", serverVersion);
            return true;
        }
        else if (msgType == "auth_error")
        {
            string errMessage;
            if (const(JSONValue)* v = "message" in resp)
                errMessage = v.str;
            logError("Server authentication failed: %s (check client token matches server)", errMessage);
            lastConnectError = errMessage.length ? "Auth failed: " ~ errMessage : "Auth failed";
            return false;
        }
        else
        {
            logError("Unexpected server auth response: %s", msgType);
            lastConnectError = "Unexpected auth response: " ~ msgType;
            return false;
        }
    }

    /// Request catch-up from a given event ID (0 = from the beginning).
    /// The server replays at most `limit` events, the newest ones, and says
    /// in `caught_up` whether it had to skip any. A server older than
    /// protocol 9 ignores the limit and replays everything after `sinceId`.
    ///
    /// `epoch` is the one `sinceId` came from, zero when there is none yet. A
    /// server on another answers `events_reset` instead of replaying.
    void catchUp(long sinceId, long epoch, int limit = CATCH_UP_LIMIT)
    {
        logDebugging("catchUp: sinceId=%d epoch=%d limit=%d", sinceId, epoch, limit);
        JSONValue msg = JSONValue([
            "type": JSONValue("catch_up"),
            "since_id": JSONValue(sinceId),
            "limit": JSONValue(limit),
        ]);
        if (epoch)
            msg["epoch"] = JSONValue(epoch);
        sendMessage(msg);
    }

    /// Request a page of older events (with id < beforeId), newest first.
    /// Server replies with `event_older` messages followed by an
    /// `older_fetched` terminator.
    void fetchOlder(long beforeId, int limit = 100)
    {
        logDebugging("fetchOlder: beforeId=%d limit=%d", beforeId, limit);
        sendMessage(JSONValue([
            "type": JSONValue("fetch_older"),
            "before_id": JSONValue(beforeId),
            "limit": JSONValue(limit),
        ]));
    }

    /// Request the current friends state from the server.
    void requestFriends()
    {
        logDebugging("requestFriends");
        sendMessage(JSONValue([
            "type": JSONValue("get_friends"),
        ]));
    }

    /// Ask the server to re-read the roster from VRChat. Server replies with
    /// `friends_refresh` saying whether a pass started; the roster itself
    /// follows as a broadcast `friends` snapshot once the pass completes.
    /// Requires PROTOCOL_REFRESH.
    void refreshFriends()
    {
        logDebugging("refreshFriends");
        sendMessage(JSONValue([
            "type": JSONValue("refresh_friends"),
        ]));
    }

    /// Request one person's full profile. Server replies with `user`,
    /// reporting a failure inside that message rather than as an `error` so
    /// the page's loading state resolves either way. Requires
    /// PROTOCOL_PROFILES.
    void requestUser(string userId)
    {
        logDebugging("requestUser: %s", userId);
        sendMessage(JSONValue([
            "type": JSONValue("get_user"),
            "user_id": JSONValue(userId),
        ]));
    }

    /// Request the mute/block moderations snapshot. Server replies with
    /// `moderations`. Requires PROTOCOL_MODERATION.
    void requestModerations()
    {
        logDebugging("requestModerations");
        sendMessage(JSONValue([
            "type": JSONValue("get_moderations"),
        ]));
    }

    /// Request the user's groups. Server replies with `groups`, and
    /// re-broadcasts it on change. Requires PROTOCOL_GROUPS.
    void requestGroups()
    {
        logDebugging("requestGroups");
        sendMessage(JSONValue([
            "type": JSONValue("get_groups"),
        ]));
    }

    /// Request one group's page. Server replies with `group`. Requires
    /// PROTOCOL_GROUPS.
    void requestGroup(string groupId)
    {
        logDebugging("requestGroup: %s", groupId);
        sendMessage(JSONValue([
            "type": JSONValue("get_group"),
            "group_id": JSONValue(groupId),
        ]));
    }

    /// Request one person's history out of the event log. Server replies with
    /// `user_history`. Requires PROTOCOL_HISTORY.
    void requestUserHistory(string userId)
    {
        logDebugging("requestUserHistory: %s", userId);
        sendMessage(JSONValue([
            "type": JSONValue("get_user_history"),
            "user_id": JSONValue(userId),
        ]));
    }

    /// Request a group's current announcement. Server replies with
    /// `group_announcement`. Requires PROTOCOL_ANNOUNCEMENTS.
    void requestGroupAnnouncement(string groupId)
    {
        logDebugging("requestGroupAnnouncement: %s", groupId);
        sendMessage(JSONValue([
            "type": JSONValue("get_group_announcement"),
            "group_id": JSONValue(groupId),
        ]));
    }

    /// Run a member-side group action. Server replies with
    /// `group_action_result` and, on success, broadcasts `groups`.
    void sendGroupAction(string groupId, string action, string value)
    {
        logDebugging("sendGroupAction: group=%s action=%s", groupId, action);
        JSONValue msg = JSONValue([
            "type": JSONValue("group_action"),
            "group_id": JSONValue(groupId),
            "action": JSONValue(action),
        ]);
        if (value.length > 0)
            msg["value"] = JSONValue(value);
        sendMessage(msg);
    }

    /// Request one page of a group's admin list `list` from `offset`, `query`
    /// searching members. Server replies with `group_admin`. Requires
    /// PROTOCOL_GROUP_ADMIN.
    void requestGroupAdmin(string groupId, string list, long offset, string query)
    {
        logDebugging("requestGroupAdmin: group=%s list=%s offset=%d", groupId, list, offset);
        JSONValue msg = JSONValue([
            "type": JSONValue("get_group_admin"),
            "group_id": JSONValue(groupId),
            "list": JSONValue(list),
            "offset": JSONValue(offset),
        ]);
        if (query.length > 0)
            msg["query"] = JSONValue(query);
        sendMessage(msg);
    }

    /// Run admin action `action` on member or requester `userId`, `roleId` for
    /// the role actions. Server replies with `group_admin_result`.
    void sendGroupAdmin(string groupId, string action, string userId, string roleId)
    {
        logDebugging("sendGroupAdmin: group=%s action=%s user=%s", groupId, action, userId);
        JSONValue msg = JSONValue([
            "type": JSONValue("group_admin"),
            "group_id": JSONValue(groupId),
            "action": JSONValue(action),
            "user_id": JSONValue(userId),
        ]);
        if (roleId.length > 0)
            msg["role_id"] = JSONValue(roleId);
        sendMessage(msg);
    }

    /// Request the pending notification snapshot. Server replies with
    /// `notifications`. Requires PROTOCOL_NOTIFICATIONS.
    ///
    /// The inbox cannot be rebuilt from the event stream: the VRChat
    /// WebSocket only reports changes, so a friend request that arrived while
    /// the app was closed has no event to replay, and catch-up would only
    /// find one if it happened to fall inside the replayed range.
    void requestNotifications()
    {
        logDebugging("requestNotifications");
        sendMessage(JSONValue([
            "type": JSONValue("get_notifications"),
        ]));
    }

    /// Request the promotion rules. Server replies with `promotions`.
    /// Requires PROTOCOL_PROMOTIONS.
    void requestPromotions()
    {
        logDebugging("requestPromotions");
        sendMessage(JSONValue([
            "type": JSONValue("get_promotions"),
        ]));
    }

    /// Change your own profile with `edit`, a `set_profile` message carrying only the fields to change. Server
    /// replies with `set_profile_result`. Requires PROTOCOL_PROFILE_EDIT.
    void sendSetProfile(JSONValue edit)
    {
        logDebugging("sendSetProfile: %s", edit.object.keys);
        edit["type"] = JSONValue("set_profile");
        sendMessage(edit);
    }

    /// Write your note on `userId`, empty to clear it. Server replies with `set_note_result` and broadcasts
    /// `user_note` on success. Requires PROTOCOL_NOTES.
    void sendSetNote(string userId, string note)
    {
        logDebugging("sendSetNote: %s", userId);
        sendMessage(JSONValue([
            "type": JSONValue("set_note"),
            "user_id": JSONValue(userId),
            "note": JSONValue(note),
        ]));
    }

    /// Replace the whole rule set. The server broadcasts `promotions` to
    /// every front-end on success, and answers only this one, with `error`
    /// set, on a refusal. Both carry `requestId` back to this front-end only
    /// (PROTOCOL_PROMOTION_IDS). Requires PROTOCOL_PROMOTIONS.
    void sendSetPromotions(JSONValue rules, string requestId)
    {
        logDebugging("sendSetPromotions: %d rule(s), %s", rules.array.length, requestId);
        sendMessage(JSONValue([
            "type": JSONValue("set_promotions"),
            "rules": rules,
            "request_id": JSONValue(requestId),
        ]));
    }

    /// Add or remove a player moderation. `action` is one of "mute",
    /// "unmute", "block", "unblock". Server replies with `moderate_result`
    /// and follows up with a fresh `moderations` snapshot.
    void sendModerateUser(string userId, string action)
    {
        logDebugging("sendModerateUser: user=%s action=%s", userId, action);
        sendMessage(JSONValue([
            "type": JSONValue("moderate_user"),
            "user_id": JSONValue(userId),
            "action": JSONValue(action),
        ]));
    }

    /// Remove a friend. Server replies with `unfriend_result` and follows
    /// up with a fresh `friends` snapshot.
    void sendUnfriend(string userId)
    {
        logDebugging("sendUnfriend: user=%s", userId);
        sendMessage(JSONValue([
            "type": JSONValue("unfriend"),
            "user_id": JSONValue(userId),
        ]));
    }

    /// Send a friend request, or cancel an outgoing one when `cancel` is set.
    /// Server replies with `friend_request_result`.
    void sendFriendRequest(string userId, bool cancel)
    {
        logDebugging("sendFriendRequest: user=%s cancel=%s", userId, cancel);
        sendMessage(JSONValue([
            "type": JSONValue("friend_request"),
            "user_id": JSONValue(userId),
            "action": JSONValue(cancel ? "cancel" : "send"),
        ]));
    }

    /// Answer a notification: `accept` or `hide` on a v1 one, `respond` or
    /// `hide` on a v2 one, `boop` on either kind of boop. The response fields
    /// are empty except on a `respond`, where they name which of the
    /// notification's own buttons was pressed; the boop fields likewise.
    void sendNotificationAction(ref NotificationAction act)
    {
        logDebugging("sendNotificationAction: id=%s action=%s v%d response=%s",
            act.notificationId, act.action, act.apiVersion, act.responseType);
        sendMessage(JSONValue([
            "type": JSONValue("notification_action"),
            "notification_id": JSONValue(act.notificationId),
            "action": JSONValue(act.action),
            "api_version": JSONValue(act.apiVersion),
            "response_type": JSONValue(act.responseType),
            "response_data": JSONValue(act.responseData),
            "user_id": JSONValue(act.userId),
            "emoji_id": JSONValue(act.emojiId),
            "emoji_version": JSONValue(act.emojiVersion),
            "inventory_item_id": JSONValue(act.itemId),
        ]));
    }

    /// Ask the server to self-invite us to an instance ("Self-Invite" join).
    /// The server holds the authenticated VRChat session and issues the REST
    /// call; we just pass the full location. Server replies with
    /// `join_instance_result`.
    void sendJoinInstance(string location, string requestId)
    {
        logDebugging("sendJoinInstance: location=%s", location);
        sendMessage(JSONValue([
            "type": JSONValue("join_instance"),
            "location": JSONValue(location),
            "request_id": JSONValue(requestId),
        ]));
    }

    /// Change the logged-in user's VRChat status and/or custom status message.
    /// Pass `setStatus = false` to leave the status unchanged; same for the
    /// description. Server replies with `set_status_result`.
    void sendSetStatus(bool setStatus, string status,
        bool setDescription, string description, string requestId)
    {
        logDebugging("sendSetStatus: status=%s desc=%s",
            setStatus ? status : "(unchanged)",
            setDescription ? description : "(unchanged)");
        JSONValue msg = JSONValue([
            "type": JSONValue("set_status"),
            "request_id": JSONValue(requestId),
        ]);
        if (setStatus)
            msg["status"] = JSONValue(status);
        if (setDescription)
            msg["status_description"] = JSONValue(description);
        sendMessage(msg);
    }

    /// Request server statistics.
    void requestStats()
    {
        logDebugging("requestStats");
        sendMessage(JSONValue([
            "type": JSONValue("get_stats"),
        ]));
    }

    /// Send an auth response (credentials or 2FA code) to the server.
    void sendAuthResponse(JSONValue msg)
    {
        sendMessage(msg);
    }

    /// Ask the server to begin a Drop-a-Portal pairing flow. Server
    /// responds with `dap_pair_request` carrying the user code & URL.
    void sendDapPairStart(string requestId)
    {
        logDebugging("sendDapPairStart");
        sendMessage(JSONValue([
            "type": JSONValue("dap_pair_start"),
            "request_id": JSONValue(requestId),
        ]));
    }

    /// Cancel an in-progress Drop-a-Portal pairing flow.
    void sendDapPairCancel()
    {
        logDebugging("sendDapPairCancel");
        sendMessage(JSONValue([
            "type": JSONValue("dap_pair_cancel"),
        ]));
    }

    /// Request a page of the user's files (tag: gallery/icon/sticker/emoji).
    /// Server replies with `files`.
    void requestFiles(string tag, long n, long offset)
    {
        logDebugging("requestFiles: tag=%s n=%d offset=%d", tag, n, offset);
        sendMessage(JSONValue([
            "type": JSONValue("get_files"),
            "tag": JSONValue(tag),
            "n": JSONValue(n),
            "offset": JSONValue(offset),
        ]));
    }

    /// Request the user's prints. Server replies with `prints`.
    void requestPrints()
    {
        logDebugging("requestPrints");
        sendMessage(JSONValue([
            "type": JSONValue("get_prints"),
        ]));
    }

    /// Request the user's inventory items. Server replies with `inventory`,
    /// echoing the filter so a reply can be told from the other section's.
    /// Params:
    ///   types = Comma-separated item types to include, or null for the Items
    ///           listing (everything but emoji and stickers).
    ///   notFlags = Comma-separated capability flags to exclude; "ugc" is what
    ///              leaves only what VRChat handed out.
    ///   archived = List archived items instead of active ones.
    void requestInventory(string types = null, string notFlags = null,
        bool archived = false)
    {
        logDebugging("requestInventory: types=%s notFlags=%s archived=%s",
            types, notFlags, archived);
        JSONValue msg = JSONValue([
            "type": JSONValue("get_inventory"),
            "archived": JSONValue(archived),
        ]);
        if (types.length)
            msg["types"] = JSONValue(types);
        if (notFlags.length)
            msg["not_flags"] = JSONValue(notFlags);
        sendMessage(msg);
    }

    /// Request image bytes through the server proxy. size 0 downloads the
    /// original file, other sizes a thumbnail. Server replies with `image`
    /// (base64 payload).
    void requestImage(string fileId, long fileVersion, int size)
    {
        logDebugging("requestImage: %s v%d size=%d", fileId, fileVersion, size);
        sendMessage(JSONValue([
            "type": JSONValue("get_image"),
            "file_id": JSONValue(fileId),
            "version": JSONValue(fileVersion),
            "size": JSONValue(size),
        ]));
    }

    /// Delete a file (gallery/icon/sticker/emoji). Server replies with
    /// `delete_file_result`.
    void sendDeleteFile(string fileId)
    {
        logDebugging("sendDeleteFile: %s", fileId);
        sendMessage(JSONValue([
            "type": JSONValue("delete_file"),
            "file_id": JSONValue(fileId),
        ]));
    }

    /// Delete a print. Server replies with `delete_print_result`.
    void sendDeletePrint(string printId)
    {
        logDebugging("sendDeletePrint: %s", printId);
        sendMessage(JSONValue([
            "type": JSONValue("delete_print"),
            "print_id": JSONValue(printId),
        ]));
    }

    /// Set (or clear, with an empty fileId) the profile icon. Requires
    /// VRC+. Server replies with `set_user_icon_result`.
    void sendSetUserIcon(string fileId)
    {
        logDebugging("sendSetUserIcon: %s", fileId.length ? fileId : "(clear)");
        sendMessage(JSONValue([
            "type": JSONValue("set_user_icon"),
            "file_id": JSONValue(fileId),
        ]));
    }

    /// Equip/unequip/consume an inventory item. `slot` is required for
    /// equip and unequip. Server replies with `inventory_action_result`.
    void sendInventoryAction(string action, string inventoryId, string slot)
    {
        logDebugging("sendInventoryAction: %s %s slot=%s", action, inventoryId, slot);
        JSONValue msg = JSONValue([
            "type": JSONValue("inventory_action"),
            "action": JSONValue(action),
            "inventory_id": JSONValue(inventoryId),
        ]);
        if (slot.length)
            msg["slot"] = JSONValue(slot);
        sendMessage(msg);
    }

    /// Upload a PNG to the files API (tag: gallery/icon/sticker/emoji).
    /// Server replies with `upload_image_result`.
    void sendUploadImage(string tag, string dataBase64)
    {
        logDebugging("sendUploadImage: tag=%s bytes=%d", tag, dataBase64.length);
        sendMessage(JSONValue([
            "type": JSONValue("upload_image"),
            "tag": JSONValue(tag),
            "data_base64": JSONValue(dataBase64),
        ]));
    }

    /// Upload a print. Server replies with `upload_print_result`.
    void sendUploadPrint(string dataBase64, string note, string worldId, string worldName)
    {
        logDebugging("sendUploadPrint: bytes=%d note=%s", dataBase64.length, note);
        JSONValue msg = JSONValue([
            "type": JSONValue("upload_print"),
            "data_base64": JSONValue(dataBase64),
        ]);
        if (note.length)
            msg["note"] = JSONValue(note);
        if (worldId.length)
            msg["world_id"] = JSONValue(worldId);
        if (worldName.length)
            msg["world_name"] = JSONValue(worldName);
        sendMessage(msg);
    }

    /// Read and dispatch messages until the connection closes.
    /// This blocks the calling thread.
    void run()
    {
        char[8192] buf;

        while (true)
        {
            ptrdiff_t received = stream.receive(buf);
            if (received <= 0)
            {
                logInfo("Server connection closed");
                break;
            }

            recvBuffer ~= cast(string) buf[0 .. received];

            // Process complete lines.
            while (true)
            {
                ptrdiff_t nlPos = recvBuffer.indexOf('\n');
                if (nlPos < 0)
                    break;

                string line = recvBuffer[0 .. nlPos].strip();
                recvBuffer = recvBuffer[nlPos + 1 .. $];

                if (line.length == 0)
                    continue;

                processLine(line);
            }
        }
    }

    /// Close the connection, unblocking any thread blocked on receive().
    ///
    /// Only the socket is shut down here; nothing is freed. The network
    /// thread is normally sitting inside receive() when this is called, and
    /// with TLS that call is walking the SSL object -- freeing it from here
    /// crashes inside OpenSSL. The shutdown makes receive() return, the
    /// thread unwinds, and dispose() does the freeing afterwards.
    void close()
    {
        if (stream)
        {
            try stream.unblock();
            catch (Exception) {}
        }
    }

    /// Release the socket and the TLS state.
    /// Call only after joining the thread that runs the receive loop.
    void dispose()
    {
        if (stream)
        {
            try stream.close();
            catch (Exception) {}
            stream = null;
        }
        if (sslCtx)
        {
            freeTLSContext(sslCtx);
            sslCtx = null;
        }
    }

    /// Whether we are authenticated with the server.
    bool isAuthenticated() const
    {
        return authenticated;
    }

    /// Run blocking receive loop for GUI mode.
    /// Pushes raw JSON lines into the queue and wakes the main
    /// thread via SDL_PushEvent. Intended to run in a dedicated thread.
    void runThreaded(MessageQueue queue, uint sdlEventType)
    {
        try
            runThreadedImpl(queue, sdlEventType);
        catch (Exception e)
            logError("Network thread: %s", e.msg);

        queue.pushDisconnect();
        pushWakeEvent(sdlEventType);
    }

    /// Connect (blocking) and then run the receive loop, all on this thread.
    /// Reports connection state via the queue and wakes the main thread on
    /// each transition so the UI never blocks on TCP connect.
    void connectAndRun(MessageQueue queue, uint sdlEventType, long sinceId, long epoch)
    {
        bool ok;
        try ok = connect();
        catch (Exception e)
        {
            logError("Network thread: connect threw: %s", e.msg);
            lastConnectError = e.msg;
            ok = false;
        }

        if (ok == false)
        {
            queue.setConnectFailed(lastConnectError);
            pushWakeEvent(sdlEventType);
            return;
        }

        queue.setConnected();
        pushWakeEvent(sdlEventType);

        try
        {
            catchUp(sinceId, epoch);
            requestFriends();
            // Older servers reply to unknown message types with an error
            // that would land in the feed; only ask when supported.
            if (serverVersion >= PROTOCOL_MODERATION)
                requestModerations();
            if (serverVersion >= PROTOCOL_NOTIFICATIONS)
                requestNotifications();
            if (serverVersion >= PROTOCOL_PROMOTIONS)
                requestPromotions();
            if (serverVersion >= PROTOCOL_GROUPS)
                requestGroups();
            // Database counters. Present since the first protocol version, so
            // no gate; refreshed from the keepalive in the receive loop.
            requestStats();
            runThreadedImpl(queue, sdlEventType);
        }
        catch (Exception e)
            logError("Network thread: %s", e.msg);

        queue.pushDisconnect();
        pushWakeEvent(sdlEventType);
    }

    /// Last connect error message, if connect() returned false.
    string connectError() const
    {
        return lastConnectError;
    }

    private void runThreadedImpl(MessageQueue queue, uint sdlEventType)
    {
        char[8192] buf;

        while (true)
        {
            ptrdiff_t received = stream.receive(buf[]);
            if (received <= 0)
            {
                logInfo("Server connection closed");
                return;
            }

            logTrace("runThreadedImpl: received %d bytes", received);

            recvBuffer ~= cast(string) buf[0 .. received];
            bool pushed;
            size_t queuedHere;

            while (true)
            {
                ptrdiff_t nlPos = recvBuffer.indexOf('\n');
                if (nlPos < 0)
                    break;

                string line = recvBuffer[0 .. nlPos].strip();
                recvBuffer = recvBuffer[nlPos + 1 .. $];

                if (line.length == 0)
                    continue;

                // Handle ping/pong in the network thread directly.
                //
                // The substring test is what keeps a catch-up cheap: without
                // it every replayed event is parsed here and then parsed again
                // on the main thread, two full JSON passes per event to answer
                // a question about one field. A line that contains `"ping"`
                // somewhere else -- a world called that, say -- costs the
                // parse and then falls through to the queue like any other,
                // so this narrows the work without deciding anything.
                if (line.length > 10 && line[0] == '{' && line.indexOf(`"ping"`) >= 0)
                {
                    try
                    {
                        JSONValue msg = parseJSON(line);
                        string msgType;
                        if (const(JSONValue)* v = "type" in msg)
                            msgType = v.str;
                        if (msgType == "ping")
                        {
                            logTrace("runThreadedImpl: ping -> pong");
                            sendMessage(JSONValue(["type": JSONValue("pong")]));
                            // Nothing announces the database counters, and the
                            // keepalive is the only clock this thread has, so
                            // the refresh rides on it. The reply lands in the
                            // queue like any other message.
                            requestStats();
                            continue;
                        }
                    }
                    catch (Exception) {}
                }

                queue.pushMessage(line);
                pushed = true;
                ++queuedHere;
            }

            if (pushed)
            {
                logTrace("runThreadedImpl: queued %d messages, waking main thread",
                    queuedHere);
                pushWakeEvent(sdlEventType);
            }
        }
    }

private:
    static void pushWakeEvent(uint sdlEventType)
    {
        SDL_Event ev = void;
        ev.type = sdlEventType;
        SDL_PushEvent(&ev);
    }


    void sendMessage(JSONValue msg)
    {
        // Nothing to write to between dispose() and the next connect().
        if (stream is null)
            return;

        string line = msg.toString() ~ "\n";
        logTrace("sendMessage: len=%d", line.length);

        // Serialized between the main thread (requests) and the network
        // thread (pongs); large lines may need several send() calls and
        // interleaving them would corrupt the JSON-L framing.
        sendMutex.lock();
        scope(exit) sendMutex.unlock();

        const(void)[] remaining = cast(const(void)[]) line;
        while (remaining.length > 0)
        {
            ptrdiff_t sent = stream.send(remaining);
            if (sent <= 0)
                break; // Disconnected; receive loop will notice.
            remaining = remaining[sent .. $];
        }
    }

    /// Block until one complete JSON-L message is received.
    JSONValue readOneMessage()
    {
        char[4096] buf;
        while (true)
        {
            // Check buffer first.
            ptrdiff_t nlPos = recvBuffer.indexOf('\n');
            if (nlPos >= 0)
            {
                string line = recvBuffer[0 .. nlPos].strip();
                recvBuffer = recvBuffer[nlPos + 1 .. $];
                if (line.length > 0)
                    return parseJSON(line);
                continue;
            }

            ptrdiff_t received = stream.receive(buf[]);
            if (received <= 0)
                return JSONValue(null);

            recvBuffer ~= cast(string) buf[0 .. received];
        }
    }

    void processLine(string line)
    {
        try
        {
            JSONValue msg = parseJSON(line);
            string msgType;
            if (const(JSONValue)* v = "type" in msg)
                msgType = v.str;

            logTrace("processLine: type=%s len=%d", msgType, line.length);

            switch (msgType)
            {
                case "event":
                    if (onEvent)
                        onEvent(msg);
                    break;
                case "caught_up":
                    long lastId;
                    if ("last_id" in msg && msg["last_id"].type == JSONType.integer)
                        lastId = msg["last_id"].get!long;
                    logInfo("Caught up to event #%d", lastId);
                    break;
                case "event_older":
                    // CLI mode treats back-filled events like live events.
                    if (onEvent)
                        onEvent(msg);
                    break;
                case "older_fetched":
                    long count;
                    if (const(JSONValue) *jcount = "count" in msg)
                        if (jcount.type == JSONType.integer)
                            count = jcount.integer;
                    logInfo("Fetched %d older events", count);
                    break;
                case "error":
                    string errMsg;
                    if (const(JSONValue)* v = "message" in msg)
                        errMsg = v.str;
                    logError("Server error: %s", errMsg);
                    if (onError)
                        onError(errMsg);
                    break;
                case "stats":
                    if (onEvent)
                        onEvent(msg);
                    break;
                case "ping":
                    sendMessage(JSONValue(["type": JSONValue("pong")]));
                    break;
                case "self":
                    // CLI doesn't track self state; just log the snapshot.
                    string selfName;
                    if (const(JSONValue)* v = "displayName" in msg)
                        selfName = v.str;
                    string selfStatus;
                    if (const(JSONValue)* v = "status" in msg)
                        selfStatus = v.str;
                    logInfo("Self: %s (%s)", selfName, selfStatus);
                    break;
                case "set_status_result":
                    bool ok;
                    if (const(JSONValue)* v = "success" in msg)
                        ok = v.type == JSONType.true_;
                    if (ok)
                        logInfo("Status updated");
                    else
                    {
                        string err;
                        if (const(JSONValue)* v = "error" in msg)
                            err = v.str;
                        logWarn("Status update failed: %s", err);
                    }
                    break;
                default:
                    logWarn("Unknown message type: %s", msgType);
                    break;
            }
        }
        catch (Exception e)
        {
            logError("Failed to parse server message: %s", e.msg);
        }
    }
}

