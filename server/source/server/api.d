/// Server-Client API
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module server.api;

import core.atomic : atomicLoad, atomicStore;
import core.thread;
import core.time : Duration, MonoTime, dur;
import core.sync.mutex;
import core.sync.condition;

import std.json;
import std.conv : to;
import std.socket;
import std.string : indexOf, strip, startsWith;

import ddlogger;
import ddcurl;

import server.authdelegate;
import server.badgeimage;
import server.content;
import server.events;
import server.friends;
import server.groups;
import server.instancecache;
import server.moderations;
import server.notifications;
import server.promotions;
import server.ratelimit;
import server.database;
import server.importer;
import server.stream;
import server.userprofile;
import server.worldcache;
import server.config : DEFAULT_RESEED_INTERVAL;
import server.vrchat.auth : postJSON, putJSON;
import vrcd.notifications;
import vrcd.timerange;
import vrcd.vrcx;

/// Protocol version reported in `auth_ok`. 1 = base, 2 = content API,
/// 3 = moderation API, 4 = notification listing (`get_notifications`),
/// 5 = v2 notifications (every type, per-notification responses),
/// 6 = forced roster refresh (`refresh_friends`),
/// 7 = full user profiles (`get_user`),
/// 8 = profile editing (`set_profile`),
/// 9 = bounded catch-up (`catch_up` takes a `limit`, `caught_up` reports a gap),
/// 10 = server-side inbox (`notifications` re-broadcast on change,
/// `get_notifications` answered from it),
/// 11 = filtered inventory listings (`get_inventory` takes `types`,
/// `not_types` and `not_flags`; `inventory` echoes them),
/// 12 = events ordered by time (`catch_up` takes an `epoch`, `caught_up`
/// carries it, `events_reset` when history was rewritten),
/// 13 = imports (`import_begin`, `import_events`, `import_end`, `import_abort`, `get_imports`, `import_undo`),
/// 14 = boop replies (`notification_action` takes `boop`),
/// 15 = notification promotion (`get_promotions`, `set_promotions`, `promotions`),
/// 16 = `set_promotions` takes a `request_id`, echoed to the sender only,
/// 17 = `status-change` synthetic, promotion rules take `statuses`,
/// 18 = groups (`get_groups`, `get_group`, `group_action`, `groups`),
/// 19 = group announcements (`get_group_announcement`),
/// 20 = friend requests (`friend_request`),
/// 21 = a boop takes `inventory_item_id`,
/// 22 = group admin (`get_group_admin`, `group_admin`), group panes carry
/// `roles` and `myMember.permissions`,
/// 23 = `world` replies carry `success` and the `world` details,
/// 24 = user notes (`set_note`, `user_note`),
/// 25 = user history (`get_user_history`, `user_history`), self location moves are stored.
private enum int PROTOCOL_VERSION = 25;

/// `server_state` key holding the promotion rules as a JSON array.
private enum string PROMOTION_RULES_KEY = "promotion_rules";

/// `server_state` key holding the promoted inbox entries.
private enum string PROMOTED_NOTIFICATIONS_KEY = "promoted_notifications";

/// Shortest gap between two re-seed passes. A pass paginates the whole
/// friends list, so this is what keeps a reconnect storm -- or somebody
/// leaning on the front-end's REFRESH -- from spending the rate limit.
private enum Duration RESEED_DEBOUNCE = dur!"seconds"(60);

/// How many notifications to pull from each listing when seeding the inbox.
/// A ceiling rather than a page size: an inbox this deep is one nobody has
/// answered in months, and the front-ends draw the whole thing.
private enum int NOTIFICATION_FETCH_LIMIT = 100;

/// How many GET /users/:id calls one inbox seed may spend resolving sender
/// names the friend roster could not answer.
private enum int NOTIFICATION_SENDER_LOOKUPS = 12;

/// Callback invoked by the re-seed worker to actually perform a full
/// re-seed pass. The callback owns HTTPClient/RateLimitTracker access and
/// must acquire the shared API mutex itself. Returns the newly-built friend
/// map; the worker will swap it into the tracker and broadcast a snapshot.
alias ReseedCallback = void delegate();

/// Answers read requests in place of VRChat (see server.mock).
interface StandIn : ContentListing
{
    /// VRChat user object for `userId`, or JSONValue.init when unknown.
    JSONValue user(string userId);
    /// VRChat group object for `groupId`, or JSONValue.init when unknown.
    JSONValue group(string groupId);
    /// Current announcement for `groupId`, an empty object when it has none,
    /// or JSONValue.init when the group is unknown.
    JSONValue announcement(string groupId);
    /// Raw entries of admin list `list` of `groupId`, as VRChat lists them.
    JSONValue[] groupAdmin(string groupId, string list);
    /// Picture for a file at any version and size, or a failed result.
    ImageResult image(string fileId);
}

/// TCP JSON-L API server for clients.
class APIServer
{
    private ushort port;
    private string bindAddr;
    private string sharedSecret;
    private Database store;
    private Thread acceptThread;
    private bool running;
    private Mutex clientsMutex;
    private ClientHandler[] clients;
    private bool vrchatConnected;
    private string vrchatLastError;
    private FriendsTracker friendsTracker;
    private ModerationsTracker moderationsTracker;
    private GroupsTracker groupsTracker;
    private NotificationsTracker notificationsTracker;
    private PromotionRules promotionRules;
    // One rule save at a time, so the running set, the stored set and the
    // order of the broadcasts agree.
    private Mutex promotionsSaveMutex;
    // Saves the promoted entries one at a time, so an older copy never
    // lands after a newer one.
    private Mutex promotedSaveMutex;
    private WorldCache worldCache;
    private InstanceCache instanceCache;
    private UserProfileCache userProfiles;
    private UserProfileCache groupProfiles; // Group panes, keyed by group ID
    private UserProfileCache groupAnnouncements; // Current announcement, keyed by group ID
    private BadgeImageService badgeImages;
    private HTTPClient httpClient;
    private ContentService contentService;
    private Mutex apiMutex; // Shared VRChat API serializer, injected via setAPIMutex.
    private AuthDelegator authDelegator;
    private DropaPortalDelegator dapDelegator;
    private void delegate() dapPairTrigger;
    private RateLimitTracker rateLimiter;
    private StandIn standIn; // See setStandIn
    private void* sslCtx;
    private ushort tlsPort;
    private bool tlsOnly;

    // Embedded operation: the front-end that launched us holds the other end
    // of this pipe. Set, it becomes a client at start() alongside (or instead
    // of) any listener.
    private Stream stdioStream;
    private bool listenEnabled = true;
    private void delegate() stdioClosedCallback;

    // Re-seed worker state.
    private Thread reseedThread;
    private Mutex reseedSignalMutex;
    private Condition reseedSignalCond;
    private bool reseedRequested;
    private ReseedCallback reseedCallback;
    private MonoTime lastReseedAt;
    private bool firstReseed = true;
    private Duration reseedInterval;

    // One import at a time: two would each plan around spans the other has
    // not recorded yet.
    private Mutex importMutex;
    private ImportSession activeImport;
    private string pruneRetain;

    this(string bindAddr, ushort port, string sharedSecret, Database store,
        Duration reseedInterval = DEFAULT_RESEED_INTERVAL)
    {
        this.bindAddr = bindAddr;
        this.port = port;
        this.sharedSecret = sharedSecret;
        this.store = store;
        this.clientsMutex = new Mutex();
        this.friendsTracker = new FriendsTracker();
        this.moderationsTracker = new ModerationsTracker();
        this.groupsTracker = new GroupsTracker();
        this.notificationsTracker = new NotificationsTracker();
        this.promotionRules = new PromotionRules();
        this.promotionsSaveMutex = new Mutex();
        this.promotedSaveMutex = new Mutex();
        if (store)
        {
            promotionRules.load(store.getState(PROMOTION_RULES_KEY));
            notificationsTracker.loadPromoted(store.getState(PROMOTED_NOTIFICATIONS_KEY));
        }
        this.userProfiles = new UserProfileCache();
        this.groupProfiles = new UserProfileCache();
        this.groupAnnouncements = new UserProfileCache();
        this.badgeImages = new BadgeImageService();
        this.reseedSignalMutex = new Mutex();
        this.reseedSignalCond = new Condition(this.reseedSignalMutex);
        this.reseedInterval = reseedInterval;
        this.importMutex = new Mutex();
    }

    /// Access the friends tracker (e.g. to seed from REST API).
    FriendsTracker getFriendsTracker()
    {
        return friendsTracker;
    }

    /// Access the moderations tracker (mutes/blocks).
    ModerationsTracker getModerationsTracker()
    {
        return moderationsTracker;
    }

    /// Access the groups tracker.
    GroupsTracker getGroupsTracker()
    {
        return groupsTracker;
    }

    /// Why a VRChat call cannot be made: no HTTP client, or a mock run.
    string noClientError()
    {
        return standIn ? "Read-only in mock" : "Server HTTP client not configured";
    }

    /// Set the world cache for resolving world names.
    void setWorldCache(WorldCache wc)
    {
        worldCache = wc;
    }

    /// Set the instance cache for resolving instance occupancy.
    void setInstanceCache(InstanceCache ic)
    {
        instanceCache = ic;
    }

    /// Answer reads from `s` in place of VRChat. Set before the server starts.
    void setStandIn(StandIn s)
    {
        standIn = s;
    }

    /// Set the HTTP client for proxying VRChat API calls.
    void setHTTPClient(HTTPClient client)
    {
        httpClient = client;
    }

    /// Set the content service (gallery/icons/stickers/emoji/prints/inventory).
    void setContentService(ContentService cs)
    {
        contentService = cs;
    }

    /// Set the shared VRChat API mutex. All HTTPClient + RateLimitTracker
    /// access across the server goes through this mutex.
    void setAPIMutex(Mutex m)
    {
        apiMutex = m;
    }

    /// Install the re-seed callback invoked by the re-seed worker thread.
    /// The callback is responsible for acquiring the API mutex, fetching,
    /// repairing, and calling friendsTracker.replaceAll() on success.
    /// After a successful pass, broadcastFriendsSnapshot() is called by
    /// the worker automatically.
    void setReseedCallback(ReseedCallback cb)
    {
        reseedCallback = cb;
    }

    /// Set the rate limit tracker for monitoring VRChat API limits.
    void setRateLimiter(RateLimitTracker rl)
    {
        rateLimiter = rl;
    }

    /// Set the TLS context for encrypting client connections.
    /// When tlsPort is non-zero, TLS runs on a separate port; otherwise
    /// the main port performs TLS handshakes for every connection.
    /// When tlsOnly is true and a TLS context is set, the plain TCP
    /// listener is not started.
    void setTLS(void* ctx, ushort separatePort = 0, bool onlyTls = false)
    {
        sslCtx = ctx;
        tlsPort = separatePort;
        tlsOnly = onlyTls;
    }

    /// Set the auth delegator for headless auth delegation to clients.
    void setAuthDelegator(AuthDelegator d)
    {
        authDelegator = d;
        // When the auth thread needs input, broadcast to all authenticated clients.
        d.setBroadcastCallback((JSONValue msg) {
            string line = msg.toString() ~ "\n";
            clientsMutex.lock();
            scope(exit) clientsMutex.unlock();
            foreach (client; clients)
            {
                if (client.authenticated)
                    client.sendLine(line);
            }
        });
    }

    /// Set the Drop-a-Portal pair-request delegator. Mirrors the auth
    /// delegator wiring: messages broadcast to all authenticated clients,
    /// and clients connecting mid-flow get a replay via handleAuth.
    /// `pairTrigger` is invoked when a client sends `dap_pair_start`.
    void setDropaPortalDelegator(DropaPortalDelegator d, void delegate() pairTrigger)
    {
        dapDelegator = d;
        dapPairTrigger = pairTrigger;
        d.setBroadcastCallback((JSONValue msg) {
            string line = msg.toString() ~ "\n";
            clientsMutex.lock();
            scope(exit) clientsMutex.unlock();
            foreach (client; clients)
            {
                if (client.authenticated)
                    client.sendLine(line);
            }
        });
    }

    /// Update VRChat connection status and broadcast to all clients.
    void setVRChatStatus(bool connected, string lastError)
    {
        vrchatConnected = connected;
        if (lastError.length > 0)
            vrchatLastError = lastError;
        else if (connected)
            vrchatLastError = null;
        broadcastStatus();
    }

    /// Serve the front-end that launched this process over its own stdio.
    ///
    /// `onClosed` fires when that pipe goes away, which is how an embedded
    /// server learns its front-end is gone: there is nobody left to delegate
    /// a login to and nobody to receive events, so the caller shuts down.
    void setStdioStream(Stream stream, void delegate() onClosed = null)
    {
        stdioStream = stream;
        stdioClosedCallback = onClosed;
    }

    /// Whether to open a TCP listener at all. False leaves the stdio pipe as
    /// the only way in, which is the default for an embedded server: no port
    /// bound means nothing to find and no secret to agree on.
    void setListenEnabled(bool enabled)
    {
        listenEnabled = enabled;
    }

    /// Start accepting client connections.
    void start()
    {
        if (running)
            return;
        running = true;

        if (stdioStream)
        {
            // Trusted: arriving over the pipe means holding a descriptor this
            // process was launched with, which is a stronger claim than any
            // secret sent over a socket.
            ClientHandler handler = new ClientHandler(stdioStream, this, true);
            handler.onClosed = stdioClosedCallback;

            clientsMutex.lock();
            clients ~= handler;
            clientsMutex.unlock();

            logInfo("Serving front-end over stdio");
            Thread t = new Thread(&handler.run);
            t.isDaemon = true;
            t.start();
        }

        if (listenEnabled == false)
        {
            reseedThread = new Thread(&reseedLoop);
            reseedThread.isDaemon = true;
            reseedThread.start();
            return;
        }

        // When a separate TLS port is configured, start two listeners:
        // one for plain TCP and one for TLS. When tlsOnly is set and TLS
        // is active, skip the plain listener entirely.
        bool hasTls = sslCtx !is null;
        bool separatePort = hasTls && tlsPort != 0 && tlsPort != port;

        if (separatePort)
        {
            if (tlsOnly == false)
            {
                acceptThread = new Thread({ acceptLoop(port, false); });
                acceptThread.isDaemon = true;
                acceptThread.start();
            }
            Thread tlsThread = new Thread({ acceptLoop(tlsPort, true); });
            tlsThread.isDaemon = true;
            tlsThread.start();
        }
        else
        {
            // Single port: TLS wraps every connection when context is set.
            acceptThread = new Thread({ acceptLoop(port, hasTls); });
            acceptThread.isDaemon = true;
            acceptThread.start();
        }

        reseedThread = new Thread(&reseedLoop);
        reseedThread.isDaemon = true;
        reseedThread.start();
    }

    /// Stop the server.
    void stop()
    {
        running = false;
        // Wake the reseed worker so it can exit promptly.
        reseedSignalMutex.lock();
        reseedSignalCond.notifyAll();
        reseedSignalMutex.unlock();
    }

    /// Request a re-seed as soon as possible. Safe to call from any thread.
    /// The request is coalesced: multiple calls before the worker wakes
    /// result in a single pass. A 60-second debounce against the last
    /// completed re-seed prevents reconnect storms from amplifying load.
    ///
    /// Returns true when a pass was signaled. When it returns false the
    /// debounce swallowed the request and `retryAfter` holds the seconds
    /// left on the window, so a user-driven refresh can say why nothing
    /// happened instead of leaving a button spinning.
    bool requestReseed(out long retryAfter)
    {
        reseedSignalMutex.lock();
        scope(exit) reseedSignalMutex.unlock();

        MonoTime now = MonoTime.currTime;
        Duration since = now - lastReseedAt;
        if (firstReseed == false && since < RESEED_DEBOUNCE)
        {
            retryAfter = (RESEED_DEBOUNCE - since).total!"seconds" + 1;
            logDebugging("requestReseed: ignored (debounced, last=%d ms ago)",
                since.total!"msecs");
            return false;
        }

        reseedRequested = true;
        reseedSignalCond.notifyAll();
        logDebugging("requestReseed: signaled");
        return true;
    }

    /// ditto
    bool requestReseed()
    {
        long ignored;
        return requestReseed(ignored);
    }

    /// Broadcast a fresh friends snapshot to all authenticated clients.
    ///
    /// `reseeded` marks the snapshot as the product of a full re-seed. A
    /// front-end that asked for one holds its REFRESH busy until the roster
    /// comes back, and snapshots are broadcast on every friend movement, so
    /// without the mark the next friend to change worlds would release the
    /// button while the pass was still running.
    void broadcastFriendsSnapshot(bool reseeded = false)
    {
        JSONValue snapshot = friendsTracker.buildFriendsMessage();
        if (reseeded)
            snapshot["reseeded"] = JSONValue(true);
        string line = snapshot.toString() ~ "\n";

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        size_t delivered;
        foreach (client; clients)
        {
            if (client.authenticated)
            {
                client.sendLine(line);
                ++delivered;
            }
        }
        logDebugging("broadcastFriendsSnapshot: clients=%d/%d",
            delivered, clients.length);
    }

    /// Broadcast the current moderations snapshot to all authenticated
    /// clients. Called after a successful moderate_user mutation.
    void broadcastModerationsSnapshot()
    {
        string line = moderationsTracker.buildModerationsMessage().toString() ~ "\n";

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        size_t delivered;
        foreach (client; clients)
        {
            if (client.authenticated)
            {
                client.sendLine(line);
                ++delivered;
            }
        }
        logDebugging("broadcastModerationsSnapshot: clients=%d/%d",
            delivered, clients.length);
    }

    /// Broadcast the group list to all authenticated clients.
    void broadcastGroupsSnapshot()
    {
        string line = groupsTracker.buildGroupsMessage().toString() ~ "\n";

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        foreach (client; clients)
        {
            if (client.authenticated)
                client.sendLine(line);
        }
    }

    /// Fold a group event into the group list and broadcast it when it moved.
    /// Called from the WebSocket event callback.
    void processGroupEvent(VRCEvent event)
    {
        if (event.content.type != JSONType.object)
            return;

        string groupId;
        if (const(JSONValue)* v = "groupId" in event.content)
            if (v.type == JSONType.string)
                groupId = v.str;

        bool changed;
        switch (event.type)
        {
            case EventType.groupLeft:
                groupProfiles.forget(groupId);
                changed = groupsTracker.remove(groupId);
                break;
            case EventType.groupJoined:
                groupProfiles.forget(groupId);
                // The event carries only the ID, and an unloaded list fills
                // itself on the next get_groups.
                if (groupsTracker.isLoaded() == false || isGroupId(groupId) == false)
                    break;
                if (httpClient is null || apiMutex is null)
                    break;
                JSONValue group;
                string error;
                synchronized (apiMutex)
                    fetchGroupLocked(groupId, group, error);
                if (error.length == 0)
                    changed = groupsTracker.upsert(group);
                break;
            case EventType.groupMemberUpdated:
                if (const(JSONValue)* m = "member" in event.content)
                {
                    // Only our own membership belongs in the list.
                    if (const(JSONValue)* u = "userId" in *m)
                        if (u.type == JSONType.string && u.str != friendsTracker.getSelfUserId())
                            break;
                    if (const(JSONValue)* v = "groupId" in *m)
                        if (v.type == JSONType.string)
                            groupProfiles.forget(v.str);
                    changed = groupsTracker.applyMember(*m);
                }
                break;
            case EventType.groupRoleUpdated:
                if (const(JSONValue)* r = "role" in event.content)
                    if (const(JSONValue)* v = "groupId" in *r)
                        if (v.type == JSONType.string)
                            groupProfiles.forget(v.str);
                break;
            default:
        }

        if (changed)
            broadcastGroupsSnapshot();
    }

    /// Fetch `GET /groups/{id}?includeRoles=true` into `group`, or set `error`.
    /// Caller holds apiMutex and has checked the ID.
    void fetchGroupLocked(string groupId, out JSONValue group, out string error)
    {
        if (rateLimiter && rateLimiter.isBlocked())
        {
            error = "Rate limited by VRChat, try again later";
            return;
        }

        try
        {
            HTTPResponse resp = httpClient.get("/groups/" ~ groupId ~ "?includeRoles=true");
            logDebugging("fetchGroup: VRC GET /groups/%s -> HTTP %d", groupId, resp.code);
            if (rateLimiter)
            {
                rateLimiter.update(resp);
                broadcastStatus();
            }
            if (resp.code < 200 || resp.code >= 300)
            {
                error = vrchatError(resp);
                return;
            }

            group = parseJSON(resp.text);
            if (group.type != JSONType.object)
                error = "Unexpected group response";
        }
        catch (Exception e)
        {
            error = e.msg;
        }
    }

    /// Broadcast the current inbox to all authenticated clients. Called
    /// whenever the server-side inbox changes: a live notification event, a
    /// successful `notification_action`, a re-seed that found drift.
    void broadcastNotificationsSnapshot()
    {
        string line = notificationsTracker.buildNotificationsMessage().toString() ~ "\n";

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        size_t delivered;
        foreach (client; clients)
        {
            if (client.authenticated)
            {
                client.sendLine(line);
                ++delivered;
            }
        }
        logDebugging("broadcastNotificationsSnapshot: clients=%d/%d",
            delivered, clients.length);
    }

    /// Fold one notification event into the server-side inbox and, when it
    /// changed anything, push the new snapshot to every client. Called from
    /// the WebSocket event callback for the types isNotificationEvent names.
    void processNotificationEvent(VRCEvent event)
    {
        // VRChat stopped sending sender names, so fall back to the roster: a
        // friend request aside, the sender is nearly always already in it.
        string sender;
        if (event.content.type == JSONType.object)
            if (const(JSONValue)* v = "senderUserId" in event.content)
                if (v.type == JSONType.string)
                    sender = friendsTracker.getDisplayName(v.str);

        // A new announcement replaces the one cached for its group.
        string announcedGroup = announcementGroupId(event.content);
        if (announcedGroup.length > 0)
            groupAnnouncements.forget(announcedGroup);

        JSONValue msg = JSONValue([ "content": event.content ]);
        if (notificationsTracker.applyEvent(event.typeRaw, msg, sender,
            event.receivedAt.toUTC().toISOExtString()))
            broadcastNotificationsSnapshot();
    }

    /// Run an event past the promotion rules and, on a match, put it in the
    /// inbox. Fed only events that survived noise suppression, so a rule
    /// never fires on a frame the log itself thought said nothing.
    ///
    /// An ephemeral `notification-promoted` event goes out alongside the
    /// snapshot, because the front-ends toast on events and an inbox diff
    /// would make each of them work out what arrived.
    void processPromotions(ref const(VRCEvent) event)
    {
        const(PromotionRule)* rule = promotionRules.match(event, MonoTime.currTime);
        if (rule is null)
            return;

        NotificationInfo info = notificationsTracker.addPromoted(
            (long seq) => buildPromotedNotification(*rule, event, seq));
        logInfo("promoted %s to %s (rule %s)", event.typeRaw, info.id, rule.id);
        savePromoted();

        JSONValue content = buildNotificationJSON(info);
        VRCEvent promoted = VRCEvent(EventType.unknown, "notification-promoted",
            content, event.receivedAt,
            JSONValue([
                "type":    JSONValue("notification-promoted"),
                "content": JSONValue(content.toString()),
            ]).toString());
        broadcast(promoted, 0);
        broadcastNotificationsSnapshot();
    }

    /// Write the promoted inbox entries to the database.
    void savePromoted()
    {
        if (store is null)
            return;
        synchronized (promotedSaveMutex)
            store.setState(PROMOTED_NOTIFICATIONS_KEY,
                notificationsTracker.buildPromotedState().toString());
    }

    /// Send the promotion rules to every authenticated client, so an edit
    /// from one front-end shows on the others. Only `origin` gets `requestId`
    /// back, which is how it tells its own save from another front-end's.
    void broadcastPromotions(ClientHandler origin, string requestId)
    {
        JSONValue message = promotionRules.buildPromotionsMessage();
        string line = message.toString() ~ "\n";
        string originLine = line;
        if (requestId.length > 0)
        {
            message["request_id"] = JSONValue(requestId);
            originLine = message.toString() ~ "\n";
        }

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        foreach (client; clients)
            if (client.authenticated)
                client.sendLine(client is origin ? originLine : line);
    }

    /// Replace the inbox with `list` and push it to every client, for when
    /// there is no VRChat to seed it from (see server.mock).
    void replaceNotifications(NotificationInfo[] list)
    {
        if (notificationsTracker.replaceAll(list))
            broadcastNotificationsSnapshot();
    }

    /// Seed or re-seed the server-side inbox from VRChat's two listings: v1
    /// carries friend requests and invites, v2 everything VRChat added since,
    /// and neither endpoint returns the other's notifications. Broadcasts the
    /// snapshot when the list actually changed.
    ///
    /// Returns false with `error` set when even the v1 half could not be
    /// fetched; the v2 half is allowed to fail alone, since friend requests
    /// without group announcements beat an error that keeps a stale inbox.
    bool seedNotifications(out string error)
    {
        if (httpClient is null || apiMutex is null)
        {
            error = noClientError();
            return false;
        }

        NotificationInfo[] parsed;
        size_t v1Count;

        apiMutex.lock();
        scope(exit) apiMutex.unlock();

        if (rateLimiter && rateLimiter.isBlocked())
        {
            error = "Rate limited by VRChat, try again later";
            return false;
        }

        try
        {
            HTTPResponse resp = httpClient.get(
                "/auth/user/notifications?n=" ~ NOTIFICATION_FETCH_LIMIT.to!string());
            logDebugging("seedNotifications: VRC GET /auth/user/notifications -> HTTP %d",
                resp.code);
            if (rateLimiter)
            {
                rateLimiter.update(resp);
                broadcastStatus();
            }
            if (resp.code < 200 || resp.code >= 300)
            {
                error = "HTTP " ~ resp.code.to!string;
                return false;
            }

            JSONValue json = parseJSON(resp.text);
            if (json.type != JSONType.array)
            {
                error = "Unexpected notifications response";
                return false;
            }

            foreach (JSONValue entry; json.array)
            {
                string senderId;
                if (const(JSONValue)* v = "senderUserId" in entry)
                    if (v.type == JSONType.string)
                        senderId = v.str;

                NotificationInfo info = parseNotificationObject(entry,
                    senderId.length ? friendsTracker.getDisplayName(senderId) : null);
                if (info.id.length == 0) // Unusable object.
                    continue;
                parsed ~= info;
            }
            v1Count = parsed.length;

            fetchNotificationsV2Locked(parsed);

            // A friend request is precisely the case the roster cannot
            // answer: the sender is not a friend yet, which is the whole
            // point of the request. Look those up, since "accept or decline
            // usr_c3f2..." is not a question anyone can answer.
            resolveSenderNamesLocked(parsed);
        }
        catch (Exception e)
        {
            error = e.msg;
            return false;
        }

        bool changed = notificationsTracker.replaceAll(parsed);
        logInfo("Notifications seeded: %d entries (%d v1, %d v2)%s",
            parsed.length, v1Count, parsed.length - v1Count,
            changed ? "" : ", unchanged");
        if (changed)
            broadcastNotificationsSnapshot();
        return true;
    }

    /// Append the v2 listing to a list already holding the v1 one. Caller
    /// holds the API mutex.
    ///
    /// Failures are logged and swallowed rather than raised: this half is an
    /// addition to an inbox that already has something in it, and the caller
    /// would otherwise throw away a good v1 fetch over a bad v2 one.
    private void fetchNotificationsV2Locked(ref NotificationInfo[] list)
    {
        if (rateLimiter && rateLimiter.isBlocked())
        {
            logWarn("Skipping v2 notifications: rate limited by VRChat");
            return;
        }

        try
        {
            HTTPResponse resp = httpClient.get(
                "/notifications?n=" ~ NOTIFICATION_FETCH_LIMIT.to!string());
            logDebugging("fetchNotificationsV2Locked: VRC GET /notifications -> HTTP %d",
                resp.code);
            if (rateLimiter)
            {
                rateLimiter.update(resp);
                broadcastStatus();
            }
            if (resp.code < 200 || resp.code >= 300)
            {
                logWarn("Could not fetch v2 notifications: HTTP %d", resp.code);
                return;
            }

            JSONValue json = parseJSON(resp.text);
            if (json.type != JSONType.array)
            {
                logWarn("Unexpected v2 notifications response");
                return;
            }

            foreach (JSONValue entry; json.array)
            {
                string senderId;
                if (const(JSONValue)* v = "senderUserId" in entry)
                    if (v.type == JSONType.string)
                        senderId = v.str;

                NotificationInfo info = parseNotificationV2Object(entry,
                    senderId.length ? friendsTracker.getDisplayName(senderId) : null);
                if (info.id.length == 0)
                    continue;

                // The two systems have overlapped before (an invite showing
                // up in both listings), and two rows for one notification
                // means two sets of buttons for one answer.
                bool seen;
                foreach (ref NotificationInfo existing; list)
                {
                    if (existing.id == info.id)
                    {
                        seen = true;
                        break;
                    }
                }
                if (seen == false)
                    list ~= info;
            }
        }
        catch (Exception e)
        {
            logWarn("Could not fetch v2 notifications: %s", e.msg);
        }
    }

    /// Fill in sender names the roster could not, with one GET /users/:id
    /// each. Caller holds the API mutex.
    ///
    /// Capped rather than unbounded: an inbox someone let pile up should not
    /// turn a seed into a hundred API calls. Past the cap the ID stands in,
    /// which is ugly but honest. Senders repeat across notifications, so the
    /// cap counts lookups, not entries.
    private void resolveSenderNamesLocked(ref NotificationInfo[] list)
    {
        string[string] resolved;
        int lookups;

        foreach (ref NotificationInfo info; list)
        {
            if (info.senderName.length > 0 || info.senderUserId.length == 0)
                continue;

            // A v2 notification from a group puts the group ID here, and
            // GET /users/grp_... is a 404 spent for nothing. The title says
            // which group it is anyway.
            if (startsWith(info.senderUserId, "usr_") == false)
                continue;

            if (string *cached = info.senderUserId in resolved)
            {
                info.senderName = *cached;
                continue;
            }

            if (lookups >= NOTIFICATION_SENDER_LOOKUPS)
            {
                info.senderName = info.senderUserId;
                continue;
            }

            // Checked per lookup, not once up front: the first few calls can
            // be what tips the budget over.
            if (rateLimiter && rateLimiter.isBlocked())
            {
                info.senderName = info.senderUserId;
                continue;
            }

            ++lookups;
            string name = info.senderUserId;
            try
            {
                HTTPResponse resp = httpClient.get("/users/" ~ info.senderUserId);
                if (rateLimiter)
                    rateLimiter.update(resp);
                if (resp.code == 200)
                {
                    JSONValue user = parseJSON(resp.text);
                    if (user.type == JSONType.object)
                        if (const(JSONValue)* v = "displayName" in user)
                            if (v.type == JSONType.string && v.str.length > 0)
                                name = v.str;
                }
                else
                    logWarn("Notification sender: GET /users/%s -> HTTP %d",
                        info.senderUserId, resp.code);
            }
            catch (Exception e)
            {
                logWarn("Notification sender: GET /users/%s failed: %s",
                    info.senderUserId, e.msg);
            }

            resolved[info.senderUserId] = name;
            info.senderName = name;
        }

        if (lookups > 0)
            logDebugging("resolveSenderNamesLocked: %d lookup(s)", lookups);
    }

    /// Broadcast a single event line to all authenticated clients.
    /// Tracker orchestration (state diff, synthetics, friends snapshot)
    /// lives in main.d so the suppression decision is in one place.
    void broadcast(VRCEvent event, long eventId)
    {
        string line = buildEventMessage(event, eventId).toString() ~ "\n";

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        size_t delivered;
        foreach (client; clients)
        {
            if (client.authenticated)
            {
                client.sendLine(line);
                ++delivered;
            }
        }

        logDebugging("broadcast: id=%d type=%s clients=%d/%d",
            eventId, event.typeRaw, delivered, clients.length);
    }

    /// Where pruning cuts history off, so an import is not offered spans the
    /// next start would delete again.
    void setPruneRetain(string modifier)
    {
        pruneRetain = modifier;
    }

    /// Drop the import `owner` left unfinished, and what it stored.
    void abortImportOf(ClientHandler owner)
    {
        importMutex.lock();
        scope(exit) importMutex.unlock();
        if (activeImport is null || activeImport.owner !is owner)
            return;
        logWarn("Import %s abandoned", activeImport.tag);
        if (dropImport(activeImport) > 0)
            resetEvents();
    }

    //
    // Imports: history from another tool, filling the spans vrcd was not
    // recording. Whoever reads the other tool's data converts it; this
    // decides what fits. Callers hold importMutex.
    //

    /// Plan and open an import: the spans it may fill are the ones vrcd did
    /// not record and no earlier import covered, back to where pruning would
    /// cut them. Null, with the reason in `error`, when refused. `owner` is
    /// null for an import the server runs itself.
    private ImportSession openImport(ClientHandler owner, string source, string account, out string error)
    {
        import std.datetime.systime : Clock;

        bool known;
        foreach (string s; IMPORT_SOURCES)
            if (s == source)
                known = true;
        if (known == false)
        {
            error = "Unknown import source: " ~ source;
            return null;
        }

        // Another account's history would land in this one's feed.
        string self = friendsTracker.getSelfUserId();
        if (self.length == 0)
        {
            error = "Not signed in to VRChat yet";
            return null;
        }
        if (account != self)
        {
            error = "This server is signed in as another account";
            return null;
        }

        if (activeImport)
        {
            error = "Another import is in progress";
            return null;
        }

        string now = toISO(Clock.currTime());
        TimeRange[] recorded = recordedRanges(store.connectionLog(), &store.lastLiveEventIn, now);
        TimeRange[] imported = store.importedRanges();
        string floor = pruneRetain.length ? store.timeFromNow(pruneRetain) : null;

        ImportSession session = new ImportSession();
        session.owner = owner;
        session.source = source;
        session.account = account;
        session.accept = uncovered(recorded ~ imported, floor, now);
        session.recorded = mergeRanges(recorded);
        session.imported = mergeRanges(imported);
        session.rows.length = session.accept.length;
        session.first.length = session.accept.length;
        session.last.length = session.accept.length;
        session.tag = store.beginImport(source, session.id);
        activeImport = session;

        logInfo("Import %s planned: %d span(s) open", session.tag, session.accept.length);
        return session;
    }

    /// Store what of one batch fits. Events outside the accepted spans, of
    /// an unknown or ephemeral type, or malformed, are counted as rejected.
    private ImportBatch feedImport(ImportSession session, JSONValue[] events)
    {
        ImportedEvent[] batch;
        batch.reserve(events.length);
        ImportBatch result;
        foreach (ref JSONValue j; events)
        {
            if (j.type != JSONType.object)
            {
                ++result.rejected;
                continue;
            }
            string at;
            string eventType;
            if (const(JSONValue)* v = "received_at" in j)
                if (v.type == JSONType.string)
                    at = normalizeTime(v.str);
            if (const(JSONValue)* v = "event_type" in j)
                if (v.type == JSONType.string)
                    eventType = v.str;
            JSONValue* content = "content" in j;
            // Ephemeral types are never stored, so neither is history of them.
            EventType et = toEventType(eventType);
            ptrdiff_t span = at.length ? findRange(session.accept, at) : -1;
            if (span < 0 || et == EventType.unknown || et == EventType.friendTraveling ||
                content is null || content.type != JSONType.object)
            {
                ++result.rejected;
                continue;
            }

            batch ~= ImportedEvent(at, eventType, JSONValue([
                "type": JSONValue(eventType),
                "content": *content,
            ]).toString());
            ++session.rows[span];
            if (session.first[span].length == 0 || at < session.first[span])
                session.first[span] = at;
            if (at > session.last[span])
                session.last[span] = at;
        }

        if (batch.length)
            store.storeImported(session.tag, batch);
        result.accepted = batch.length;
        return result;
    }

    /// Record what was covered, and return the events stored; the caller
    /// resets the clients' feeds when that is not zero. Each span is
    /// the first to the last event the source had in it rather than the
    /// whole gap: a later, newer copy of the same source can still fill in
    /// past where this one ended.
    private long closeImport(ImportSession session)
    {
        TimeRange[] spans;
        long[] rows;
        long total;
        foreach (size_t i, long n; session.rows)
        {
            if (n == 0)
                continue;
            spans ~= TimeRange(session.first[i], shiftTime(session.last[i], dur!"msecs"(1)));
            rows ~= n;
            total += n;
        }
        store.finishImport(session.id, session.source, session.account, spans, rows);
        activeImport = null;

        logInfo("Import %s done: %d event(s)", session.tag, total);
        return total;
    }

    /// Drop an import and what it stored. Returns as closeImport does.
    private long dropImport(ImportSession session)
    {
        activeImport = null;
        return store.deleteImport(session.tag);
    }

    /// Import a VRCX file this server can read itself, as the signed-in
    /// account. Blocks for as long as the import takes.
    void importVRCX(string path)
    {
        enum long PROGRESS_EVERY = 100_000;

        string account = friendsTracker.getSelfUserId();
        VRCXReader reader;
        try reader = new VRCXReader(path, account);
        catch (Exception e)
        {
            logError("VRCX import: %s", e.msg);
            return;
        }

        ImportSession session;
        {
            importMutex.lock();
            scope(exit) importMutex.unlock();
            string error;
            session = openImport(null, "vrcx", account, error);
            if (session is null)
            {
                logError("VRCX import: %s", error);
                return;
            }
        }

        // Somebody expecting all of VRCX's history should hear before it
        // runs that most of it may be left out on purpose.
        logInfo("VRCX import from '%s': only periods vrcd was not recording are imported. " ~
            "Skipped: %d recorded period(s)%s, %d earlier import(s).",
            path, session.recorded.length,
            session.recorded.length ? " since " ~ session.recorded[0].from : "",
            session.imported.length);

        JSONValue[] batch;
        long outside;
        long rejected;
        long seen;

        void flush()
        {
            importMutex.lock();
            scope(exit) importMutex.unlock();
            rejected += feedImport(session, batch).rejected;
            batch.length = 0;
        }

        try
        {
            foreach (ref VRCXEvent ev; reader)
            {
                if (++seen % PROGRESS_EVERY == 0)
                    logInfo("VRCX import: %d row(s) read", seen);
                if (findRange(session.accept, ev.receivedAt) < 0)
                {
                    ++outside;
                    continue;
                }
                batch ~= ev.toJSON();
                if (batch.length == IMPORT_BATCH_MAX)
                    flush();
            }
            if (batch.length)
                flush();
        }
        catch (Exception e)
        {
            logError("VRCX import failed, undoing it: %s", e.msg);
            importMutex.lock();
            scope(exit) importMutex.unlock();
            if (dropImport(session) > 0)
                resetEvents();
            return;
        }

        importMutex.lock();
        scope(exit) importMutex.unlock();
        long total = closeImport(session);
        if (total > 0)
            resetEvents();
        logInfo("VRCX import %d: %d event(s) stored, %d in recorded or imported periods, " ~
            "%d rejected, %d row(s) with no vrcd equivalent",
            session.id, total, outside, rejected, reader.skipped);
        if (total > 0)
            logInfo("Undo with: --undo-import %d", session.id);
    }

    /// Start a new event epoch and tell every client to drop its feed and
    /// catch up again. For after the event history has been rewritten.
    void resetEvents()
    {
        string line = buildEventsReset(store.bumpEventsEpoch());

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        foreach (client; clients)
            if (client.authenticated)
                client.sendLine(line);
    }

    /// Broadcast the current self snapshot to all authenticated clients.
    void broadcastSelf()
    {
        JSONValue self = friendsTracker.buildSelfMessage();
        if (self.type == JSONType.null_)
            return;
        string line = self.toString() ~ "\n";

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        foreach (client; clients)
            if (client.authenticated)
                client.sendLine(line);
    }

    /// Tell every authenticated client the note on this user changed.
    void broadcastUserNote(string userId, string note)
    {
        string line = JSONValue([
            "type":    JSONValue("user_note"),
            "user_id": JSONValue(userId),
            "note":    JSONValue(note),
        ]).toString() ~ "\n";

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        foreach (client; clients)
            if (client.authenticated)
                client.sendLine(line);
    }

    /// Broadcast current status to all authenticated clients.
    void broadcastStatus()
    {
        string line = buildStatusMessage().toString() ~ "\n";

        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        size_t delivered;
        foreach (client; clients)
        {
            if (client.authenticated)
            {
                client.sendLine(line);
                ++delivered;
            }
        }
        logDebugging("broadcastStatus: vrchatConnected=%s clients=%d/%d",
            vrchatConnected, delivered, clients.length);
    }

    /// Build a status JSON message.
    JSONValue buildStatusMessage()
    {
        JSONValue msg = JSONValue([
            "type": JSONValue("status"),
            "vrchat_connected": JSONValue(vrchatConnected),
        ]);
        if (vrchatLastError)
            msg["vrchat_last_error"] = JSONValue(vrchatLastError);
        if (rateLimiter)
        {
            int remaining = rateLimiter.getRemaining();
            int max = rateLimiter.getMax();
            if (remaining >= 0)
                msg["ratelimit_remaining"] = JSONValue(remaining);
            if (max > 0)
                msg["ratelimit_max"] = JSONValue(max);
            if (rateLimiter.isBlocked())
                msg["rate_limited"] = JSONValue(true);
        }
        return msg;
    }

private:
    void acceptLoop(ushort listenOnPort, bool useTls)
    {
        TcpSocket listener = new TcpSocket();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress(bindAddr, listenOnPort));
        listener.listen(5);
        listener.blocking = true;

        logInfo("API server listening on %s:%d%s", bindAddr, listenOnPort,
            useTls ? " (TLS)" : "");

        while (running)
        {
            Socket clientSock = listener.accept();
            if (clientSock is null)
                continue;

            string remote = clientSock.remoteAddress().toString();
            logInfo("Client connected from %s%s", remote, useTls ? " (TLS)" : "");

            // Every broadcast sends to each client while holding clientsMutex,
            // so a client that stops reading would otherwise block in send()
            // once its window fills and take the whole server with it: no
            // events for anyone, and acceptLoop stuck registering the next
            // connection. A bounded timeout turns that into one dropped client.
            clientSock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO,
                SEND_TIMEOUT);

            Stream stream;
            if (useTls)
            {
                try
                    stream = new TLSServerStream(clientSock, sslCtx);
                catch (Exception e)
                {
                    logWarn("TLS handshake failed from %s: %s", remote, e.msg);
                    clientSock.close();
                    continue;
                }
            }
            else
                stream = new PlainStream(clientSock);

            ClientHandler handler = new ClientHandler(stream, this);

            clientsMutex.lock();
            clients ~= handler;
            size_t total = clients.length;
            clientsMutex.unlock();
            logDebugging("acceptLoop: new client %s; total=%d", remote, total);

            Thread t = new Thread(&handler.run);
            t.isDaemon = true;
            t.start();
        }

        listener.close();
        logDebugging("acceptLoop: listener closed");
    }

    void removeClient(ClientHandler handler)
    {
        clientsMutex.lock();
        scope(exit) clientsMutex.unlock();

        ClientHandler[] updated;
        foreach (c; clients)
            if (c !is handler)
                updated ~= c;
        clients = updated;
    }

    void reseedLoop()
    {
        logInfo("Re-seed worker started (interval=%d minutes)",
            reseedInterval.total!"minutes");

        while (running)
        {
            bool signaled;
            reseedSignalMutex.lock();
            if (reseedRequested == false)
            {
                reseedSignalCond.wait(reseedInterval);
            }
            signaled = reseedRequested;
            reseedRequested = false;
            reseedSignalMutex.unlock();

            if (running == false)
                break;

            if (reseedCallback is null)
            {
                logWarn("Re-seed worker: no callback installed, skipping");
                continue;
            }

            logInfo("Re-seed worker: starting pass (signaled=%s)", signaled);
            try
            {
                reseedCallback();
                broadcastFriendsSnapshot(true);

                // The inbox re-seeds on the same rhythm: the disconnect gap
                // that loses friend movement loses notification events too.
                string notifError;
                if (seedNotifications(notifError) == false)
                    logWarn("Re-seed worker: notifications seed failed: %s",
                        notifError);
            }
            catch (Exception e)
            {
                logError("Re-seed worker: pass failed: %s", e.msg);
            }

            reseedSignalMutex.lock();
            lastReseedAt = MonoTime.currTime;
            firstReseed = false;
            reseedSignalMutex.unlock();
        }

        logDebugging("reseedLoop: exited");
    }
}

/// How often to send a keepalive ping to connected clients.
private enum Duration PING_INTERVAL = dur!"seconds"(30);
/// How long to wait for a pong before treating the client as dead.
private enum Duration PONG_DEADLINE  = dur!"seconds"(15);
/// How long a single send may make no progress before the client is dropped.
private enum Duration SEND_TIMEOUT   = dur!"seconds"(10);

/// How many events a catch-up replays when the client names no limit, and the
/// most it will replay when it does.
///
/// Catch-up is bounded because the event log is not: a server that has been
/// running for months holds tens of thousands of events, and replaying all of
/// them takes long enough that the keepalive gives up on a client that is
/// perfectly healthy. The backlog is not lost -- the client back-fills from
/// `fetch_older`, which is paged and asked for a page at a time.
private enum int CATCH_UP_DEFAULT_LIMIT = 1000;
/// ditto
private enum int CATCH_UP_MAX_LIMIT     = 5000;

/// Most events one `import_events` may carry.
private enum int IMPORT_BATCH_MAX = 5000;

/// Import sources accepted, and the prefix of the tag their events carry.
private immutable string[] IMPORT_SOURCES = [ "vrcx" ];

/// An import in progress. Only its owner feeds it: a client's thread, or the server's own import.
private struct ImportBatch
{
    long accepted;
    long rejected;
}

private class ImportSession
{
    ClientHandler owner;
    long id;
    string source;
    string account;
    string tag;
    TimeRange[] accept;
    TimeRange[] recorded;
    TimeRange[] imported;
    // Per accept span: events stored, and the earliest and latest of them.
    long[] rows;
    string[] first;
    string[] last;
}

/// Handles a single client connection.
private class ClientHandler
{
    Stream stream;
    APIServer server;
    bool authenticated;
    /// Reached us over a transport that is itself the credential (the stdio
    /// pipe of an embedded server), so the shared secret does not apply.
    private bool trusted;
    /// Fired once the connection ends. Only the stdio client sets it.
    void delegate() onClosed;
    private Mutex sendMutex;
    private Mutex pongMutex;
    private MonoTime lastPongAt;
    private shared bool disconnected;
    /// `MonoTime.ticks` of the last send that moved bytes. Written from
    /// whichever thread is sending and read by the ping thread, so it is an
    /// atomic rather than something under `pongMutex`: `sendLine` holds
    /// `sendMutex` while it writes this, and taking a second lock underneath
    /// the first is how a lock order gets invented by accident.
    private shared long lastSendProgressTicks;

    this(Stream stream, APIServer server, bool trusted = false)
    {
        this.stream = stream;
        this.server = server;
        this.trusted = trusted;
        this.sendMutex = new Mutex();
        this.pongMutex = new Mutex();
        this.lastPongAt = MonoTime.currTime;
    }

    void sendLine(string line)
    {
        sendMutex.lock();
        scope(exit) sendMutex.unlock();

        logTrace("sendLine: len=%d", line.length);
        // Plain TCP sockets may accept fewer bytes than requested on large
        // payloads (e.g. base64 image lines); loop until everything is out
        // or the connection dies.
        try
        {
            const(void)[] remaining = cast(const(void)[]) line;
            while (remaining.length > 0)
            {
                ptrdiff_t sent = stream.send(remaining);
                if (sent <= 0)
                {
                    // Errored or hit the send timeout part-way through a line.
                    // Half a JSON object is worse than no connection, so end
                    // it here and let the client reconnect and re-sync.
                    logWarn("sendLine: stalled with %d of %d bytes left, dropping client",
                        remaining.length, line.length);
                    stream.shutdown();
                    break;
                }
                remaining = remaining[sent .. $];
                atomicStore(lastSendProgressTicks, MonoTime.currTime.ticks);
            }
        }
        catch (Exception e)
        {
            logDebugging("sendLine: send failed, client will be cleaned up: %s", e.msg);
            stream.shutdown();
        }
    }

    void run()
    {
        Thread pingThread = new Thread(&pingLoop);
        pingThread.isDaemon = true;
        pingThread.start();

        scope(exit)
        {
            atomicStore(disconnected, true);
            logInfo("Client disconnected");
            server.removeClient(this);
            server.abortImportOf(this);
            stream.close();
            if (onClosed)
                onClosed();
        }

        // Upload messages carry base64 image data (a 10 MB PNG is ~13.7 MB
        // in base64, plus JSON envelope); anything past this is abuse.
        enum size_t MAX_LINE_LENGTH = 32 * 1024 * 1024;

        char[8192] buf;
        string buffer;

        while (true)
        {
            ptrdiff_t received = stream.receive(buf[]);
            if (received <= 0)
                break;

            buffer ~= cast(string) buf[0 .. received];

            if (buffer.length > MAX_LINE_LENGTH)
            {
                logWarn("Client exceeded maximum line length, disconnecting");
                break;
            }

            // Process complete lines.
            while (true)
            {
                import std.string : indexOf;
                ptrdiff_t nlPos = buffer.indexOf('\n');
                if (nlPos < 0)
                    break;

                string line = buffer[0 .. nlPos].strip();
                buffer = buffer[nlPos + 1 .. $];

                if (line.length == 0)
                    continue;

                processMessage(line);
            }
        }
    }

    void processMessage(string line)
    {
        try
        {
            JSONValue msg = parseJSON(line);
            string type;
            if (const(JSONValue)* v = "type" in msg)
                type = v.str;

            // Keepalives arrive twice a minute per client and say nothing;
            // logging them buries everything else at debugging level.
            if (type != "pong" && type != "ping")
                logDebugging("processMessage: type=%s authenticated=%s len=%d",
                    type, authenticated, line.length);

            switch (type)
            {
                case "auth":
                    handleAuth(msg);
                    break;
                case "catch_up":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleCatchUp(msg);
                    break;
                case "fetch_older":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleFetchOlder(msg);
                    break;
                case "status":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    sendLine(server.buildStatusMessage().toString() ~ "\n");
                    break;
                case "get_friends":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetFriends();
                    break;
                case "refresh_friends":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleRefreshFriends();
                    break;
                case "get_world":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetWorld(msg);
                    break;
                case "get_user":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetUser(msg);
                    break;
                case "get_user_history":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetUserHistory(msg);
                    break;
                case "get_moderations":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetModerations();
                    break;
                case "moderate_user":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleModerateUser(msg);
                    break;
                case "unfriend":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleUnfriend(msg);
                    break;
                case "friend_request":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleFriendRequest(msg);
                    break;
                case "get_groups":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetGroups();
                    break;
                case "get_group":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetGroup(msg);
                    break;
                case "get_group_announcement":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetGroupAnnouncement(msg);
                    break;
                case "group_action":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGroupAction(msg);
                    break;
                case "get_group_admin":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetGroupAdmin(msg);
                    break;
                case "group_admin":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGroupAdmin(msg);
                    break;
                case "get_notifications":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetNotifications();
                    break;
                case "get_promotions":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    sendLine(server.promotionRules.buildPromotionsMessage().toString() ~ "\n");
                    break;
                case "set_promotions":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleSetPromotions(msg);
                    break;
                case "notification_action":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleNotificationAction(msg);
                    break;
                case "join_instance":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleJoinInstance(msg);
                    break;
                case "set_status":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleSetStatus(msg);
                    break;
                case "set_profile":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleSetProfile(msg);
                    break;
                case "set_note":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleSetNote(msg);
                    break;
                case "auth_response":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleAuthResponse(msg);
                    break;
                case "dap_pair_start":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    if (server.dapPairTrigger)
                        server.dapPairTrigger();
                    else
                        sendError("Drop-a-Portal not configured");
                    break;
                case "dap_pair_cancel":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    if (server.dapDelegator)
                        server.dapDelegator.cancel();
                    break;
                case "import_begin", "import_events", "import_end", "import_abort",
                    "get_imports", "import_undo":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleImport(type, msg);
                    break;
                case "get_stats":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetStats();
                    break;
                case "get_files":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetFiles(msg);
                    break;
                case "get_prints":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetPrints();
                    break;
                case "get_inventory":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetInventory(msg);
                    break;
                case "get_inventory_drops":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetInventoryDrops();
                    break;
                case "get_image":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetImage(msg);
                    break;
                case "get_badge_image":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleGetBadgeImage(msg);
                    break;
                case "delete_file":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleDeleteFile(msg);
                    break;
                case "delete_print":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleDeletePrint(msg);
                    break;
                case "set_user_icon":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleSetUserIcon(msg);
                    break;
                case "inventory_action":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleInventoryAction(msg);
                    break;
                case "upload_image":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleUploadImage(msg);
                    break;
                case "upload_print":
                    if (authenticated == false)
                    {
                        sendError("Not authenticated");
                        return;
                    }
                    handleUploadPrint(msg);
                    break;
                case "pong":
                    pongMutex.lock();
                    lastPongAt = MonoTime.currTime;
                    pongMutex.unlock();
                    break;
                default:
                    sendError("Unknown message type: " ~ type);
                    break;
            }
        }
        catch (Exception e)
        {
            sendError("Error processing: "~e.msg);
        }
    }

    void handleAuth(JSONValue msg)
    {
        string token;
        if (const(JSONValue)* v = "token" in msg)
            token = v.str;
        if (trusted || server.sharedSecret.length == 0 || token == server.sharedSecret)
        {
            JSONValue resp = JSONValue([
                "type": JSONValue("auth_ok"),
                "server_version": JSONValue(PROTOCOL_VERSION),
            ]);
            sendLine(resp.toString() ~ "\n");
            // After auth_ok: broadcasts go to authenticated clients, and one
            // landing first would answer the handshake in its place.
            authenticated = true;
            // Send current status immediately after auth.
            sendLine(server.buildStatusMessage().toString() ~ "\n");
            // Send self snapshot so the client knows its own status/description.
            JSONValue selfMsg = server.friendsTracker.buildSelfMessage();
            if (selfMsg.type != JSONType.null_)
                sendLine(selfMsg.toString() ~ "\n");
            logInfo("Client authenticated");

            // If there is a pending VRChat auth request, send it to this client.
            if (server.authDelegator && server.authDelegator.hasPendingRequest())
            {
                JSONValue authReq = server.authDelegator.getPendingRequestMessage();
                if (authReq.type != JSONType.null_)
                    sendLine(authReq.toString() ~ "\n");
            }

            // If a Drop-a-Portal pair flow is active, replay the prompt so
            // a client connecting mid-flow can show the code. Otherwise send
            // the standing pair status so the UI reflects the current state
            // (paired or not) without re-triggering the pairing feed event.
            // These are mutually exclusive: the standing status would clobber
            // the pairing prompt on the client.
            if (server.dapDelegator)
            {
                if (server.dapDelegator.hasPendingRequest())
                {
                    JSONValue dapReq = server.dapDelegator.getPendingRequestMessage();
                    if (dapReq.type != JSONType.null_)
                        sendLine(dapReq.toString() ~ "\n");
                }
                else
                {
                    JSONValue dapStat = server.dapDelegator.getPairStatusMessage();
                    if (dapStat.type != JSONType.null_)
                        sendLine(dapStat.toString() ~ "\n");
                }
            }
        }
        else
        {
            JSONValue resp = JSONValue([
                "type": JSONValue("auth_error"),
                "message": JSONValue("Invalid token"),
            ]);
            sendLine(resp.toString() ~ "\n");
            logWarn("Client auth failed");
        }
    }

    /// Replay events after `since_id`, newest `limit` of them, oldest first.
    ///
    /// A client that asked for fewer events than exist is told so: `caught_up`
    /// carries `first_id` and `gap`, so the front-end can say the history is
    /// not continuous rather than quietly drawing a feed with a hole in it.
    /// A client from before the limit existed sends none and gets the default,
    /// which is still a change in what it receives -- but every front-end caps
    /// its feed well below that anyway, so what it loses is events it would
    /// have drawn and immediately dropped.
    void handleCatchUp(JSONValue msg)
    {
        long sinceId = 0;
        if ("since_id" in msg)
        {
            JSONValue val = msg["since_id"];
            if (val.type == JSONType.integer)
                sinceId = val.get!long;
            else if (val.type == JSONType.string)
                sinceId = val.str.to!long;
        }

        int limit = CATCH_UP_DEFAULT_LIMIT;
        if (const(JSONValue)* v = "limit" in msg)
        {
            if (v.type == JSONType.integer)
                limit = cast(int) v.integer;
            else if (v.type == JSONType.string)
                limit = v.str.to!int;
        }
        if (limit <= 0)
            limit = CATCH_UP_DEFAULT_LIMIT;
        if (limit > CATCH_UP_MAX_LIMIT)
            limit = CATCH_UP_MAX_LIMIT;

        // A client naming no epoch has never been told one, and adopts
        // whatever `caught_up` says.
        long epoch = server.store.eventsEpoch();
        if (const(JSONValue)* v = "epoch" in msg)
        {
            if (v.type == JSONType.integer && v.integer != 0 && v.integer != epoch)
            {
                logInfo("Client cursor is from epoch %d, now %d; resetting", v.integer, epoch);
                sendLine(buildEventsReset(epoch));
                return;
            }
        }

        logInfo("Client catching up from event #%d (limit %d)", sinceId, limit);

        // Read before the replay: the client goes on to resume from here, and
        // anything stored after the read arrives by broadcast anyway. Not the
        // last row sent, which is the newest by time rather than by ID.
        long latestId = server.store.getLatestEventId();

        // One row past the limit: getting it back is what says the backlog was
        // truncated, and it costs one row rather than a second COUNT over a
        // table that can hold years of events.
        string[][] rows;
        foreach (row; server.store.queryEventsAfterTail(sinceId, limit + 1))
            rows ~= [row[0].to!string, row[1].to!string, row[2].to!string, row[3].to!string];

        bool gap = rows.length > limit;
        if (gap)
            rows = rows[$ - limit .. $];

        long lastId = sinceId;
        long firstId;
        foreach (string[] row; rows)
        {
            long id = row[0].to!long;
            JSONValue eventMsg = JSONValue([
                "type": JSONValue("event"),
                "id": JSONValue(id),
                "received_at": JSONValue(row[1]),
                "event_type": JSONValue(row[2]),
                "content": vrcContent(row[3]),
            ]);
            sendLine(eventMsg.toString() ~ "\n");
            if (firstId == 0)
                firstId = id;
            if (id > lastId)
                lastId = id;
        }
        if (latestId > lastId)
            lastId = latestId;

        JSONValue doneMsg = JSONValue([
            "type": JSONValue("caught_up"),
            "last_id": JSONValue(lastId),
            "epoch": JSONValue(epoch),
        ]);
        // Only meaningful when something was actually sent: with no events
        // there is no id the client could back-fill from.
        if (firstId)
        {
            doneMsg["first_id"] = JSONValue(firstId);
            doneMsg["gap"] = JSONValue(gap);
        }
        sendLine(doneMsg.toString() ~ "\n");
        logDebugging("handleCatchUp: sent %d events, firstId=%d lastId=%d gap=%s",
            rows.length, firstId, lastId, gap);
        logInfo("Client caught up to event #%d%s", lastId,
            gap ? " (older events skipped)" : "");
    }

    /// Refresh instance occupancy for every public instance that has at
    /// least one friend in it, then send the friends snapshot. Caps the
    /// number of fetches per refresh to avoid spamming the VRChat API.
    /// Send a page of events older than `before_id` for UI back-fill.
    /// Events are sent newest-first as `event_older` messages, capped at
    /// the requested limit (hard cap 500), followed by an `older_fetched`
    /// terminator carrying the oldest id in the page (or the floor sentinel).
    void handleFetchOlder(JSONValue msg)
    {
        long beforeId;
        if (const(JSONValue)* v = "before_id" in msg)
        {
            if (v.type == JSONType.integer)
                beforeId = v.integer;
            else if (v.type == JSONType.string)
                beforeId = v.str.to!long;
        }
        int limit = 100;
        if (const(JSONValue)* v = "limit" in msg)
        {
            if (v.type == JSONType.integer)
                limit = cast(int) v.integer;
            else if (v.type == JSONType.string)
                limit = v.str.to!int;
        }
        if (limit <= 0)
            limit = 100;
        if (limit > 500)
            limit = 500;

        logInfo("Client fetching older events: before=%d limit=%d", beforeId, limit);

        long oldestId = beforeId;
        long sent;
        if (beforeId > 0)
        {
            foreach (row; server.store.queryEventsBefore(beforeId, limit))
            {
                long id = row[0].to!long;
                JSONValue eventMsg = JSONValue([
                    "type": JSONValue("event_older"),
                    "id": JSONValue(id),
                    "received_at": JSONValue(row[1].to!string),
                    "event_type": JSONValue(row[2].to!string),
                    "content": vrcContent(row[3].to!string),
                ]);
                sendLine(eventMsg.toString() ~ "\n");
                oldestId = id;
                ++sent;
            }
        }

        JSONValue doneMsg = JSONValue([
            "type": JSONValue("older_fetched"),
            "before_id": JSONValue(beforeId),
            "oldest_id": JSONValue(oldestId),
            "count": JSONValue(sent),
        ]);
        sendLine(doneMsg.toString() ~ "\n");
        logDebugging("handleFetchOlder: sent %d events, before=%d oldest=%d",
            sent, beforeId, oldestId);
    }

    /// Reply to `get_friends`: the tracker's current roster, with instance
    /// occupancy topped up first.
    ///
    /// This does *not* re-read the roster from VRChat. The tracker is fed by
    /// the WebSocket and by the periodic re-seed, and that is what a caller
    /// gets here; only the n_users/capacity counts are refreshed, for the
    /// handful of locations whose cache entries have lapsed. It is the cheap
    /// call, used on connect and whenever a front-end wants the snapshot
    /// again. `refresh_friends` is the one that goes back to VRChat.
    void handleGetFriends()
    {
        enum int INSTANCE_REFRESH_CAP = 20;

        if (server.instanceCache && server.apiMutex)
        {
            // Gather unique resolvable locations from the current tracker
            // state. This snapshot is cheap and doesn't hold the API mutex.
            JSONValue pre = server.friendsTracker.buildFriendsMessage();
            string[] toRefresh;
            bool[string] seen;
            if (JSONValue* v = "instances" in pre)
            {
                foreach (ref JSONValue grp; v.array)
                {
                    // Prefer the full location (with ~type(usr) qualifier);
                    // /instances/{loc} only returns accurate n_users when the
                    // access type is present. Fall back to instance_id (the
                    // canonical form) for older snapshots that lack it.
                    string loc;
                    if (const(JSONValue)* l = "location" in grp)
                        loc = l.str;
                    if (loc.length == 0)
                        if (const(JSONValue)* l = "instance_id" in grp)
                            loc = l.str;
                    if (InstanceCache.isResolvable(loc) == false)
                        continue;
                    if (loc in seen)
                        continue;
                    seen[loc] = true;
                    toRefresh ~= loc;
                    if (toRefresh.length >= INSTANCE_REFRESH_CAP)
                        break;
                }
            }

            if (toRefresh.length > 0)
            {
                synchronized (server.apiMutex)
                {
                    foreach (string loc; toRefresh)
                    {
                        // Respect rate limit, stop early if we get blocked.
                        if (server.rateLimiter && server.rateLimiter.isBlocked())
                        {
                            logWarn("handleGetFriends: stopping refresh, rate limited");
                            break;
                        }
                        server.instanceCache.resolveLocked(loc);
                    }
                }
            }
        }

        sendLine(server.friendsTracker.buildFriendsMessage().toString() ~ "\n");
    }

    /// Reply to `refresh_friends`: force a re-seed, the same full pull from
    /// VRChat the server otherwise only does on WebSocket reconnect and on
    /// its own timer.
    ///
    /// This exists because the tracker can drift. It is built from a stream
    /// of changes, so a frame missed while the pipeline was down leaves a
    /// friend parked wherever they last were, and nothing in the event flow
    /// ever corrects it -- the correction only arrives with the next re-seed,
    /// hours away. A front-end's REFRESH should mean what refreshing a page
    /// means, so it gets to ask for that pass.
    ///
    /// The pass runs on the re-seed worker, not here: it paginates the whole
    /// friends list under the API mutex, which is far too long to hold a
    /// client thread. So this answers immediately with whether a pass was
    /// signaled, and the roster itself arrives afterwards as the worker's
    /// `friends` broadcast -- to every front-end, since they all want the
    /// repaired state, not just the one that asked.
    ///
    /// A request turned away by the debounce still gets a snapshot, via the
    /// `get_friends` path, so the caller has something to draw and its
    /// spinner resolves rather than waiting on a broadcast that is not coming.
    void handleRefreshFriends()
    {
        long retryAfter;
        bool started = server.requestReseed(retryAfter);

        JSONValue resp = JSONValue([
            "type": JSONValue("friends_refresh"),
            "started": JSONValue(started),
            "retry_after": JSONValue(retryAfter),
        ]);
        sendLine(resp.toString() ~ "\n");

        logDebugging("handleRefreshFriends: started=%s retry_after=%d",
            started, retryAfter);

        if (started == false)
            handleGetFriends();
    }

    void handleGetWorld(JSONValue msg)
    {
        string worldId;
        if (const(JSONValue)* v = "world_id" in msg)
            worldId = v.str;
        if (worldId.length == 0)
        {
            sendError("Missing world_id");
            return;
        }

        CachedWorld world;
        if (server.worldCache)
            world = server.worldCache.details(worldId);
        string worldName = world.found ? world.name : worldId;

        logDebugging("handleGetWorld: worldId=%s resolved=%s", worldId, worldName);

        JSONValue resp = JSONValue([
            "type": JSONValue("world"),
            "world_id": JSONValue(worldId),
            "world_name": JSONValue(worldName),
            "success": JSONValue(world.found),
        ]);
        if (world.found)
            resp["world"] = worldJSON(world);
        else
            resp["error"] = JSONValue(server.worldCache ? "World unavailable" : "No world cache");
        sendLine(resp.toString() ~ "\n");
    }

    /// Reply to `get_user`: one person's full profile -- bio, links, badges,
    /// trust rank, when they joined.
    ///
    /// None of this is in the roster. It changes on a different timescale than
    /// where somebody is standing, so carrying it in a broadcast sent on every
    /// friend movement would be paying for it hundreds of times over. It is
    /// asked for when a profile is opened instead.
    ///
    /// And it is the only way to see somebody who is not a friend at all,
    /// which is the case this exists for: a friend request arrives as a name
    /// and an ID, and there is nothing else to decide on.
    ///
    /// Failures are reported inside the `user` message rather than as an
    /// `error`, so a front-end's loading state resolves either way -- and so a
    /// front-end can tell which request failed, which a bare `error` cannot
    /// say.
    void handleGetUser(JSONValue msg)
    {
        string userId;
        if (const(JSONValue)* v = "user_id" in msg)
            userId = v.str;

        void sendUser(JSONValue profile, string error)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("user"),
                "user_id": JSONValue(userId),
                "success": JSONValue(error.length == 0),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            else
                result["user"] = profile;
            sendLine(result.toString() ~ "\n");
        }

        // A group notification puts a group ID where a user ID goes, so this
        // is a shape check as much as a path guard.
        if (isUserId(userId) == false)
        {
            sendUser(JSONValue.init, "Not a user ID");
            return;
        }

        if (server.standIn)
        {
            JSONValue user = server.standIn.user(userId);
            if (user.type == JSONType.object)
                sendUser(buildUserProfile(user), null);
            else
                sendUser(JSONValue.init, "Not in the mock scenario");
            return;
        }

        JSONValue cached;
        string cachedError;
        if (server.userProfiles.lookup(userId, cached, cachedError))
        {
            sendUser(cached, cachedError);
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendUser(JSONValue.init, server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        // Not remembered as a failure: being rate limited says nothing about
        // this user, and the block lifts on its own.
        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendUser(JSONValue.init, "Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp = server.httpClient.get("/users/" ~ userId);
            logDebugging("handleGetUser: VRC GET /users/%s -> HTTP %d",
                userId, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }

            if (resp.code < 200 || resp.code >= 300)
            {
                string error = "HTTP " ~ resp.code.to!string;
                server.userProfiles.storeFailure(userId, error);
                sendUser(JSONValue.init, error);
                return;
            }

            JSONValue user = parseJSON(resp.text);
            if (user.type != JSONType.object)
            {
                sendUser(JSONValue.init, "Unexpected user response");
                return;
            }

            JSONValue profile = buildUserProfile(user);
            server.userProfiles.store(userId, profile);
            sendUser(profile, null);
        }
        catch (Exception e)
        {
            sendUser(JSONValue.init, e.msg);
        }
    }

    /// Reply to `get_user_history`: one person's history out of the event log.
    ///
    /// Its own request rather than part of `user`, which is cached at three
    /// levels and fails whenever VRChat does. This is never cached and never
    /// asks VRChat. Failures are reported inside the reply, as with `user`.
    void handleGetUserHistory(JSONValue msg)
    {
        import std.datetime.systime : Clock;
        import server.history : buildHistory, HISTORY_TYPES, SELF_HISTORY_TYPES;

        string userId;
        if (const(JSONValue)* v = "user_id" in msg)
            if (v.type == JSONType.string)
                userId = v.str;

        JSONValue result = JSONValue([
            "type": JSONValue("user_history"),
            "user_id": JSONValue(userId),
            "success": JSONValue(false),
        ]);

        Database store = server.store;
        if (isUserId(userId) == false)
            result["error"] = JSONValue("Not a user ID");
        else if (store is null)
            result["error"] = JSONValue("No database");
        if ("error" in result)
        {
            sendLine(result.toString() ~ "\n");
            return;
        }

        string now = toISO(Clock.currTime());
        TimeRange[] recorded = mergeRanges(
            recordedRanges(store.connectionLog(), &store.lastLiveEventIn, now));
        TimeRange[] covered = mergeRanges(recorded ~ store.importedRanges());

        string selfId = server.friendsTracker.getSelfUserId();
        EventRow[] theirs = store.userEvents(userId, HISTORY_TYPES);
        EventRow[] mine = store.userEvents(selfId, SELF_HISTORY_TYPES);

        // Database only: a world never fetched stays an ID, not a VRChat call.
        string worldName(string worldId)
        {
            if (server.worldCache)
            {
                string name = server.worldCache.tryGet(worldId);
                if (name.length)
                    return name;
            }
            CachedWorld world = store.getCachedWorld(worldId);
            return world.name;
        }

        JSONValue history = buildHistory(theirs, mine, covered, recorded, now, &worldName);
        if (userId == selfId)
            history.object.remove("together");

        result["success"] = JSONValue(true);
        result["history"] = history;
        sendLine(result.toString() ~ "\n");
        logDebugging("handleGetUserHistory: user=%s rows=%d mine=%d",
            userId, theirs.length, mine.length);
    }

    /// Reply to `get_notifications`: send the server-side inbox.
    ///
    /// The server keeps the inbox itself -- seeded from VRChat's listings at
    /// startup and on every re-seed pass, then maintained from the WebSocket
    /// events -- so this answers from memory and a front-end connecting late
    /// still sees what arrived while nobody was watching. Only when no seed
    /// has ever succeeded (startup rate-limited, VRChat down) does this retry
    /// it. Failures are reported inside the `notifications` message (not via
    /// `error`) so the client's loading state resolves.
    void handleGetNotifications()
    {
        if (server.notificationsTracker.isSeeded() == false)
        {
            string error;
            if (server.seedNotifications(error) == false)
            {
                JSONValue result = JSONValue([
                    "type": JSONValue("notifications"),
                    "notifications": JSONValue.emptyArray,
                    "error": JSONValue(error),
                ]);
                sendLine(result.toString() ~ "\n");
                return;
            }
        }

        sendLine(server.notificationsTracker.buildNotificationsMessage()
            .toString() ~ "\n");
    }

    void handleNotificationAction(JSONValue msg)
    {
        string notifId;
        if (const(JSONValue)* v = "notification_id" in msg)
            notifId = v.str;
        string action;
        if (const(JSONValue)* v = "action" in msg)
            action = v.str;

        // Which notification system answers this one. Absent means v1, which
        // is what every front-end older than protocol 5 sends.
        int apiVersion = 1;
        if (const(JSONValue)* v = "api_version" in msg)
            if (v.type == JSONType.integer)
                apiVersion = cast(int)v.integer;

        // A v2 notification names its own buttons, so the answer is whichever
        // response the user pressed rather than a fixed accept.
        string responseType, responseData;
        if (const(JSONValue)* v = "response_type" in msg)
            if (v.type == JSONType.string)
                responseType = v.str;
        if (const(JSONValue)* v = "response_data" in msg)
            if (v.type == JSONType.string)
                responseData = v.str;

        // A boop is answered with a boop of our own, sent to the person rather
        // than posted back to the notification: VRCX does the same, and what
        // VRChat makes of a `boop` response type is documented nowhere.
        string userId, emojiId, itemId;
        long emojiVersion;
        if (const(JSONValue)* v = "user_id" in msg)
            if (v.type == JSONType.string)
                userId = v.str;
        if (const(JSONValue)* v = "emoji_id" in msg)
            if (v.type == JSONType.string)
                emojiId = v.str;
        if (const(JSONValue)* v = "emoji_version" in msg)
            if (v.type == JSONType.integer)
                emojiVersion = v.integer;
        if (const(JSONValue)* v = "inventory_item_id" in msg)
            if (v.type == JSONType.string)
                itemId = v.str;

        if (notifId.length == 0 || action.length == 0)
        {
            sendError("Missing notification_id or action");
            return;
        }

        // A promoted entry is ours, not VRChat's: dismissing it is the only
        // action it has, and the answer is local.
        if (notifId.startsWith(PROMOTED_ID_PREFIX))
        {
            bool removed = action == "hide" && server.notificationsTracker.remove([ notifId ]);
            JSONValue result = JSONValue([
                "type": JSONValue("notification_action_result"),
                "notification_id": JSONValue(notifId),
                "action": JSONValue(action),
                "success": JSONValue(removed),
            ]);
            if (removed == false)
                result["error"] = JSONValue(action == "hide" ? "Already dismissed" : "Only dismiss applies");
            sendLine(result.toString() ~ "\n");
            if (removed)
            {
                server.savePromoted();
                server.broadcastNotificationsSnapshot();
            }
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            // A result rather than an error, so the front-end releases the row it holds pending.
            sendLine(JSONValue([
                "type": JSONValue("notification_action_result"),
                "notification_id": JSONValue(notifId),
                "action": JSONValue(action),
                "success": JSONValue(false),
                "error": JSONValue(server.noClientError()),
            ]).toString() ~ "\n");
            return;
        }

        // Map action to VRChat API endpoint. The two systems share no
        // endpoints: v1 hides with a PUT, v2 deletes, and only v2 responds.
        string path;
        string method = "PUT";
        string hidePath, hideMethod;
        if (apiVersion >= 2)
        {
            hidePath = "/notifications/" ~ notifId;
            hideMethod = "DELETE";
        }
        else
        {
            hidePath = "/auth/user/notifications/" ~ notifId ~ "/hide";
            hideMethod = "PUT";
        }
        switch (action)
        {
            case "accept":
                if (apiVersion >= 2)
                {
                    sendError("A v2 notification is answered with respond");
                    return;
                }
                path = "/auth/user/notifications/" ~ notifId ~ "/accept";
                break;
            case "hide":
                path = hidePath;
                method = hideMethod;
                break;
            case "boop":
                // The sender ends up in a path, and a group notification puts
                // a `grp_` ID where the person would be.
                if (userId.startsWith("usr_") == false || userId.indexOf('/') >= 0)
                {
                    sendError("A boop needs a user_id");
                    return;
                }
                path = "/users/" ~ userId ~ "/boop";
                method = "POST";
                break;
            case "respond":
                if (apiVersion < 2)
                {
                    sendError("A v1 notification has no responses");
                    return;
                }
                if (responseType.length == 0)
                {
                    sendError("Missing response_type");
                    return;
                }
                path = "/notifications/" ~ notifId ~ "/respond";
                method = "POST";
                break;
            default:
                sendError("Unknown action: " ~ action);
                return;
        }

        logDebugging("handleNotificationAction: action=%s notifId=%s %s %s",
            action, notifId, method, path);

        // Call VRChat API (serialized via mutex).
        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        // Wait out any active rate limit before calling.
        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendError("Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp;
            switch (method)
            {
                case "DELETE":
                    resp = server.httpClient.del(path);
                    break;
                case "POST":
                    JSONValue payload;
                    if (action == "boop")
                    {
                        // No emoji at all is a plain boop, which VRChat takes.
                        // An inventory emoji goes alone: VRChat takes either
                        // it or an emoji ID, not both.
                        payload = JSONValue.emptyObject;
                        if (itemId.length)
                            payload["inventoryItemId"] = JSONValue(itemId);
                        else if (emojiId.length)
                        {
                            payload["emojiId"] = JSONValue(emojiId);
                            if (emojiVersion > 0)
                                payload["emojiVersion"] = JSONValue(emojiVersion);
                        }
                    }
                    else
                        payload = JSONValue([
                            "responseType": JSONValue(responseType),
                            "responseData": JSONValue(responseData),
                        ]);
                    resp = server.httpClient.postJSON(path, payload.toString());
                    break;
                default:
                    resp = server.httpClient.putJSON(path);
            }
            logDebugging("handleNotificationAction: VRC %s %s -> HTTP %d",
                method, path, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            bool success = resp.code >= 200 && resp.code < 300;
            // For hide, treat 404 as success: the notification is already
            // gone from VRChat (e.g. the friend request was accepted on
            // another client), which is the desired end state.
            if (success == false && action == "hide" && resp.code == 404)
                success = true;

            // VRChat leaves an answered boop in the inbox, so it is dismissed
            // here. Best effort: the boop went, which is what the result
            // reports, and a row left behind is one dismiss away.
            bool resolved = success;
            if (success && action == "boop")
            {
                HTTPResponse hresp = hideMethod == "DELETE" ?
                    server.httpClient.del(hidePath) :
                    server.httpClient.putJSON(hidePath);
                logDebugging("handleNotificationAction: VRC %s %s -> HTTP %d",
                    hideMethod, hidePath, hresp.code);
                if (server.rateLimiter)
                    server.rateLimiter.update(hresp);
                resolved = (hresp.code >= 200 && hresp.code < 300) || hresp.code == 404;
            }

            JSONValue result = JSONValue([
                "type": JSONValue("notification_action_result"),
                "notification_id": JSONValue(notifId),
                "action": JSONValue(action),
                "success": JSONValue(success),
            ]);
            if (success == false)
                result["error"] = JSONValue("HTTP " ~ resp.code.to!string);
            sendLine(result.toString() ~ "\n");

            // Resolve the row in the server-side inbox now: VRChat's own
            // hide/response echo arrives whenever it arrives, and the other
            // front-ends should stop offering buttons for an answered
            // notification immediately.
            if (resolved && server.notificationsTracker.remove([ notifId ]))
                server.broadcastNotificationsSnapshot();
        }
        catch (Exception e)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("notification_action_result"),
                "notification_id": JSONValue(notifId),
                "action": JSONValue(action),
                "success": JSONValue(false),
            ]);
            result["error"] = JSONValue(e.msg);
            sendLine(result.toString() ~ "\n");
        }
    }

    /// Self-invite the logged-in user to an instance ("Self-Invite" join).
    /// VRChat sends the account an invite to the given location, which the
    /// user then accepts in-game. Works on every platform (no URI handler or
    /// named pipe), so it is the cross-platform / Proton-friendly join path.
    void handleJoinInstance(JSONValue msg)
    {
        string location;
        if (const(JSONValue)* v = "location" in msg)
            location = v.str;

        if (location.length == 0)
        {
            sendError("Missing location");
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendError(server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendError("Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            // Restricted instances (friends/private/invite) require the
            // instance's shortName in the invite body; fetch it first. A
            // failure here is non-fatal: public instances self-invite fine
            // without it, so fall through and let the POST decide.
            string shortName;
            HTTPResponse snResp = server.httpClient.get(
                "/instances/" ~ location ~ "/shortName");
            if (server.rateLimiter)
                server.rateLimiter.update(snResp);
            if (snResp.code >= 200 && snResp.code < 300)
            {
                try
                {
                    JSONValue sn = parseJSON(snResp.text);
                    if (const(JSONValue)* v = "shortName" in sn)
                        shortName = v.str;
                }
                catch (Exception) {}
            }

            string body_;
            if (shortName.length > 0)
                body_ = JSONValue(["shortName": JSONValue(shortName)]).toString();

            HTTPResponse resp = server.httpClient.postJSON(
                "/invite/myself/to/" ~ location, body_);
            logDebugging("handleJoinInstance: POST /invite/myself/to/%s -> HTTP %d",
                location, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            bool success = resp.code >= 200 && resp.code < 300;

            JSONValue result = JSONValue([
                "type": JSONValue("join_instance_result"),
                "location": JSONValue(location),
                "success": JSONValue(success),
            ]);
            if (success == false)
                result["error"] = JSONValue("HTTP " ~ resp.code.to!string);
            sendLine(result.toString() ~ "\n");
        }
        catch (Exception e)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("join_instance_result"),
                "location": JSONValue(location),
                "success": JSONValue(false),
            ]);
            result["error"] = JSONValue(e.msg);
            sendLine(result.toString() ~ "\n");
        }
    }

    void handleSetStatus(JSONValue msg)
    {
        // Either or both of status / status_description may be provided.
        // An omitted field means "leave unchanged".
        bool haveStatus;
        string status;
        if (const(JSONValue)* v = "status" in msg)
            if (v.type == JSONType.string)
            {
                status = v.str;
                haveStatus = true;
            }

        bool haveDesc;
        string desc;
        if (const(JSONValue)* v = "status_description" in msg)
            if (v.type == JSONType.string)
            {
                desc = v.str;
                haveDesc = true;
            }

        if (haveStatus == false && haveDesc == false)
        {
            sendError("set_status: nothing to update");
            return;
        }

        // VRChat only accepts these four values from the client.
        if (haveStatus)
        {
            switch (status)
            {
                case "active":
                case "join me":
                case "ask me":
                case "busy":
                    break;
                default:
                    sendError("set_status: invalid status '" ~ status ~ "'");
                    return;
            }
        }

        string selfId = server.friendsTracker.getSelfUserId();
        if (selfId.length == 0)
        {
            sendError("set_status: self user id not known yet");
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendError(server.noClientError());
            return;
        }

        JSONValue payload = parseJSON("{}");
        if (haveStatus)
            payload["status"] = JSONValue(status);
        if (haveDesc)
            payload["statusDescription"] = JSONValue(desc);

        string path = "/users/" ~ selfId;
        logDebugging("handleSetStatus: PUT %s body=%s", path, payload.toString());

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendError("Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp = server.httpClient.putJSON(path, payload.toString());
            logDebugging("handleSetStatus: VRC PUT %s -> HTTP %d", path, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            bool success = resp.code >= 200 && resp.code < 300;

            JSONValue result = JSONValue([
                "type": JSONValue("set_status_result"),
                "success": JSONValue(success),
            ]);

            if (success)
            {
                // Update the tracker's self entry so the next self snapshot
                // reflects the new values immediately. Use values from the
                // response when present (canonical), otherwise fall back to
                // what we sent.
                string newStatus = status;
                string newDesc = desc;
                try
                {
                    JSONValue user = parseJSON(resp.text);
                    if (const(JSONValue)* v = "status" in user)
                        if (v.type == JSONType.string)
                            newStatus = v.str;
                    if (const(JSONValue)* v = "statusDescription" in user)
                        if (v.type == JSONType.string)
                            newDesc = v.str;
                }
                catch (Exception) {}

                server.friendsTracker.applySelfStatus(
                    haveStatus, newStatus, haveDesc, newDesc);
                server.broadcastSelf();
            }
            else
            {
                result["error"] = JSONValue("HTTP " ~ resp.code.to!string);
            }
            sendLine(result.toString() ~ "\n");
        }
        catch (Exception e)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("set_status_result"),
                "success": JSONValue(false),
            ]);
            result["error"] = JSONValue(e.msg);
            sendLine(result.toString() ~ "\n");
        }
    }

    /// Reply to `set_profile`: change the parts of a VRChat profile that its
    /// owner writes about themselves -- the bio, the links pinned under it,
    /// pronouns, and the languages they speak.
    ///
    /// Every field is optional and an omitted one is left alone, the same rule
    /// `set_status` follows and for the same reason: a front-end sends what its
    /// editor changed, not the whole profile, so two browsers open on different
    /// fields do not overwrite each other with what they last read.
    ///
    /// Languages do not ride in that call. VRChat keeps them as `language_*`
    /// entries in the user's tag list, which also carries trust rank and
    /// moderation marks -- writing that list wholesale would mean sending back
    /// tags that are VRChat's to set, and getting one wrong is how an account
    /// loses its rank. There are add/remove endpoints for exactly this, and
    /// they take the difference, which is why the current tags are read first.
    ///
    /// Every failure, including a refused field, is reported inside
    /// `set_profile_result` rather than as an `error`: the front-end's editor
    /// is waiting on that message specifically, and a bare `error` would leave
    /// it saving forever.
    void handleSetProfile(JSONValue msg)
    {
        import std.range : walkLength;

        void sendResult(bool success, string error)
        {
            JSONValue result = JSONValue([
                "type":    JSONValue("set_profile_result"),
                "success": JSONValue(success),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            sendLine(result.toString() ~ "\n");
        }

        // Reading a field is separate from it being empty: an empty bio is how
        // a bio is cleared, and an absent one is how it is left alone.
        bool haveBio, havePronouns, haveLinks, haveLanguages;
        string bio, pronouns;
        string[] links, languages;

        if (const(JSONValue)* v = "bio" in msg)
            if (v.type == JSONType.string)
            {
                bio = v.str;
                haveBio = true;
            }

        if (const(JSONValue)* v = "pronouns" in msg)
            if (v.type == JSONType.string)
            {
                pronouns = strip(v.str);
                havePronouns = true;
            }

        if (const(JSONValue)* v = "bio_links" in msg)
            if (v.type == JSONType.array)
            {
                haveLinks = true;
                foreach (const(JSONValue) link; v.array)
                {
                    if (link.type != JSONType.string)
                        continue;

                    // A blank row in the editor is a row somebody has not
                    // filled in yet, not a link they want VRChat to show.
                    string url = strip(link.str);
                    if (url.length > 0)
                        links ~= url;
                }
            }

        if (const(JSONValue)* v = "languages" in msg)
            if (v.type == JSONType.array)
            {
                haveLanguages = true;
                foreach (const(JSONValue) code; v.array)
                {
                    if (code.type == JSONType.string && code.str.length > 0)
                        languages ~= code.str;
                }
            }

        if (haveBio == false && havePronouns == false && haveLinks == false &&
            haveLanguages == false)
        {
            sendResult(false, "set_profile: nothing to update");
            return;
        }

        // VRChat's own limits, checked here so a typo costs no call. Counted in
        // code points rather than bytes: VRChat counts characters, and a bio
        // in a language that does not fit in ASCII would otherwise be refused
        // at a third of its real length.
        if (haveBio && walkLength(bio) > PROFILE_BIO_MAX)
        {
            sendResult(false, "Bio is longer than " ~
                PROFILE_BIO_MAX.to!string() ~ " characters");
            return;
        }
        if (havePronouns && walkLength(pronouns) > PROFILE_PRONOUNS_MAX)
        {
            sendResult(false, "Pronouns are longer than " ~
                PROFILE_PRONOUNS_MAX.to!string() ~ " characters");
            return;
        }
        if (links.length > PROFILE_LINKS_MAX)
        {
            sendResult(false, "VRChat takes at most " ~
                PROFILE_LINKS_MAX.to!string() ~ " profile links");
            return;
        }
        foreach (string url; links)
        {
            // The front-ends put these in an anchor, so a scheme that is not a
            // link is refused before it can be stored as one.
            if (isProfileLink(url) == false)
            {
                sendResult(false, "Not an http(s) link: " ~ url);
                return;
            }
        }
        if (languages.length > PROFILE_LANGUAGES_MAX)
        {
            sendResult(false, "VRChat takes at most " ~
                PROFILE_LANGUAGES_MAX.to!string() ~ " languages");
            return;
        }
        foreach (string code; languages)
        {
            if (isLanguageCode(code) == false)
            {
                sendResult(false, "Not a language code: " ~ code);
                return;
            }
        }

        string selfId = server.friendsTracker.getSelfUserId();
        if (selfId.length == 0)
        {
            sendResult(false, "set_profile: self user id not known yet");
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendResult(false, server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendResult(false, "Rate limited by VRChat, try again later");
            return;
        }

        string path = "/users/" ~ selfId;

        // Tags as VRChat has them right now, kept across requests, so `.idup`:
        // ddcurl hands back a view of its own buffer and std.json slices
        // strings straight out of it, both of which the next request reuses.
        string[] currentTags;
        void readTags(string body_)
        {
            currentTags = null;
            JSONValue user = parseJSON(body_);
            if (user.type != JSONType.object)
                return;
            if (const(JSONValue)* v = "tags" in user)
                if (v.type == JSONType.array)
                    foreach (const(JSONValue) tag; v.array)
                    {
                        if (tag.type == JSONType.string)
                            currentTags ~= tag.str.idup;
                    }
        }

        // Whatever landed before something else failed still landed. A bio
        // VRChat took is a bio the roster and the cached profile are now wrong
        // about, so the answer -- success or not -- goes out behind the same
        // bookkeeping a clean run does.
        bool wroteFields, wroteTags;
        void finish(bool ok, string error)
        {
            if (wroteFields)
                server.friendsTracker.applySelfProfile(haveBio, bio,
                    havePronouns, pronouns, haveLinks, links);

            // Languages are not in the self snapshot at all, and neither is a
            // field that was cleared -- an empty one there reads as "nothing to
            // say" rather than as the new value. Both are read back from the
            // profile, which has just become wrong.
            if (wroteFields || wroteTags)
            {
                server.userProfiles.forget(selfId);
                server.broadcastSelf();
            }
            sendResult(ok, error);
        }

        try
        {
            bool haveFields = haveBio || havePronouns || haveLinks;
            if (haveFields)
            {
                JSONValue payload = JSONValue.emptyObject;
                if (haveBio)
                    payload["bio"] = JSONValue(bio);
                if (havePronouns)
                    payload["pronouns"] = JSONValue(pronouns);
                if (haveLinks)
                    payload["bioLinks"] = JSONValue(links);

                logDebugging("handleSetProfile: PUT %s body=%s",
                    path, payload.toString());
                HTTPResponse resp = server.httpClient.putJSON(path,
                    payload.toString());
                logDebugging("handleSetProfile: VRC PUT %s -> HTTP %d",
                    path, resp.code);
                if (server.rateLimiter)
                {
                    server.rateLimiter.update(resp);
                    server.broadcastStatus();
                }

                if (resp.code < 200 || resp.code >= 300)
                {
                    finish(false, vrchatError(resp));
                    return;
                }
                wroteFields = true;

                // The answer is the whole user, so the tags a language change
                // has to diff against arrive without a call of their own.
                readTags(resp.text);
            }

            if (haveLanguages)
            {
                // Nothing was written above, so the tag list has to be read.
                if (haveFields == false)
                {
                    HTTPResponse resp = server.httpClient.get(path);
                    logDebugging("handleSetProfile: VRC GET %s -> HTTP %d",
                        path, resp.code);
                    if (server.rateLimiter)
                    {
                        server.rateLimiter.update(resp);
                        server.broadcastStatus();
                    }

                    if (resp.code < 200 || resp.code >= 300)
                    {
                        finish(false, vrchatError(resp));
                        return;
                    }
                    readTags(resp.text);
                }

                string[] add, remove;
                languageTagDiff(currentTags, languages, add, remove);

                // Removals first: the list is capped at three, and adding
                // before removing is how a swap hits that cap.
                foreach (string action; [ "removeTags", "addTags" ])
                {
                    string[] tags = action == "addTags" ? add : remove;
                    if (tags.length == 0)
                        continue;

                    JSONValue payload = JSONValue([ "tags": JSONValue(tags) ]);
                    string tagPath = path ~ "/" ~ action;
                    logDebugging("handleSetProfile: POST %s body=%s",
                        tagPath, payload.toString());
                    HTTPResponse resp = server.httpClient.postJSON(tagPath,
                        payload.toString());
                    logDebugging("handleSetProfile: VRC POST %s -> HTTP %d",
                        tagPath, resp.code);
                    if (server.rateLimiter)
                    {
                        server.rateLimiter.update(resp);
                        server.broadcastStatus();
                    }

                    if (resp.code < 200 || resp.code >= 300)
                    {
                        finish(false, vrchatError(resp));
                        return;
                    }
                    wroteTags = true;
                }
            }

            finish(true, null);
        }
        catch (Exception e)
        {
            finish(false, e.msg);
        }
    }

    /// Reply to `set_note`: write our private note on a user. An empty note
    /// clears it. Failures ride in `set_note_result` so the editor stops saving.
    /// On success every client gets `user_note`, since each holds its own copy
    /// of the profile the note is drawn from.
    void handleSetNote(JSONValue msg)
    {
        import std.range : walkLength;

        string userId, note;
        if (const(JSONValue)* v = "user_id" in msg)
            if (v.type == JSONType.string)
                userId = v.str;
        if (const(JSONValue)* v = "note" in msg)
            if (v.type == JSONType.string)
                note = strip(v.str);

        void sendResult(bool success, string error)
        {
            JSONValue result = JSONValue([
                "type":    JSONValue("set_note_result"),
                "user_id": JSONValue(userId),
                "success": JSONValue(success),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            sendLine(result.toString() ~ "\n");
        }

        if (isUserId(userId) == false)
        {
            sendResult(false, "Not a user ID");
            return;
        }
        if (walkLength(note) > PROFILE_NOTE_MAX)
        {
            sendResult(false, "Note is longer than " ~
                PROFILE_NOTE_MAX.to!string() ~ " characters");
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendResult(false, server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendResult(false, "Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            JSONValue payload = JSONValue([
                "targetUserId": JSONValue(userId),
                "note":         JSONValue(note),
            ]);
            HTTPResponse resp = server.httpClient.postJSON("/userNotes",
                payload.toString());
            logDebugging("handleSetNote: VRC POST /userNotes (%s) -> HTTP %d",
                userId, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }

            if (resp.code < 200 || resp.code >= 300)
            {
                sendResult(false, vrchatError(resp));
                return;
            }

            server.userProfiles.setNote(userId, note);
            server.broadcastUserNote(userId, note);
            sendResult(true, null);
        }
        catch (Exception e)
        {
            sendResult(false, e.msg);
        }
    }

    /// Replace the promotion rules and re-broadcast them. Rejected as a whole
    /// on any invalid rule, reported in the `promotions` reply. Both carry
    /// the `request_id` the save came with, if any.
    void handleSetPromotions(JSONValue msg)
    {
        JSONValue jrules;
        if (const(JSONValue)* v = "rules" in msg)
            jrules = *v;
        string requestId;
        if (const(JSONValue)* v = "request_id" in msg)
            if (v.type == JSONType.string)
                requestId = v.str;

        synchronized (server.promotionsSaveMutex)
        {
            if (string error = server.promotionRules.replace(jrules))
            {
                JSONValue reply = server.promotionRules.buildPromotionsMessage();
                reply["error"] = JSONValue(error);
                if (requestId.length > 0)
                    reply["request_id"] = JSONValue(requestId);
                sendLine(reply.toString() ~ "\n");
                return;
            }

            if (server.store)
                server.store.setState(PROMOTION_RULES_KEY,
                    server.promotionRules.buildRulesJSON().toString());
            server.broadcastPromotions(this, requestId);
        }
    }

    /// Reply to `get_moderations`: refetch the mute/block lists from VRChat
    /// and send a fresh `moderations` snapshot. Always refetches: VRChat has
    /// no WS events for player moderations, so the cache goes stale whenever
    /// the user moderates in-game, and the lists are small and rarely asked
    /// for. Failures are reported inside the `moderations` message (not via
    /// `error`) so the client's loading state resolves.
    void handleGetModerations()
    {
        void sendModerationsError(string error)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("moderations"),
                "error": JSONValue(error),
            ]);
            sendLine(result.toString() ~ "\n");
        }

        // Loaded by the scenario.
        if (server.standIn)
        {
            sendLine(server.moderationsTracker.buildModerationsMessage().toString() ~ "\n");
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendModerationsError(server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendModerationsError("Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp = server.httpClient.get("/auth/user/playermoderations");
            logDebugging("handleGetModerations: VRC GET /auth/user/playermoderations -> HTTP %d",
                resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            if (resp.code < 200 || resp.code >= 300)
            {
                sendModerationsError("HTTP " ~ resp.code.to!string);
                return;
            }

            JSONValue json = parseJSON(resp.text);
            if (json.type != JSONType.array)
            {
                sendModerationsError("Unexpected playermoderations response");
                return;
            }

            server.moderationsTracker.replaceFromAPI(json.array);
            sendLine(server.moderationsTracker.buildModerationsMessage().toString() ~ "\n");
        }
        catch (Exception e)
        {
            sendModerationsError(e.msg);
        }
    }

    /// Add or remove a player moderation (mute/unmute/block/unblock).
    /// Replies with `moderate_result`; on success also broadcasts a fresh
    /// `moderations` snapshot to all authenticated clients.
    void handleModerateUser(JSONValue msg)
    {
        string userId;
        if (const(JSONValue)* v = "user_id" in msg)
            userId = v.str;
        string action;
        if (const(JSONValue)* v = "action" in msg)
            action = v.str;

        if (userId.length == 0 || action.length == 0)
        {
            sendError("Missing user_id or action");
            return;
        }

        // VRChat wants the moderation type; the action encodes both the
        // type and the direction (add/remove).
        string moderationType;
        bool adding;
        switch (action)
        {
            case "mute":    moderationType = "mute";  adding = true;  break;
            case "unmute":  moderationType = "mute";  adding = false; break;
            case "block":   moderationType = "block"; adding = true;  break;
            case "unblock": moderationType = "block"; adding = false; break;
            default:
                sendError("Unknown moderation action: " ~ action);
                return;
        }

        // From here on failures reply with moderate_result so the client's
        // in-flight state resolves.
        void sendResult(bool success, string displayName, string error)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("moderate_result"),
                "success": JSONValue(success),
                "action": JSONValue(action),
                "user_id": JSONValue(userId),
                "display_name": JSONValue(displayName),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            sendLine(result.toString() ~ "\n");
        }

        // Best-known display name for feedback wording; the POST response
        // may improve on it below.
        string displayName = server.friendsTracker.getDisplayName(userId);
        if (displayName.length == 0)
            displayName = server.moderationsTracker.getDisplayName(userId);

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendResult(false, displayName, server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendResult(false, displayName, "Rate limited by VRChat, try again later");
            return;
        }

        JSONValue payload = JSONValue([
            "moderated": JSONValue(userId),
            "type": JSONValue(moderationType),
        ]);

        try
        {
            HTTPResponse resp;
            if (adding)
                resp = server.httpClient.postJSON("/auth/user/playermoderations", payload.toString());
            else
                resp = server.httpClient.putJSON("/auth/user/unplayermoderate", payload.toString());
            logDebugging("handleModerateUser: action=%s user=%s -> HTTP %d",
                action, userId, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            bool success = resp.code >= 200 && resp.code < 300;
            if (success == false)
            {
                sendResult(false, displayName, "HTTP " ~ resp.code.to!string);
                return;
            }

            // The created PlayerModeration object carries the canonical
            // display name; useful when moderating a non-friend.
            if (adding)
            {
                try
                {
                    JSONValue mod = parseJSON(resp.text);
                    if (const(JSONValue)* v = "targetDisplayName" in mod)
                        if (v.type == JSONType.string && v.str.length > 0)
                            displayName = v.str;
                }
                catch (Exception) {}
            }

            server.moderationsTracker.apply(action, userId, displayName);
            sendResult(true, displayName, null);
            server.broadcastModerationsSnapshot();
        }
        catch (Exception e)
        {
            sendResult(false, displayName, e.msg);
        }
    }

    /// Remove a friend. Replies with `unfriend_result`; on success also
    /// removes the friend from the tracker eagerly and broadcasts a fresh
    /// `friends` snapshot (the friend-delete WS event arrives later).
    void handleUnfriend(JSONValue msg)
    {
        string userId;
        if (const(JSONValue)* v = "user_id" in msg)
            userId = v.str;

        if (userId.length == 0)
        {
            sendError("Missing user_id");
            return;
        }

        void sendResult(bool success, string displayName, string error)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("unfriend_result"),
                "success": JSONValue(success),
                "user_id": JSONValue(userId),
                "display_name": JSONValue(displayName),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            sendLine(result.toString() ~ "\n");
        }

        string displayName = server.friendsTracker.getDisplayName(userId);

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendResult(false, displayName, server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendResult(false, displayName, "Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp = server.httpClient.del("/auth/user/friends/" ~ userId);
            logDebugging("handleUnfriend: user=%s -> HTTP %d", userId, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            bool success = resp.code >= 200 && resp.code < 300;
            // Already not a friend: the desired end state, treat as success.
            if (success == false && resp.code == 404)
                success = true;

            if (success)
            {
                server.friendsTracker.removeFriend(userId);
                // Their profile says whether they are a friend, and it just
                // stopped being true.
                server.userProfiles.forget(userId);
                sendResult(true, displayName, null);
                server.broadcastFriendsSnapshot();
            }
            else
            {
                sendResult(false, displayName, "HTTP " ~ resp.code.to!string);
            }
        }
        catch (Exception e)
        {
            sendResult(false, displayName, e.msg);
        }
    }

    /// Send (`send`) or cancel (`cancel`) a friend request. Replies with
    /// `friend_request_result`. Sending to somebody who already asked you
    /// accepts theirs, and the `friend-add` event that follows moves the roster.
    void handleFriendRequest(JSONValue msg)
    {
        string userId, action;
        if (const(JSONValue)* v = "user_id" in msg)
            if (v.type == JSONType.string)
                userId = v.str;
        if (const(JSONValue)* v = "action" in msg)
            if (v.type == JSONType.string)
                action = v.str;

        if (isUserId(userId) == false)
        {
            sendError("Bad user_id");
            return;
        }
        if (action != "send" && action != "cancel")
        {
            sendError("Unknown friend_request action: " ~ action);
            return;
        }

        void sendResult(bool success, string displayName, string error)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("friend_request_result"),
                "success": JSONValue(success),
                "action": JSONValue(action),
                "user_id": JSONValue(userId),
                "display_name": JSONValue(displayName),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            sendLine(result.toString() ~ "\n");
        }

        string displayName = server.friendsTracker.getDisplayName(userId);
        if (displayName.length == 0)
            displayName = server.moderationsTracker.getDisplayName(userId);

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendResult(false, displayName, server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendResult(false, displayName, "Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            string path = "/user/" ~ userId ~ "/friendRequest";
            HTTPResponse resp = action == "send"
                ? server.httpClient.postJSON(path, "{}")
                : server.httpClient.del(path);
            logDebugging("handleFriendRequest: %s user=%s -> HTTP %d",
                action, userId, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }

            // Whatever came back, the cached `friendRequestStatus` is now
            // either wrong or in doubt.
            server.userProfiles.forget(userId);

            if (resp.code >= 200 && resp.code < 300)
                sendResult(true, displayName, null);
            else
                sendResult(false, displayName, vrchatError(resp));
        }
        catch (Exception e)
        {
            sendResult(false, displayName, e.msg);
        }
    }

    /// Reply to `get_groups` with the user's group list, refetched from VRChat.
    /// Failures go out as a `groups` message with `error`.
    void handleGetGroups()
    {
        void sendGroupsError(string error)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("groups"),
                "error": JSONValue(error),
            ]);
            sendLine(result.toString() ~ "\n");
        }

        string selfId = server.friendsTracker.getSelfUserId();
        if (selfId.length == 0)
        {
            sendGroupsError("Own user ID not known yet");
            return;
        }

        // Loaded by the scenario.
        if (server.standIn)
        {
            sendLine(server.groupsTracker.buildGroupsMessage().toString() ~ "\n");
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendGroupsError(server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendGroupsError("Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp = server.httpClient.get("/users/" ~ selfId ~ "/groups");
            logDebugging("handleGetGroups: VRC GET /users/%s/groups -> HTTP %d",
                selfId, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            if (resp.code < 200 || resp.code >= 300)
            {
                sendGroupsError("HTTP " ~ resp.code.to!string);
                return;
            }

            JSONValue json = parseJSON(resp.text);
            if (json.type != JSONType.array)
            {
                sendGroupsError("Unexpected groups response");
                return;
            }

            server.groupsTracker.replaceFromAPI(json.array);
            sendLine(server.groupsTracker.buildGroupsMessage().toString() ~ "\n");
        }
        catch (Exception e)
        {
            sendGroupsError(e.msg);
        }
    }

    /// Reply to `get_group` with one group's pane, from cache when fresh.
    void handleGetGroup(JSONValue msg)
    {
        string groupId = stringField(msg, "group_id");

        void sendGroup(JSONValue profile, string error)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("group"),
                "group_id": JSONValue(groupId),
                "success": JSONValue(error.length == 0),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            else
                result["group"] = profile;
            sendLine(result.toString() ~ "\n");
        }

        if (isGroupId(groupId) == false)
        {
            sendGroup(JSONValue.init, "Not a group ID");
            return;
        }

        if (server.standIn)
        {
            JSONValue group = server.standIn.group(groupId);
            if (group.type == JSONType.object)
                sendGroup(buildGroupProfile(group), null);
            else
                sendGroup(JSONValue.init, "Not in the mock scenario");
            return;
        }

        JSONValue cached;
        string cachedError;
        if (server.groupProfiles.lookup(groupId, cached, cachedError))
        {
            sendGroup(cached, cachedError);
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendGroup(JSONValue.init, server.noClientError());
            return;
        }

        JSONValue group;
        string error;
        {
            server.apiMutex.lock();
            scope(exit) server.apiMutex.unlock();
            server.fetchGroupLocked(groupId, group, error);
        }

        if (error.length > 0)
        {
            // A rate limit says nothing about the group.
            if (server.rateLimiter is null || server.rateLimiter.isBlocked() == false)
                server.groupProfiles.storeFailure(groupId, error);
            sendGroup(JSONValue.init, error);
            return;
        }

        JSONValue profile = buildGroupProfile(group);
        server.groupProfiles.store(groupId, profile);
        sendGroup(profile, null);
    }

    /// Reply to `get_group_announcement` with the group's current
    /// announcement, from cache when fresh. An empty object means none.
    void handleGetGroupAnnouncement(JSONValue msg)
    {
        string groupId = stringField(msg, "group_id");

        void sendAnnouncement(JSONValue announcement, string error)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("group_announcement"),
                "group_id": JSONValue(groupId),
                "success": JSONValue(error.length == 0),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            else
                result["announcement"] = announcement;
            sendLine(result.toString() ~ "\n");
        }

        if (isGroupId(groupId) == false)
        {
            sendAnnouncement(JSONValue.init, "Not a group ID");
            return;
        }

        if (server.standIn)
        {
            JSONValue a = server.standIn.announcement(groupId);
            if (a.type == JSONType.object)
                sendAnnouncement(buildGroupAnnouncement(a), null);
            else
                sendAnnouncement(JSONValue.init, "Not in the mock scenario");
            return;
        }

        JSONValue cached;
        string cachedError;
        if (server.groupAnnouncements.lookup(groupId, cached, cachedError))
        {
            sendAnnouncement(cached, cachedError);
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendAnnouncement(JSONValue.init, server.noClientError());
            return;
        }

        JSONValue raw;
        string error;
        {
            server.apiMutex.lock();
            scope(exit) server.apiMutex.unlock();

            if (server.rateLimiter && server.rateLimiter.isBlocked())
                error = "Rate limited by VRChat, try again later";
            else
            {
                try
                {
                    HTTPResponse resp = server.httpClient.get(
                        "/groups/" ~ groupId ~ "/announcement");
                    logDebugging("getGroupAnnouncement: VRC GET /groups/%s/announcement -> HTTP %d",
                        groupId, resp.code);
                    if (server.rateLimiter)
                    {
                        server.rateLimiter.update(resp);
                        server.broadcastStatus();
                    }
                    if (resp.code < 200 || resp.code >= 300)
                        error = vrchatError(resp);
                    else
                    {
                        raw = parseJSON(resp.text);
                        if (raw.type != JSONType.object)
                            error = "Unexpected announcement response";
                    }
                }
                catch (Exception e)
                {
                    error = e.msg;
                }
            }
        }

        if (error.length > 0)
        {
            // A rate limit says nothing about the group.
            if (server.rateLimiter is null || server.rateLimiter.isBlocked() == false)
                server.groupAnnouncements.storeFailure(groupId, error);
            sendAnnouncement(JSONValue.init, error);
            return;
        }

        JSONValue announcement = buildGroupAnnouncement(raw);
        server.groupAnnouncements.store(groupId, announcement);
        sendAnnouncement(announcement, null);
    }

    /// Run one member-side group action. Replies with `group_action_result`,
    /// and on success re-broadcasts `groups`.
    void handleGroupAction(JSONValue msg)
    {
        string groupId = stringField(msg, "group_id");
        string action = stringField(msg, "action");
        string value = stringField(msg, "value");
        string name = groupName(groupId);

        void sendResult(bool success, string error, string membership = null)
        {
            JSONValue result = JSONValue([
                "type": JSONValue("group_action_result"),
                "success": JSONValue(success),
                "action": JSONValue(action),
                "group_id": JSONValue(groupId),
                "name": JSONValue(name),
            ]);
            if (value.length > 0)
                result["value"] = JSONValue(value);
            if (membership.length > 0)
                result["membership_status"] = JSONValue(membership);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            sendLine(result.toString() ~ "\n");
        }

        if (isGroupId(groupId) == false)
        {
            sendResult(false, "Not a group ID");
            return;
        }

        string selfId = server.friendsTracker.getSelfUserId();
        string base = "/groups/" ~ groupId;
        string method, path, payload;
        switch (action)
        {
            case "represent", "unrepresent":
                method = "PUT";
                path = base ~ "/representation";
                payload = JSONValue([ "isRepresenting": JSONValue(action == "represent") ]).toString();
                break;
            case "subscribe", "unsubscribe":
                method = "PUT";
                path = base ~ "/members/" ~ selfId;
                payload = JSONValue([
                    "isSubscribedToAnnouncements": JSONValue(action == "subscribe") ]).toString();
                break;
            case "visibility":
                bool known;
                foreach (string v; groupVisibilities)
                    known = known || v == value;
                if (known == false)
                {
                    sendResult(false, "Unknown visibility: " ~ value);
                    return;
                }
                method = "PUT";
                path = base ~ "/members/" ~ selfId;
                payload = JSONValue([ "visibility": JSONValue(value) ]).toString();
                break;
            case "join":
                method = "POST";
                path = base ~ "/join";
                payload = "{}";
                break;
            case "leave":
                method = "POST";
                path = base ~ "/leave";
                payload = "{}";
                break;
            case "cancel_request":
                method = "DELETE";
                path = base ~ "/requests";
                break;
            default:
                sendResult(false, "Unknown group action: " ~ action);
                return;
        }

        if (selfId.length == 0 && path.startsWith(base ~ "/members/"))
        {
            sendResult(false, "Own user ID not known yet");
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendResult(false, server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendResult(false, "Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp;
            switch (method)
            {
                case "PUT":  resp = server.httpClient.putJSON(path, payload); break;
                case "POST": resp = server.httpClient.postJSON(path, payload); break;
                default:     resp = server.httpClient.del(path); break;
            }
            logDebugging("handleGroupAction: %s %s -> HTTP %d", method, path, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            if (resp.code < 200 || resp.code >= 300)
            {
                sendResult(false, vrchatError(resp));
                return;
            }

            server.groupProfiles.forget(groupId);

            // Join answers with the membership: member for an open group,
            // requested for one that asks first.
            string membership;
            switch (action)
            {
                case "represent":   server.groupsTracker.setRepresenting(groupId, true); break;
                case "unrepresent": server.groupsTracker.setRepresenting(groupId, false); break;
                case "visibility":  server.groupsTracker.setVisibility(groupId, value); break;
                case "leave":       server.groupsTracker.remove(groupId); break;
                case "join":
                    try
                    {
                        JSONValue member = parseJSON(resp.text);
                        membership = stringField(member, "membershipStatus");
                    }
                    catch (Exception) {}
                    if (membership == "member" && server.groupsTracker.isLoaded())
                    {
                        JSONValue group;
                        string error;
                        server.fetchGroupLocked(groupId, group, error);
                        if (error.length == 0)
                        {
                            server.groupsTracker.upsert(group);
                            if (name.length == 0)
                                name = stringField(group, "name");
                        }
                    }
                    break;
                default:
            }

            sendResult(true, null, membership);
            server.broadcastGroupsSnapshot();
        }
        catch (Exception e)
        {
            sendResult(false, e.msg);
        }
    }

    /// Name of group `groupId` from the list or a held pane, or null.
    string groupName(string groupId)
    {
        string name = server.groupsTracker.getName(groupId);
        if (name.length > 0)
            return name;
        JSONValue cached;
        string cachedError;
        if (server.groupProfiles.lookup(groupId, cached, cachedError))
            if (cachedError.length == 0)
                return stringField(cached, "name");
        return null;
    }

    /// Reply to `get_group_admin` with one page of a group's members, bans,
    /// join requests or audit log. Never cached, an admin opens it to see it
    /// move.
    void handleGetGroupAdmin(JSONValue msg)
    {
        import std.algorithm.searching : canFind;
        import std.uni : asLowerCase;
        import std.uri : encodeComponent;

        string groupId = stringField(msg, "group_id");
        string list = stringField(msg, "list");
        string query = stringField(msg, "query");
        long offset;
        if (const(JSONValue)* v = "offset" in msg)
            if (v.type == JSONType.integer)
                offset = v.integer;

        void sendPage(JSONValue[] entries, bool more, string error)
        {
            JSONValue result = JSONValue([
                "type":     JSONValue("group_admin"),
                "group_id": JSONValue(groupId),
                "list":     JSONValue(list),
                "offset":   JSONValue(offset),
                "query":    JSONValue(query),
                "success":  JSONValue(error.length == 0),
            ]);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            else
            {
                result["entries"] = JSONValue(entries);
                result["more"] = JSONValue(more);
            }
            sendLine(result.toString() ~ "\n");
        }

        if (isGroupId(groupId) == false)
        {
            sendPage(null, false, "Not a group ID");
            return;
        }
        if (canFind(groupAdminLists, list) == false)
        {
            sendPage(null, false, "Unknown group list: " ~ list);
            return;
        }
        if (offset < 0 || offset > 100_000 || query.length > 64)
        {
            sendPage(null, false, "Bad page");
            return;
        }
        // VRChat refuses a shorter search outright.
        if (query.length > 0 && (list != "members" || query.length < 3))
        {
            sendPage(null, false, "Search needs 3 characters, and only members can be searched");
            return;
        }

        /// Page `raw` shaped for the reply.
        JSONValue[] shape(const(JSONValue)[] raw)
        {
            JSONValue[] entries;
            foreach (ref const(JSONValue) e; raw)
                entries ~= list == "audit" ? buildAuditEntry(e) : buildAdminMember(e);
            return entries;
        }

        if (server.standIn)
        {
            JSONValue[] all;
            foreach (JSONValue e; server.standIn.groupAdmin(groupId, list))
            {
                string shown = stringField(e, "displayName");
                if (JSONValue* u = "user" in e)
                    if (u.type == JSONType.object)
                        shown = stringField(*u, "displayName");
                if (query.length == 0 || canFind(asLowerCase(shown), asLowerCase(query)))
                    all ~= e;
            }
            size_t from = cast(size_t) offset < all.length ? cast(size_t) offset : all.length;
            size_t to = from + GROUP_ADMIN_PAGE < all.length ? from + GROUP_ADMIN_PAGE : all.length;
            sendPage(shape(all[from .. to]), to < all.length, null);
            return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendPage(null, false, server.noClientError());
            return;
        }

        string page = "n=" ~ GROUP_ADMIN_PAGE.to!string ~ "&offset=" ~ offset.to!string;
        string path = "/groups/" ~ groupId;
        switch (list)
        {
            case "members":
                path ~= query.length > 0
                    ? "/members/search?query=" ~ encodeComponent(query) ~ "&" ~ page
                    : "/members?" ~ page;
                break;
            case "bans":     path ~= "/bans?" ~ page; break;
            case "requests": path ~= "/requests?" ~ page; break;
            default:         path ~= "/auditLogs?" ~ page; break;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendPage(null, false, "Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp = server.httpClient.get(path);
            logDebugging("getGroupAdmin: VRC GET %s -> HTTP %d", path, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            if (resp.code < 200 || resp.code >= 300)
            {
                sendPage(null, false, vrchatError(resp));
                return;
            }

            // Plain lists are arrays, search and the audit log wrap theirs.
            JSONValue json = parseJSON(resp.text);
            const(JSONValue)* found = &json;
            if (json.type == JSONType.object)
                found = "results" in json;
            if (found && found.type == JSONType.array)
            {
                bool more = found.array.length == GROUP_ADMIN_PAGE;
                if (json.type == JSONType.object)
                    if (const(JSONValue)* v = "hasNext" in json)
                        more = v.type == JSONType.true_;
                sendPage(shape(found.array), more, null);
            }
            else
                sendPage(null, false, "Unexpected group list response");
        }
        catch (Exception e)
        {
            sendPage(null, false, e.msg);
        }
    }

    /// Run one admin action on a member or join request of a group. Replies
    /// with `group_admin_result`.
    void handleGroupAdmin(JSONValue msg)
    {
        string groupId = stringField(msg, "group_id");
        string action = stringField(msg, "action");
        string userId = stringField(msg, "user_id");
        string roleId = stringField(msg, "role_id");
        string name = groupName(groupId);

        void sendResult(bool success, string error)
        {
            JSONValue result = JSONValue([
                "type":     JSONValue("group_admin_result"),
                "success":  JSONValue(success),
                "action":   JSONValue(action),
                "group_id": JSONValue(groupId),
                "user_id":  JSONValue(userId),
                "name":     JSONValue(name),
            ]);
            if (roleId.length > 0)
                result["role_id"] = JSONValue(roleId);
            if (error.length > 0)
                result["error"] = JSONValue(error);
            sendLine(result.toString() ~ "\n");
        }

        if (isGroupId(groupId) == false)
        {
            sendResult(false, "Not a group ID");
            return;
        }
        if (isUserId(userId) == false)
        {
            sendResult(false, "Not a user ID");
            return;
        }

        string base = "/groups/" ~ groupId;
        string method, path, payload;
        switch (action)
        {
            case "accept", "reject", "block":
                method = "PUT";
                path = base ~ "/requests/" ~ userId;
                JSONValue answer = JSONValue([ "action": JSONValue(action == "accept" ? "accept" : "reject") ]);
                if (action == "block")
                    answer["block"] = JSONValue(true);
                payload = answer.toString();
                break;
            case "kick":
                method = "DELETE";
                path = base ~ "/members/" ~ userId;
                break;
            case "ban":
                method = "POST";
                path = base ~ "/bans";
                payload = JSONValue([ "userId": JSONValue(userId) ]).toString();
                break;
            case "unban":
                method = "DELETE";
                path = base ~ "/bans/" ~ userId;
                break;
            case "add_role", "remove_role":
                if (isGroupRoleId(roleId) == false)
                {
                    sendResult(false, "Not a role ID");
                    return;
                }
                method = action == "add_role" ? "PUT" : "DELETE";
                path = base ~ "/members/" ~ userId ~ "/roles/" ~ roleId;
                payload = "{}";
                break;
            default:
                sendResult(false, "Unknown group admin action: " ~ action);
                return;
        }

        if (server.httpClient is null || server.apiMutex is null)
        {
            sendResult(false, server.noClientError());
            return;
        }

        server.apiMutex.lock();
        scope(exit) server.apiMutex.unlock();

        if (server.rateLimiter && server.rateLimiter.isBlocked())
        {
            sendResult(false, "Rate limited by VRChat, try again later");
            return;
        }

        try
        {
            HTTPResponse resp;
            switch (method)
            {
                case "PUT":  resp = server.httpClient.putJSON(path, payload); break;
                case "POST": resp = server.httpClient.postJSON(path, payload); break;
                default:     resp = server.httpClient.del(path); break;
            }
            logDebugging("handleGroupAdmin: %s %s -> HTTP %d", method, path, resp.code);
            if (server.rateLimiter)
            {
                server.rateLimiter.update(resp);
                server.broadcastStatus();
            }
            if (resp.code < 200 || resp.code >= 300)
            {
                sendResult(false, vrchatError(resp));
                return;
            }

            // The member count on the pane just moved.
            server.groupProfiles.forget(groupId);
            sendResult(true, null);
        }
        catch (Exception e)
        {
            sendResult(false, e.msg);
        }
    }

    void handleAuthResponse(JSONValue msg)
    {
        if (server.authDelegator is null)
        {
            sendError("No auth delegation active");
            return;
        }

        // Check for cancellation.
        if ("cancelled" in msg && msg["cancelled"].type == JSONType.true_)
        {
            AuthResponse resp;
            resp.cancelled = true;
            server.authDelegator.submitResponse(resp);
            return;
        }

        string kind;
        if (const(JSONValue)* v = "kind" in msg)
            kind = v.str;
        AuthResponse resp;
        if (kind == "credentials")
        {
            if (const(JSONValue)* v = "username" in msg)
                resp.username = v.str;
            if (const(JSONValue)* v = "password" in msg)
                resp.password = v.str;
            logDebugging("handleAuthResponse: credentials for user=%s", resp.username);
        }
        else if (kind == "two_factor")
        {
            if (const(JSONValue)* v = "code" in msg)
                resp.code = v.str;
            logDebugging("handleAuthResponse: two_factor code received (len=%d)",
                resp.code.length);
        }
        else
        {
            sendError("Unknown auth_response kind: " ~ kind);
            return;
        }

        server.authDelegator.submitResponse(resp);
    }

    //
    // Imports: history from another tool, filling the spans vrcd was not
    // recording. The protocol side; the work is APIServer's.
    //

    void handleImport(string type, JSONValue msg)
    {
        server.importMutex.lock();
        scope(exit) server.importMutex.unlock();

        if (type == "import_begin")
        {
            handleImportBegin(msg);
            return;
        }
        if (type == "get_imports")
        {
            handleGetImports();
            return;
        }

        long importId;
        if (const(JSONValue)* v = "import_id" in msg)
            if (v.type == JSONType.integer)
                importId = v.integer;
        if (type == "import_undo")
        {
            handleImportUndo(importId);
            return;
        }
        ImportSession session = server.activeImport;
        if (session is null || session.owner !is this || session.id != importId)
        {
            sendImportError(importId, "No such import in progress");
            return;
        }

        switch (type)
        {
        case "import_events":
            JSONValue* jevents = "events" in msg;
            if (jevents is null || jevents.type != JSONType.array)
            {
                sendImportError(session.id, "No events");
                return;
            }
            if (jevents.array.length > IMPORT_BATCH_MAX)
            {
                sendImportError(session.id, "Batch too large (max " ~ IMPORT_BATCH_MAX.to!string ~ ")");
                return;
            }
            ImportBatch result = server.feedImport(session, jevents.array);
            sendLine(JSONValue([
                "type": JSONValue("import_ack"),
                "import_id": JSONValue(session.id),
                "accepted": JSONValue(result.accepted),
                "rejected": JSONValue(result.rejected),
            ]).toString() ~ "\n");
            break;
        case "import_end":
            long total = server.closeImport(session);
            sendLine(JSONValue([
                "type": JSONValue("import_done"),
                "import_id": JSONValue(session.id),
                "rows": JSONValue(total),
            ]).toString() ~ "\n");
            if (total > 0)
                server.resetEvents();
            break;
        default:
            long deleted = server.dropImport(session);
            sendLine(JSONValue([
                "type": JSONValue("import_aborted"),
                "import_id": JSONValue(session.id),
            ]).toString() ~ "\n");
            if (deleted > 0)
                server.resetEvents();
        }
    }

    void handleImportBegin(JSONValue msg)
    {
        string error;
        ImportSession session = server.openImport(this,
            stringField(msg, "source"), stringField(msg, "account"), error);
        if (session is null)
        {
            sendImportError(0, error);
            return;
        }
        sendLine(JSONValue([
            "type": JSONValue("import_plan"),
            "import_id": JSONValue(session.id),
            "accept": rangesJSON(session.accept),
            "recorded": rangesJSON(session.recorded),
            "imported": rangesJSON(session.imported),
        ]).toString() ~ "\n");
    }

    void handleGetImports()
    {
        JSONValue[] list;
        foreach (ref ImportRecord rec; server.store.imports())
            list ~= JSONValue([
                "import_id": JSONValue(rec.id),
                "source": JSONValue(rec.source),
                "account": JSONValue(rec.account),
                "from": JSONValue(rec.covered.from),
                "to": JSONValue(rec.covered.to),
                "rows": JSONValue(rec.rows),
                "imported_at": JSONValue(rec.importedAt),
            ]);
        sendLine(JSONValue([
            "type": JSONValue("imports"),
            "imports": JSONValue(list),
        ]).toString() ~ "
");
    }

    void handleImportUndo(long importId)
    {
        long deleted = server.store.undoImport(importId);
        if (deleted < 0)
        {
            sendImportError(importId, "No such import");
            return;
        }
        sendLine(JSONValue([
            "type": JSONValue("import_undone"),
            "import_id": JSONValue(importId),
            "rows": JSONValue(deleted),
        ]).toString() ~ "
");
        logInfo("Import %d undone: %d event(s)", importId, deleted);
        if (deleted > 0)
            server.resetEvents();
    }

    void sendImportError(long importId, string message)
    {
        JSONValue resp = JSONValue([
            "type": JSONValue("import_error"),
            "message": JSONValue(message),
        ]);
        if (importId)
            resp["import_id"] = JSONValue(importId);
        sendLine(resp.toString() ~ "\n");
        logWarn("Import: %s", message);
    }

    void handleGetStats()
    {
        DatabaseStats stats = server.store.getStats();
        JSONValue resp = JSONValue([
            "type": JSONValue("stats"),
            "event_count": JSONValue(stats.eventCount),
            "world_cache_count": JSONValue(stats.worldCacheCount),
            "avatar_cache_count": JSONValue(stats.avatarCacheCount),
            "db_size_bytes": JSONValue(stats.dbSizeBytes),
            // Where the file actually is. An embedded server picks the path
            // itself, so this is the front-end's only way to tell the user
            // what to copy when they move to a standalone one.
            "db_path": JSONValue(server.store.path()),
        ]);
        sendLine(resp.toString() ~ "\n");
        logDebugging("handleGetStats: events=%d worlds=%d avatars=%d db_bytes=%d",
            stats.eventCount, stats.worldCacheCount, stats.avatarCacheCount, stats.dbSizeBytes);
    }

    //
    // Content: gallery, icons, stickers, emoji, prints, inventory.
    //
    // Listing replies carry an "error" field instead of using the generic
    // error path so the client can clear the right section's loading state.
    //

    void handleGetFiles(JSONValue msg)
    {
        string tag;
        if (const(JSONValue)* v = "tag" in msg)
            tag = v.str;
        int n = 60;
        if (const(JSONValue)* v = "n" in msg)
            if (v.type == JSONType.integer)
                n = cast(int) v.integer;
        int offset;
        if (const(JSONValue)* v = "offset" in msg)
            if (v.type == JSONType.integer)
                offset = cast(int) v.integer;

        JSONValue resp = JSONValue([
            "type": JSONValue("files"),
            "tag": JSONValue(tag),
            "offset": JSONValue(offset),
        ]);
        try
        {
            JSONValue files = listings().listFiles(tag, n, offset);
            resp["count"] = JSONValue(cast(long) files.array.length);
            resp["files"] = files;
        }
        catch (Exception e)
        {
            resp["count"] = JSONValue(0);
            resp["files"] = JSONValue.emptyArray;
            resp["error"] = JSONValue(e.msg);
        }
        sendLine(resp.toString() ~ "\n");
    }

    void handleGetPrints()
    {
        JSONValue resp = JSONValue([
            "type": JSONValue("prints"),
        ]);
        try resp["prints"] = listings().listPrints();
        catch (Exception e)
        {
            resp["prints"] = JSONValue.emptyArray;
            resp["error"] = JSONValue(e.msg);
        }
        sendLine(resp.toString() ~ "\n");
    }

    void handleGetInventory(JSONValue msg)
    {
        InventoryFilter filter;
        if (const(JSONValue)* v = "types" in msg)
            if (v.type == JSONType.string)
                filter.types = v.str;
        if (const(JSONValue)* v = "not_types" in msg)
            if (v.type == JSONType.string)
                filter.notTypes = v.str;
        if (const(JSONValue)* v = "not_flags" in msg)
            if (v.type == JSONType.string)
                filter.notFlags = v.str;
        if (const(JSONValue)* v = "archived" in msg)
            filter.archived = v.type == JSONType.true_;

        // An unfiltered request is the Items view, which VRChat's emoji and
        // stickers do not belong in: those have sections of their own, sourced
        // from the files endpoint. Still the default, so a front-end older
        // than these fields gets the listing it has always got.
        if (filter.types.length == 0 && filter.notTypes.length == 0
            && filter.notFlags.length == 0)
            filter.notTypes = "emoji,sticker";

        // The filter is echoed because two of a front-end's sections are two
        // listings of this one endpoint, and nothing else in the reply says
        // which of them it answers.
        JSONValue resp = JSONValue([
            "type": JSONValue("inventory"),
            "archived": JSONValue(filter.archived),
            "types": JSONValue(filter.types),
            "not_types": JSONValue(filter.notTypes),
            "not_flags": JSONValue(filter.notFlags),
        ]);
        try
        {
            long totalCount;
            resp["items"] = listings().listInventory(filter, totalCount);
            resp["total_count"] = JSONValue(totalCount);
        }
        catch (Exception e)
        {
            resp["items"] = JSONValue.emptyArray;
            resp["total_count"] = JSONValue(0);
            resp["error"] = JSONValue(e.msg);
        }
        sendLine(resp.toString() ~ "\n");
    }

    void handleGetInventoryDrops()
    {
        JSONValue resp = JSONValue([
            "type": JSONValue("inventory_drops"),
        ]);
        try resp["items"] = listings().listInventoryDrops();
        catch (Exception e)
        {
            resp["items"] = JSONValue.emptyArray;
            resp["error"] = JSONValue(e.msg);
        }
        sendLine(resp.toString() ~ "\n");
    }

    void handleGetImage(JSONValue msg)
    {
        import std.base64 : Base64;

        string fileId;
        if (const(JSONValue)* v = "file_id" in msg)
            fileId = v.str;
        long fileVersion = 1;
        if (const(JSONValue)* v = "version" in msg)
            if (v.type == JSONType.integer)
                fileVersion = v.integer;
        int size;
        if (const(JSONValue)* v = "size" in msg)
            if (v.type == JSONType.integer)
                size = cast(int) v.integer;

        JSONValue resp = JSONValue([
            "type": JSONValue("image"),
            "file_id": JSONValue(fileId),
            "version": JSONValue(fileVersion),
            "size": JSONValue(size),
        ]);
        try
        {
            ImageResult image = server.standIn ?
                server.standIn.image(fileId) :
                requireContent().getImage(fileId, fileVersion, size);
            resp["success"] = JSONValue(image.success);
            if (image.success)
            {
                resp["mime_type"] = JSONValue(image.mimeType);
                resp["data_base64"] = JSONValue(cast(string) Base64.encode(image.data));
            }
            else
                resp["error"] = JSONValue(image.error);
        }
        catch (Exception e)
        {
            resp["success"] = JSONValue(false);
            resp["error"] = JSONValue(e.msg);
        }
        sendLine(resp.toString() ~ "\n");
    }

    /// Reply to `get_badge_image`: badge art, fetched off VRChat's asset CDN.
    ///
    /// Badges are the one picture in a profile that is not a VRChat file, so
    /// `get_image` has no file ID to be handed and the request names a URL
    /// instead. That URL is checked against one host and one path prefix
    /// before anything is fetched -- see `server.badgeimage`.
    ///
    /// It goes through the server rather than the browser for the reason the
    /// front-ends make no external requests at all: a page that phoned out
    /// would break behind a tunnel, and would tell VRChat's CDN who is looking
    /// at whom.
    void handleGetBadgeImage(JSONValue msg)
    {
        import std.base64 : Base64;

        string url;
        if (const(JSONValue)* v = "url" in msg)
            if (v.type == JSONType.string)
                url = v.str;

        JSONValue resp = JSONValue([
            "type": JSONValue("badge_image"),
            "url": JSONValue(url),
        ]);
        try
        {
            BadgeImageResult image = server.badgeImages.fetch(url);
            resp["success"] = JSONValue(image.success);
            if (image.success)
            {
                resp["mime_type"] = JSONValue(image.mimeType);
                resp["data_base64"] = JSONValue(cast(string) Base64.encode(image.data));
            }
            else
                resp["error"] = JSONValue(image.error);
        }
        catch (Exception e)
        {
            resp["success"] = JSONValue(false);
            resp["error"] = JSONValue(e.msg);
        }
        sendLine(resp.toString() ~ "\n");
    }

    void handleDeleteFile(JSONValue msg)
    {
        string fileId;
        if (const(JSONValue)* v = "file_id" in msg)
            fileId = v.str;

        JSONValue resp = JSONValue([
            "type": JSONValue("delete_file_result"),
            "file_id": JSONValue(fileId),
        ]);
        sendActionResult(resp, tryAction({
            return requireContent().deleteFile(fileId);
        }));
    }

    void handleDeletePrint(JSONValue msg)
    {
        string printId;
        if (const(JSONValue)* v = "print_id" in msg)
            printId = v.str;

        JSONValue resp = JSONValue([
            "type": JSONValue("delete_print_result"),
            "print_id": JSONValue(printId),
        ]);
        sendActionResult(resp, tryAction({
            return requireContent().deletePrint(printId);
        }));
    }

    void handleSetUserIcon(JSONValue msg)
    {
        // Empty file_id clears the icon.
        string fileId;
        if (const(JSONValue)* v = "file_id" in msg)
            fileId = v.str;

        JSONValue resp = JSONValue([
            "type": JSONValue("set_user_icon_result"),
            "file_id": JSONValue(fileId),
        ]);
        sendActionResult(resp, tryAction({
            return requireContent().setUserIcon(fileId);
        }));
    }

    void handleInventoryAction(JSONValue msg)
    {
        string action;
        if (const(JSONValue)* v = "action" in msg)
            action = v.str;
        string inventoryId;
        if (const(JSONValue)* v = "inventory_id" in msg)
            inventoryId = v.str;
        string slot;
        if (const(JSONValue)* v = "slot" in msg)
            slot = v.str;

        JSONValue resp = JSONValue([
            "type": JSONValue("inventory_action_result"),
            "action": JSONValue(action),
            "inventory_id": JSONValue(inventoryId),
        ]);
        sendActionResult(resp, tryAction({
            return requireContent().inventoryAction(action, inventoryId, slot);
        }));
    }

    void handleUploadImage(JSONValue msg)
    {
        import std.base64 : Base64;

        string tag;
        if (const(JSONValue)* v = "tag" in msg)
            tag = v.str;

        JSONValue resp = JSONValue([
            "type": JSONValue("upload_image_result"),
            "tag": JSONValue(tag),
        ]);

        const(ubyte)[] png;
        if (const(JSONValue)* v = "data_base64" in msg)
        {
            try png = Base64.decode(v.str);
            catch (Exception)
            {
                resp["success"] = JSONValue(false);
                resp["error"] = JSONValue("Invalid base64 data");
                sendLine(resp.toString() ~ "\n");
                return;
            }
        }

        ActionResult result = tryAction({
            return requireContent().uploadImage(tag, png, msg);
        });
        if (result.success && result.data.type == JSONType.object)
            resp["file"] = result.data;
        sendActionResult(resp, result);
    }

    void handleUploadPrint(JSONValue msg)
    {
        import std.base64 : Base64;

        string note, worldId, worldName, timestamp;
        if (const(JSONValue)* v = "note" in msg)
            note = v.str;
        if (const(JSONValue)* v = "world_id" in msg)
            worldId = v.str;
        if (const(JSONValue)* v = "world_name" in msg)
            worldName = v.str;
        if (const(JSONValue)* v = "timestamp" in msg)
            timestamp = v.str;

        JSONValue resp = JSONValue([
            "type": JSONValue("upload_print_result"),
        ]);

        const(ubyte)[] png;
        if (const(JSONValue)* v = "data_base64" in msg)
        {
            try png = Base64.decode(v.str);
            catch (Exception)
            {
                resp["success"] = JSONValue(false);
                resp["error"] = JSONValue("Invalid base64 data");
                sendLine(resp.toString() ~ "\n");
                return;
            }
        }

        ActionResult result = tryAction({
            return requireContent().uploadPrint(png, timestamp, note, worldId, worldName);
        });
        if (result.success && result.data.type == JSONType.object)
            resp["print"] = result.data;
        sendActionResult(resp, result);
    }

    /// Get the content service or throw (caught by the per-message handler
    /// or by tryAction and turned into an error reply).
    /// Where the content listings come from: the scenario in a mock run,
    /// VRChat otherwise. Throws when neither is set up.
    ContentListing listings()
    {
        if (server.standIn)
            return server.standIn;
        return requireContent();
    }

    ContentService requireContent()
    {
        if (server.standIn)
            throw new Exception(server.noClientError());
        if (server.contentService is null)
            throw new Exception("Content service not configured");
        return server.contentService;
    }

    /// Run an action, converting exceptions into a failed ActionResult.
    ActionResult tryAction(ActionResult delegate() dg)
    {
        try return dg();
        catch (Exception e)
            return ActionResult(false, e.msg);
    }

    /// Fill success/error into a prepared result message and send it.
    /// Also refreshes the rate-limit status shown by clients, since the
    /// action consumed VRChat API budget.
    void sendActionResult(JSONValue resp, ActionResult result)
    {
        resp["success"] = JSONValue(result.success);
        if (result.success == false)
            resp["error"] = JSONValue(result.error);
        sendLine(resp.toString() ~ "\n");
        server.broadcastStatus();
    }

    private void pingLoop()
    {
        while (true)
        {
            Thread.sleep(PING_INTERVAL);

            if (atomicLoad(disconnected))
                return;

            // Record when the ping was sent, then send it.
            MonoTime pingSentAt = MonoTime.currTime;
            sendLine(`{"type":"ping"}` ~ "\n");

            Thread.sleep(PONG_DEADLINE);

            if (atomicLoad(disconnected))
                return;

            // Check whether a pong arrived since the ping was sent.
            pongMutex.lock();
            bool gotPong = lastPongAt >= pingSentAt;
            pongMutex.unlock();

            // A send that moved bytes counts as proof of life even without the
            // pong. Pongs are read on the connection's own thread, and that
            // thread is not reading while it is answering a request -- a long
            // catch-up would otherwise be killed by its own keepalive, with
            // the client's pong sitting unread in the receive buffer. TCP only
            // takes bytes the peer has room for, so a client that has stopped
            // reading stops the sends too, and `SEND_TIMEOUT` ends it there.
            bool sending = MonoTime(atomicLoad(lastSendProgressTicks)) >= pingSentAt;

            if (gotPong == false && sending == false)
            {
                logWarn("Client pong timeout (%ds deadline), closing stale connection",
                    PONG_DEADLINE.total!"seconds");
                // shutdown(), not close(): run() is parked in a blocking
                // receive on this stream and close() would neither wake it
                // nor keep the descriptor number reserved. run() does the
                // close once its receive returns.
                stream.shutdown();
                return;
            }
        }
    }

    void sendError(string message)
    {
        JSONValue resp = JSONValue([
            "type": JSONValue("error"),
            "message": JSONValue(message),
        ]);
        sendLine(resp.toString() ~ "\n");
    }
}

/// What went wrong, in VRChat's own words when it gave any.
///
/// Most of this file reports a refused call as "HTTP 400", which is all a
/// front-end can do anything with when the call was the server's own idea. A
/// profile edit is the other case: somebody typed something into a form and
/// VRChat is the only side that knows a bio holds a banned word or that a
/// language code is not one it has heard of, so its message is worth carrying
/// back to the box it came from.
private string vrchatError(HTTPResponse resp)
{
    string fallback = "HTTP " ~ resp.code.to!string();

    try
    {
        JSONValue body_ = parseJSON(resp.text);
        if (body_.type != JSONType.object)
            return fallback;

        // VRChat nests it, and the message is itself a quoted string often
        // enough that the quotes are worth taking off.
        if (const(JSONValue)* v = "error" in body_)
        {
            if (v.type == JSONType.string)
                return strip(v.str, `"`).idup;
            if (v.type == JSONType.object)
                if (const(JSONValue)* m = "message" in *v)
                    if (m.type == JSONType.string && m.str.length > 0)
                        return strip(m.str, `"`).idup;
        }
    }
    catch (Exception) {}

    return fallback;
}

private string stringField(ref JSONValue msg, string key)
{
    if (const(JSONValue)* v = key in msg)
        if (v.type == JSONType.string)
            return v.str;
    return null;
}

/// Spans as `[from, to]` pairs, `from` null for the beginning of time.
private JSONValue rangesJSON(TimeRange[] ranges)
{
    JSONValue[] list;
    foreach (ref TimeRange r; ranges)
        list ~= JSONValue([
            r.from.length ? JSONValue(r.from) : JSONValue(null),
            JSONValue(r.to),
        ]);
    return JSONValue(list);
}

/// The line telling a front-end its event IDs are from another history.
private string buildEventsReset(long epoch)
{
    return JSONValue([
        "type": JSONValue("events_reset"),
        "epoch": JSONValue(epoch),
    ]).toString() ~ "\n";
}

/// Build a JSON event message for broadcasting.
JSONValue buildEventMessage(VRCEvent event, long eventId)
{
    return JSONValue([
        "type": JSONValue("event"),
        "id": JSONValue(eventId),
        "received_at": JSONValue(toISO(event.receivedAt)),
        "event_type": JSONValue(event.typeRaw),
        "content": event.content,
    ]);
}

// An import end to end over the protocol: the plan leaves out what vrcd
// recorded, events outside it or of no known type are turned away, the finished
// import's span is not offered again, and an abandoned one leaves nothing.
unittest
{
    import std.file : remove, tempDir;
    import std.path : buildPath;
    import std.string : splitLines;
    import server.userimage : UserImage;

    static class CaptureStream : Stream
    {
        string sent;
        override ptrdiff_t receive(void[] buf) { return 0; }
        override ptrdiff_t send(const(void)[] data)
        {
            sent ~= cast(const(char)[]) data;
            return data.length;
        }
        override void shutdown() {}
        override void close() {}

        JSONValue[] take()
        {
            JSONValue[] lines;
            foreach (string line; sent.splitLines())
                lines ~= parseJSON(line);
            sent = null;
            return lines;
        }
    }

    static void scrub(string file)
    {
        import std.file : exists;

        foreach (string suffix; [ "", "-wal", "-shm" ])
            if (exists(file ~ suffix))
                remove(file ~ suffix);
    }

    string path = buildPath(tempDir(), "vrcd-import-test.db");
    scrub(path);
    scope(exit) scrub(path);

    Database store = new Database(path);
    scope(exit) store.close();
    store.logConnection("connected");

    APIServer server = new APIServer("127.0.0.1", 0, null, store);
    server.friendsTracker.setSelf("usr_me", "me", null, null, null, null, null, null, UserImage.init);

    CaptureStream stream = new CaptureStream();
    ClientHandler client = new ClientHandler(stream, server, true);
    client.authenticated = true;
    server.clients ~= client;

    JSONValue[] send(string line)
    {
        client.processMessage(line);
        return stream.take();
    }

    // Another account, and an unknown source.
    assert(send(`{"type":"import_begin","source":"vrcx","account":"usr_other"}`)[0]["type"].str == "import_error");
    assert(send(`{"type":"import_begin","source":"nope","account":"usr_me"}`)[0]["type"].str == "import_error");

    JSONValue plan = send(`{"type":"import_begin","source":"vrcx","account":"usr_me"}`)[0];
    assert(plan["type"].str == "import_plan");
    long id = plan["import_id"].integer;
    // Recording since just now: one span, from the beginning of time.
    assert(plan["accept"].array.length == 1);
    assert(plan["accept"][0][0].type == JSONType.null_);
    assert(plan["recorded"].array.length == 1);

    // Only one import at a time.
    assert(send(`{"type":"import_begin","source":"vrcx","account":"usr_me"}`)[0]["type"].str == "import_error");

    string batch = `{"type":"import_events","import_id":` ~ id.to!string ~ `,"events":[` ~
        `{"received_at":"2026-01-01T10:00:00.000Z","event_type":"friend-online","content":{"userId":"usr_a"}},` ~
        `{"received_at":"2026-01-01T11:00:00Z","event_type":"friend-offline","content":{"userId":"usr_a"}},` ~
        `{"received_at":"2026-01-01T12:00:00.000Z","event_type":"made-up","content":{}},` ~
        `{"received_at":"2026-01-01T12:00:00.000Z","event_type":"friend-traveling","content":{}},` ~
        `{"received_at":"` ~ plan["accept"][0][1].str ~ `","event_type":"friend-online","content":{}},` ~
        `{"received_at":"whenever","event_type":"friend-online","content":{}}` ~
        `]}`;
    JSONValue ack = send(batch)[0];
    assert(ack["type"].str == "import_ack");
    assert(ack["accepted"].integer == 2);
    assert(ack["rejected"].integer == 4);

    long epoch = store.eventsEpoch();
    JSONValue[] done = send(`{"type":"import_done_typo","import_id":1}`);
    assert(done[0]["type"].str == "error");
    done = send(`{"type":"import_end","import_id":` ~ id.to!string ~ `}`);
    assert(done[0]["type"].str == "import_done");
    assert(done[0]["rows"].integer == 2);
    // The epoch moved; this client is authenticated, so it was told too.
    assert(store.eventsEpoch() == epoch + 1);
    assert(done[1]["type"].str == "events_reset");

    // History is served in time order, content as sent.
    string[] types;
    foreach (row; store.queryEventsAfterTail(0, 10))
        types ~= row[2];
    assert(types == [ "friend-online", "friend-offline" ]);

    // The imported span is not offered again; either side of it still is.
    plan = send(`{"type":"import_begin","source":"vrcx","account":"usr_me"}`)[0];
    id = plan["import_id"].integer;
    assert(plan["imported"].array.length == 1);
    assert(plan["imported"][0][0].str == "2026-01-01T10:00:00.000Z");
    assert(plan["imported"][0][1].str == "2026-01-01T11:00:00.001Z");
    assert(plan["accept"].array.length == 2);
    assert(plan["accept"][0][1].str == "2026-01-01T10:00:00.000Z");
    assert(plan["accept"][1][0].str == "2026-01-01T11:00:00.001Z");

    // Abandoned by its client: what it stored goes with it.
    ack = send(`{"type":"import_events","import_id":` ~ id.to!string ~ `,"events":[` ~
        `{"received_at":"2025-06-01T00:00:00.000Z","event_type":"friend-online","content":{}}]}`)[0];
    assert(ack["accepted"].integer == 1);
    assert(store.getStats().eventCount == 3);
    server.abortImportOf(client);
    assert(store.getStats().eventCount == 2);
    assert(server.activeImport is null);
    stream.take();

    // The finished one is listed, and can be undone once.
    JSONValue[] listed = send(`{"type":"get_imports"}`)[0]["imports"].array;
    assert(listed.length == 1);
    assert(listed[0]["rows"].integer == 2);
    assert(listed[0]["from"].str == "2026-01-01T10:00:00.000Z");
    string undo = `{"type":"import_undo","import_id":` ~ listed[0]["import_id"].integer.to!string ~ `}`;
    JSONValue[] undone = send(undo);
    assert(undone[0]["type"].str == "import_undone");
    assert(undone[0]["rows"].integer == 2);
    assert(undone[1]["type"].str == "events_reset");
    assert(store.getStats().eventCount == 0);
    assert(send(`{"type":"get_imports"}`)[0]["imports"].array.length == 0);
    assert(send(undo)[0]["type"].str == "import_error");
}

// A VRCX file the server reads itself goes through the same plan and checks
// as one sent over the protocol, and lands as one finished import.
unittest
{
    import std.file : exists, remove, tempDir;
    import std.path : buildPath;
    import arsd.sqlite : Sqlite;
    import server.userimage : UserImage;

    static void scrub(string file)
    {
        foreach (string suffix; [ "", "-wal", "-shm" ])
            if (exists(file ~ suffix))
                remove(file ~ suffix);
    }

    string path = buildPath(tempDir(), "vrcd-importvrcx-test.db");
    string vrcx = buildPath(tempDir(), "vrcd-importvrcx-test.sqlite3");
    scrub(path);
    scrub(vrcx);
    scope(exit) scrub(path);
    scope(exit) scrub(vrcx);

    Sqlite w = new Sqlite(vrcx);
    string table = vrcxPrefix("usr_me") ~ "_feed_online_offline";
    w.exec("CREATE TABLE " ~ table ~ " (id INTEGER PRIMARY KEY, created_at TEXT, user_id TEXT, " ~
        "display_name TEXT, type TEXT, location TEXT, world_name TEXT, time INTEGER, group_name TEXT)");
    w.exec("INSERT INTO " ~ table ~ " VALUES " ~
        "(1, '2024-01-01T09:00:00.000Z', 'usr_a', 'Alice', 'Online', 'private', '', 0, ''), " ~
        "(2, '2024-01-01T10:00:00.000Z', 'usr_a', 'Alice', 'Offline', '', '', 0, ''), " ~
        "(3, '2024-01-01T11:00:00.000Z', 'usr_a', 'Alice', 'Renamed', '', '', 0, '')");
    w = null;

    Database store = new Database(path);
    scope(exit) store.close();
    APIServer server = new APIServer("127.0.0.1", 0, null, store);

    // Not signed in: refused, nothing stored.
    server.importVRCX(vrcx);
    assert(store.imports().length == 0);

    server.friendsTracker.setSelf("usr_me", "me", null, null, null, null, null, null, UserImage.init);
    server.importVRCX(vrcx);
    ImportRecord[] list = store.imports();
    assert(list.length == 1);
    assert(list[0].rows == 2);
    assert(list[0].covered == TimeRange("2024-01-01T09:00:00.000Z", "2024-01-01T10:00:00.001Z"));
    assert(server.activeImport is null);

    // Again: already covered, so nothing new.
    server.importVRCX(vrcx);
    assert(store.imports().length == 1);
    assert(store.getStats().eventCount == 2);
}
