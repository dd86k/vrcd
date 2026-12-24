/// Server entry point
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module server.main;

import core.sync.mutex : Mutex;
import core.time : MonoTime, Duration, dur;

import std.datetime.systime : SysTime, Clock;
import std.getopt;
import std.json;
import std.stdio : stderr, writeln, writefln;

import ddlogger;
import ddcurl;

import server.api;
import server.autoclaim;
import server.authdelegate;
import server.config;
import server.content;
import server.dropaportal;
import server.events;
import server.friends;
import server.instancecache;
import server.mock;
import server.ratelimit;
import server.database;
import server.stream;
import server.worldcache;
import server.vrchat.auth;
import server.vrchat.websocket;

/// Graceful-shutdown flag. Cleared by the signal handlers so the main
/// loop can exit and flush the cookie jar before the process terminates.
private __gshared bool g_running = true;

version (Posix)
{
    extern (C) void onTerminateSignal(int) nothrow @nogc @system
    {
        g_running = false;
    }
}
else version (Windows)
{
    import core.sys.windows.windef : BOOL, DWORD, TRUE;
    extern (Windows) BOOL onConsoleCtrl(DWORD) nothrow @nogc @system
    {
        g_running = false;
        return TRUE;
    }
}

/// Install SIGINT/SIGTERM (Ctrl+C) handlers so shutdown is graceful and
/// the cookie jar gets flushed instead of the process being torn down.
private void installSignalHandlers()
{
    version (Posix)
    {
        import core.sys.posix.signal : sigaction, sigaction_t, SIGINT, SIGTERM;
        sigaction_t sa;
        sa.sa_handler = &onTerminateSignal;
        sigaction(SIGINT, &sa, null);
        sigaction(SIGTERM, &sa, null);
    }
    else version (Windows)
    {
        import core.sys.windows.wincon : SetConsoleCtrlHandler;
        SetConsoleCtrlHandler(&onConsoleCtrl, TRUE);
    }
}

void cmdRun(ref Config config)
{
    import core.stdc.stdlib : exit;
    import core.thread : Thread;
    import core.time : dur;

    logDebug("cmdRun: dbPath=%s listen=%s:%d credsPath=%s cookiePath=%s",
        config.dbPath, config.listenAddr, config.listenPort,
        config.credentialsPath, config.cookieJarPath);

    // Claim stdout before anything can write to it: from here on it is the
    // wire, and descriptor 1 points at stderr so a stray write is logged
    // rather than injected into a JSON line.
    PipeStream stdioStream;
    if (config.stdio)
    {
        try stdioStream = PipeStream.fromStdio();
        catch (Exception e)
        {
            logError("Could not take over stdio: %s", e.msg);
            exit(1);
        }
    }

    // End the process here rather than returning up through druntime.
    //
    // The worker threads are daemons that never finish -- the re-seed timer,
    // a client's ping loop -- so returning from main reaches gc_term(), whose
    // final collect suspends those threads and then frees the pools they are
    // still running out of. Exiting skips the teardown and lets the kernel
    // reclaim everything, which is all a shutdown here ever needed; atexit
    // still flushes the log. Ctrl+C on a standalone server takes this path
    // too, it is just rare there, where an embedded server shuts down every
    // time somebody closes the app.
    void finish()
    {
        exit(0);
    }

    // Attempt to load OpenSSL for TLS support.
    loadTLS();

    // Load the scenario before anything else, so a typo in it fails fast.
    MockScenario scenario;
    bool mock = config.mockPath.length > 0;
    if (mock)
    {
        try scenario = loadScenario(config.mockPath);
        catch (Exception e)
        {
            logError("Mock scenario '%s': %s", config.mockPath, e.msg);
            exit(1);
        }
    }

    // Initialize database. A mock run gets a fresh one in memory, which also
    // gives it its own event epoch so a front-end does not mix the two up.
    string dbPath = mock ? ":memory:" : config.dbPath;
    Database store = new Database(dbPath);
    logInfo("Database loaded from '%s'", dbPath);

    if (config.undoImportId)
    {
        long undone = store.undoImport(config.undoImportId);
        if (undone < 0)
            logError("No import #%d to undo", config.undoImportId);
        else
        {
            store.bumpEventsEpoch();
            logInfo("Import #%d undone: %d event(s) deleted", config.undoImportId, undone);
        }
    }

    scope HTTPClient client = new HTTPClient();
    bool headless = isHeadless();
    AuthDelegator delegator;
    APIServer apiServer;

    // Listening is opt-in under --stdio: the pipe is how the front-end that
    // launched us gets in, and a port only needs to exist when some other
    // device has to reach this server too.
    bool wantListener = config.stdio == false || config.listenRequested;

    // Only a listener makes an unauthenticated connection possible. Holding
    // the pipe already means being the process that started this one.
    if (wantListener && config.apiSecret.length == 0)
        logWarning("No --secret set, clients can connect without authentication");

    // Initialize TLS context if cert and key are configured.
    void* tlsCtx;
    bool hasCert = config.tlsCertPath.length > 0;
    bool hasKey  = config.tlsKeyPath.length > 0;
    if (hasCert && hasKey)
    {
        if (tlsAvailable())
        {
            try tlsCtx = createServerTLSContext(config.tlsCertPath, config.tlsKeyPath,
                    config.tlsCaPath, config.tlsVerifyClient);
            catch (Exception e)
            {
                logError("TLS setup failed: %s", e.msg);
                exit(1);
            }
            logInfo("TLS enabled (cert: %s%s)", config.tlsCertPath,
                config.tlsVerifyClient ? ", mTLS on" : "");
        }
        else
        {
            logWarning("TLS not available: OpenSSL could not be loaded");
            if (config.tlsOnly)
            {
                logError("tls_only is set but TLS is not available");
                exit(1);
            }
        }
    }
    else if (hasCert || hasKey)
        logWarning("TLS partially configured; both tls_cert and tls_key are required");

    // Attach the pipe and announce whichever ways in are actually open. The
    // pipe closing means the front-end is gone, which for an embedded server
    // is the shutdown signal: nobody left to delegate a login to, and nobody
    // to receive events.
    void wireTransport(APIServer srv)
    {
        srv.setListenEnabled(wantListener);
        if (stdioStream is null)
            return;
        srv.setStdioStream(stdioStream, {
            logInfo("Front-end closed the pipe, shutting down");
            g_running = false;
            // Startup may still be parked on a delegated login, which the
            // shutdown flag alone will not reach: it is waited on well before
            // the main loop this flag is read from.
            if (delegator)
                delegator.abort();
        });
    }

    void announceStarted()
    {
        if (wantListener)
            logInfo("Server started, listening on %s:%d", config.listenAddr, config.listenPort);
        else
            logInfo("Server started, serving the front-end over stdio only");
    }

    if (mock)
    {
        SysTime start = scenario.now != SysTime.init ? scenario.now : Clock.currTime();
        apiServer = new APIServer(config.listenAddr, config.listenPort, config.apiSecret, store, config.reseedInterval);
        wireTransport(apiServer);
        if (tlsCtx)
            apiServer.setTLS(tlsCtx, config.tlsPort, config.tlsOnly);
        applyScenario(scenario, apiServer, store, start);
        if (scenario.signIn.length > 0)
        {
            delegator = new AuthDelegator();
            apiServer.setAuthDelegator(delegator);
        }
        apiServer.start();
        announceStarted();
        logInfo("Mock: serving '%s', VRChat is not contacted", config.mockPath);
        if (delegator)
            startMockSignIn(delegator, scenario.signIn);

        startLiveEvents(scenario.live, start, (VRCEvent event) {
            ingestEvent(event, apiServer, store, null, null);
        });

        installSignalHandlers();
        while (g_running)
            Thread.sleep(dur!"msecs"(1000));
        finish();
    }

    if (headless)
    {
        logInfo("Running in headless mode (no TTY), auth will be delegated to clients");

        // In headless mode, start API server first so clients can connect
        // and provide credentials/2FA codes if needed.
        delegator = new AuthDelegator();
        apiServer = new APIServer(config.listenAddr, config.listenPort, config.apiSecret, store, config.reseedInterval);
        apiServer.setPruneRetain(config.pruneRetain);
        apiServer.setAuthDelegator(delegator);
        wireTransport(apiServer);
        if (tlsCtx)
            apiServer.setTLS(tlsCtx, config.tlsPort, config.tlsOnly);
        apiServer.start();
        announceStarted();
    }

    // Auth VRChat (may block waiting for client in headless mode).
    AuthState authState;
    try authState = authenticate(config, client, delegator);
    catch (Exception e)
    {
        // A front-end that closed its pipe mid-login did not fail to
        // authenticate; it left, and the prompt was abandoned on purpose.
        if (g_running == false)
        {
            logInfo("Shut down before authentication completed");
            finish();
        }
        logError("Authentication failed: %s", e.msg);
        exit(1);
    }
    logInfo("Authenticated as %s (%s)", authState.displayName, authState.userId);

    // Persist cookies obtained or refreshed during authentication so a
    // restart can reuse the session instead of forcing a re-login. Safe
    // without the API mutex here: the HTTP client is not shared yet.
    client.flushCookies();

    if (config.pruneRetain)
    {
        long pruned = store.pruneOldEvents(config.pruneRetain);
        logInfo("Pruned %d old event(s) (retain: %s)", pruned, config.pruneRetain);
    }

    if (apiServer is null)
    {
        // Interactive mode: start API server after auth.
        apiServer = new APIServer(config.listenAddr, config.listenPort, config.apiSecret, store, config.reseedInterval);
        apiServer.setPruneRetain(config.pruneRetain);
        wireTransport(apiServer);
        if (tlsCtx)
            apiServer.setTLS(tlsCtx, config.tlsPort, config.tlsOnly);
        apiServer.start();
        announceStarted();
    }

    // Rate limit tracker for VRChat API.
    RateLimitTracker rateLimiter = new RateLimitTracker();

    // Shared serializer for all HTTPClient + RateLimitTracker access.
    // Acquired by the event path (worldcache), the reseed worker, and
    // client-initiated API calls in api.d.
    Mutex vrcApiMutex = new Mutex();

    // World name cache for resolving world IDs via VRChat API.
    WorldCache worldCache = new WorldCache(client, rateLimiter);
    worldCache.setAPIMutex(vrcApiMutex);
    // Backed by cache_world, so a restart does not re-fetch worlds this server
    // already knows the names of.
    worldCache.setDatabase(store);

    // Instance occupancy cache for "n_users/capacity" in the ONLINE tab.
    InstanceCache instanceCache = new InstanceCache(client, rateLimiter);
    instanceCache.setAPIMutex(vrcApiMutex);

    // User content: gallery, icons, stickers, emoji, prints, inventory.
    ContentService contentService = new ContentService(client, rateLimiter,
        vrcApiMutex, config.imageCachePath, config.imageCacheMaxMB * 1024 * 1024);
    contentService.setSelfUserId(authState.userId);

    // Claims bundles in the background, off the WebSocket and re-seed threads.
    AutoClaimer autoClaimer;
    if (config.autoClaim)
    {
        autoClaimer = new AutoClaimer(contentService, rateLimiter, store);
        autoClaimer.start();
    }
    else
        logInfo("Auto-claim disabled");

    FriendsTracker tracker = apiServer.getFriendsTracker();
    tracker.setWorldCache(worldCache);
    tracker.setInstanceCache(instanceCache);
    tracker.setSelf(authState.userId, authState.displayName, authState.currentAvatar,
        authState.status, authState.statusDescription,
        authState.bio, authState.pronouns, authState.bioLinks,
        authState.picture);
    tracker.setSelfLastLocation(store.getState(SELF_LAST_LOCATION_KEY));

    apiServer.setWorldCache(worldCache);
    apiServer.setInstanceCache(instanceCache);
    apiServer.setHTTPClient(client);
    apiServer.setContentService(contentService);
    apiServer.setRateLimiter(rateLimiter);
    apiServer.setAPIMutex(vrcApiMutex);

    if (config.importVRCXPath.length)
    {
        string importPath = config.importVRCXPath;
        Thread importer = new Thread({ apiServer.importVRCX(importPath); });
        importer.isDaemon = true;
        importer.start();
    }

    // Drop a Portal companion sidecar. Owns its own thread; the rest of
    // the server only ever calls enqueueVisit() and (via the API) triggerPair().
    DropaPortalDelegator dapDelegator = new DropaPortalDelegator();
    DropaPortal dropaPortal = new DropaPortal(store, dapDelegator);
    apiServer.setDropaPortalDelegator(dapDelegator, &dropaPortal.triggerPair);
    dropaPortal.start();

    // Shared re-authentication routine, assigned once `vrcws` exists (below).
    // The WebSocket calls it when the pipeline rejects the token; the re-seed
    // path calls it when a REST call comes back 401. Captured by reference
    // here so the callback sees the real delegate once it's assigned.
    void delegate() reauth;

    // Install the re-seed callback the worker thread will call on its
    // periodic tick or when requested via requestReseed().
    apiServer.setReseedCallback({
        doReseed(client, rateLimiter, vrcApiMutex, worldCache, instanceCache, tracker, reauth);
        // Catches bundles whose event was lost in a WebSocket gap.
        if (autoClaimer)
            autoClaimer.request();
    });

    // Flag used to ignore the very first WebSocket connect event, since
    // we already seeded above. Subsequent (reconnect) events trigger a
    // re-seed via APIServer.requestReseed().
    shared bool wsSeenFirstConnect = false;

    // When the socket last dropped, so a reconnect can tell a real outage from
    // the pipeline's routine two-minute cycle. Not shared: the WS layer runs
    // its status callback from the one receive thread.
    MonoTime wsDisconnectedAt;

    // A reconnect this quick lost no meaningful friend movement, so the
    // re-seed it would trigger is a full REST pass bought for nothing. The
    // pipeline drops the socket every two minutes no matter what is sent on
    // it, and reconnecting takes a couple of seconds, so re-seeding on every
    // connect means some thirty passes an hour to recover a gap that rarely
    // spans an event. A real outage is longer than this by orders of magnitude.
    enum Duration RESEED_GAP_THRESHOLD = dur!"seconds"(15);

    // WebSocket event listener and callback. See ingestEvent.
    VRCWebSocket vrcws = new VRCWebSocket(authState.authToken,
    (VRCEvent event)
    {
        if (autoClaimer && isBundleArrival(event))
            autoClaimer.request();
        ingestEvent(event, apiServer, store, worldCache, dropaPortal);
    });
    vrcws.setReconnectBackoff(config.reconnectInterval, config.reconnectMax);
    // This is the callback when the WS connection status changes
    vrcws.setStatusCallback((bool connected, string lastError)
    {
        // Surface the disconnect reason: the WS layer records why it dropped
        // (close code, HTTP status, curl error) but it's only useful if we
        // print it. "no reason given" means a clean/unexplained drop.
        if (connected)
            logInfo("VRChat WebSocket connected");
        else
            logInfo("VRChat WebSocket disconnected: %s",
                lastError.length ? lastError : "no reason given");
        apiServer.setVRChatStatus(connected, lastError);
        store.logConnection(connected ? "connected" : "disconnected");

        if (connected == false)
        {
            wsDisconnectedAt = MonoTime.currTime;
            return;
        }

        // Skip the very first connect; it's the initial startup
        // handshake right after we already seeded inline above.
        if (wsSeenFirstConnect == false)
        {
            wsSeenFirstConnect = true;
            return;
        }

        // Reconnect after a disconnect window: refresh friend state
        // since events fired during the gap are lost. A gap short enough
        // to have lost nothing is not worth a REST pass.
        Duration gap = wsDisconnectedAt != MonoTime.init
            ? MonoTime.currTime - wsDisconnectedAt : Duration.max;
        if (gap < RESEED_GAP_THRESHOLD)
        {
            logDebug("WS gap was %s, skipping re-seed", gap);
            return;
        }

        logInfo("WS gap was %s, re-seeding", gap);
        apiServer.requestReseed();
    });
    // Shared re-auth. authenticate() runs unguarded (as before) so a headless
    // 2FA prompt can't stall other API work; only the cookie flush is taken
    // under the mutex. When the re-seed path invokes this it already holds
    // vrcApiMutex, but the mutex is recursive so the flush re-lock is safe.
    reauth = {
        logInfo("Re-authenticating with VRChat...");
        AuthState newState = authenticate(config, client, delegator);
        vrcws.setToken(newState.authToken);
        // Persist the rotated session cookie under the API mutex so we
        // don't touch the curl handle concurrently with other callers.
        synchronized (vrcApiMutex)
            client.flushCookies();
        logInfo("Re-authenticated as %s", newState.displayName);
    };
    vrcws.setReAuthCallback(reauth);

    // Initial seed reuses the same helper so startup state quality matches
    // what the worker produces on subsequent passes. Runs after reauth is
    // wired (so a stale startup cookie can recover) and before the WS starts
    // (so tracker state is ready for the first live events).
    doReseed(client, rateLimiter, vrcApiMutex, worldCache, instanceCache, tracker, reauth);

    // The inbox seeds here for the same reason the roster does: without it,
    // a friend request that arrived while the server was down is invisible
    // until the next re-seed pass, since no event replays it.
    {
        string notifError;
        if (apiServer.seedNotifications(notifError) == false)
            logWarning("Notification seed failed (retried on re-seed): %s", notifError);
    }

    // Bundles that arrived while the server was down send no event.
    if (autoClaimer)
        autoClaimer.request();

    vrcws.start();

    installSignalHandlers();

    logInfo(headless ? "Server running." : "Server running. Press Ctrl+C to stop.");

    // Wait for a shutdown signal. The session cookie is already flushed
    // after each (re)auth; we only need one more flush on the way out.
    while (g_running)
        Thread.sleep(dur!"msecs"(1000));

    logInfo("Shutting down, flushing session...");
    synchronized (vrcApiMutex)
        client.flushCookies();

    finish();
}

void cmdAuth(ref Config config)
{
    logInfo("Interactive VRChat login");
    scope HTTPClient client = new HTTPClient();
    AuthState authState = interactiveLogin(config, client);
    logInfo("Authenticated as %s (%s)", authState.displayName, authState.userId);
    logInfo("Session saved. You can now run the server.");
}

void cmdEvents(ref Config config)
{
    import std.stdio : writefln;
    scope Database store = new Database(config.dbPath);
    foreach (row; store.queryRecentEvents(50))
        writefln("#%s [%s] %s: %s", row[0], row[1], row[2], row[3]);
}

void cmdImports(ref Config config)
{
    import std.stdio : writefln;
    scope Database store = new Database(config.dbPath);
    ImportRecord[] list = store.imports();
    if (list.length == 0)
        writefln("No imports");
    foreach (ref ImportRecord rec; list)
        writefln("#%d %s %s  %s .. %s  %d event(s), imported %s",
            rec.id, rec.source, rec.account, rec.covered.from, rec.covered.to,
            rec.rows, rec.importedAt);
}

template DVER(uint ver)
{
    enum DVER =
        cast(char)((ver / 1000) + '0') ~ "." ~
        cast(char)(((ver % 1000) / 100) + '0') ~
        cast(char)(((ver % 100) / 10) + '0') ~
        cast(char)((ver % 10) + '0');
}

// Hack to get arsd-official version at compile-time
enum string arsdVersion = () {
    // string import resolved at compile time
    enum selectionsJson = import("dub.selections.json");
    enum parsed = parseJSON(selectionsJson);                            
    enum ver = parsed["versions"]["arsd-official"].str;
    return ver;  // "11.5.3" 
}();

void printline(string field, string value)
{
    writefln("%*s  %s", -16, field ? field : "", value);
}

void cliVersion()
{
    import core.stdc.stdlib : exit;
    import server.config : VERSION;
    static immutable string BUILT       = "Built: " ~ __TIMESTAMP__;
    static immutable string COMPILER    = __VENDOR__ ~ " " ~ DVER!__VERSION__;
    printline("vrcd-server",    VERSION);
    printline(null,             BUILT);
    printline("License",        "BSD-3-Clause-Clear");
    printline(null,             "Copyright 2026 (c) dd86k <dd@dax.moe>");
    printline("Homepage",       "https://github.com/dd86k/vrcd");
    printline("Compiler",       COMPILER);
    
    import ddcurl.libcurl : curlVersion;
    printline("libcurl",        curlVersion());
    
    printline("arsd-official",  arsdVersion);
    
    exit(0);
}

/// server_state key of the last instance the logged-in user was in.
private enum string SELF_LAST_LOCATION_KEY = "self_last_location";

/// Maximum number of individual GET /users/{id} calls per re-seed pass.
/// Bounds the repair work to avoid spamming the VRChat API.
private enum int REPAIR_CAP = 25;

/// Minimum rate-limit headroom before the repair pass is skipped.
private enum int REPAIR_HEADROOM = 50;

/// Fetch the friends list from VRChat, repair any obviously-stale entries,
/// backfill world names and instance occupancy, and swap the result into
/// the tracker. Holds the shared VRChat API mutex for the duration of the
/// REST work.
void doReseed(HTTPClient client, RateLimitTracker rateLimiter,
    Mutex vrcApiMutex, WorldCache worldCache, InstanceCache instanceCache,
    FriendsTracker tracker, void delegate() reauth)
{
    logInfo("Re-seed: starting pass");

    JSONValue[] allFriends;
    int repairedCount;
    int mismatchCount;
    int worldFetchCount;
    int instanceFetchCount;

    synchronized (vrcApiMutex)
    {
        allFriends = fetchAllFriendsLocked(client, rateLimiter, reauth);
        if (allFriends.length == 0)
        {
            logWarning("Re-seed: bulk fetch returned no friends, aborting pass");
            return;
        }

        // Broken-friend repair.
        repairBrokenFriendsLocked(allFriends, client, rateLimiter,
            repairedCount, mismatchCount);

        // World-name backfill: walk unique worldIds and prime the cache.
        worldFetchCount = backfillWorldNamesLocked(allFriends, worldCache, rateLimiter);

        // Instance occupancy backfill: walk unique public locations.
        instanceFetchCount = backfillInstancesLocked(allFriends, instanceCache, rateLimiter);
    }

    logInfo("Re-seed: fetched=%d mismatches=%d repaired=%d worlds_fetched=%d instances_fetched=%d",
        allFriends.length, mismatchCount, repairedCount, worldFetchCount, instanceFetchCount);

    FriendsTracker.FriendState[string] newMap = FriendsTracker.buildFriendMap(allFriends);
    tracker.replaceAll(newMap);
}

/// Paginate /auth/user/friends (both online and offline pages).
/// Caller must hold vrcApiMutex.
private JSONValue[] fetchAllFriendsLocked(HTTPClient client, RateLimitTracker rateLimiter,
    void delegate() reauth)
{
    import std.format : format;

    enum int PAGE_SIZE = 100;
    JSONValue[] allFriends;

    // A 401 means VRChat rejected the session cookie (expired or revoked).
    // Re-authenticate once and retry, then give up so a persistently bad
    // session can't spin. The guard spans both the online and offline pages:
    // one refresh restores the cookie for every remaining request.
    bool reauthed = false;

    logInfo("Fetching friends list from VRChat API...");

    foreach (bool offlinePage; [false, true])
    {
        int offset;
        while (true)
        {
            if (rateLimiter)
                rateLimiter.waitIfNeeded();

            string path = format!"/auth/user/friends?offset=%d&n=%d&offline=%s"(
                offset, PAGE_SIZE, offlinePage ? "true" : "false");
            HTTPResponse resp = client.get(path);
            if (rateLimiter)
                rateLimiter.update(resp);

            if (resp.code == 401 && reauth && reauthed == false)
            {
                reauthed = true;
                logWarning("Friends fetch got HTTP 401; re-authenticating and retrying");
                reauth();
                continue; // Retry the same page with the refreshed session.
            }

            if (resp.code != 200)
            {
                logWarning("Failed to fetch friends (offline=%s offset=%d): HTTP %d",
                    offlinePage, offset, resp.code);
                break;
            }

            JSONValue json = parseJSON(resp.text);
            if (json.type != JSONType.array)
            {
                logWarning("Unexpected friends response type");
                break;
            }

            JSONValue[] page = json.array;
            foreach (ref JSONValue f; page)
                allFriends ~= f;

            logInfo("Fetched %d friends (offline=%s offset=%d)",
                page.length, offlinePage, offset);

            if (page.length < PAGE_SIZE)
                break;

            offset += PAGE_SIZE;
        }
    }

    return allFriends;
}

/// Walk the friend list and individually refetch any whose derived state
/// (from `platform`) disagrees with the bulk-reported location, or whose
/// `location == "traveling"`. Caps the number of individual calls.
/// Caller must hold vrcApiMutex.
private void repairBrokenFriendsLocked(ref JSONValue[] friendsArr,
    HTTPClient client, RateLimitTracker rateLimiter,
    out int repairedCount, out int mismatchCount)
{
    if (rateLimiter)
    {
        if (rateLimiter.isBlocked())
        {
            logWarning("Repair pass skipped: rate limited");
            return;
        }
        int remaining = rateLimiter.getRemaining();
        if (remaining >= 0 && remaining < REPAIR_HEADROOM)
        {
            logWarning("Repair pass skipped: rate-limit headroom low (%d < %d)",
                remaining, REPAIR_HEADROOM);
            return;
        }
    }

    foreach (size_t i, ref JSONValue f; friendsArr)
    {
        if (repairedCount >= REPAIR_CAP)
            break;

        string userId;
        if (const(JSONValue)* v = "id" in f)
            userId = v.str;
        if (userId.length == 0)
            continue;

        string platform;
        if (const(JSONValue)* v = "platform" in f)
            platform = v.str;

        string location;
        if (const(JSONValue)* v = "location" in f)
            location = v.str;

        // Derive expected state from platform and compare to bulk location.
        // platform == "web"  -> expected active (location "offline")
        // platform empty     -> expected offline
        // else               -> expected online (location should be real)
        bool mismatched;
        if (platform == "web")
        {
            // Active-on-website: location should be offline/empty/offline:offline.
            mismatched = location.length > 0 && location != "offline"
                && location != "offline:offline";
        }
        else if (platform.length == 0)
        {
            mismatched = location.length > 0 && location != "offline"
                && location != "offline:offline";
        }
        else
        {
            // In-game platform: should have a real instance or private.
            mismatched = location.length == 0
                || location == "offline"
                || location == "offline:offline";
        }

        bool traveling = location == "traveling";
        if (mismatched == false && traveling == false)
            continue;

        ++mismatchCount;

        if (rateLimiter)
            rateLimiter.waitIfNeeded();

        try
        {
            HTTPResponse resp = client.get("/users/" ~ userId);
            if (rateLimiter)
                rateLimiter.update(resp);
            if (resp.code != 200)
            {
                logWarning("Repair: GET /users/%s -> HTTP %d", userId, resp.code);
                continue;
            }
            JSONValue fresh = parseJSON(resp.text);
            if (fresh.type != JSONType.object)
                continue;
            friendsArr[i] = fresh;
            ++repairedCount;
            logDebug("Repair: refreshed %s (platform=%s location=%s -> new)",
                userId, platform, location);
        }
        catch (Exception e)
        {
            logWarning("Repair: GET /users/%s failed: %s", userId, e.msg);
        }
    }
}

/// Walk the friend list, extract unique world IDs, and call
/// WorldCache.resolveLocked on each so subsequent snapshot builds can
/// return a name via tryGet. Caller must hold vrcApiMutex.
private int backfillWorldNamesLocked(JSONValue[] friendsArr,
    WorldCache worldCache, RateLimitTracker rateLimiter)
{
    if (worldCache is null)
        return 0;

    bool[string] seen;
    int fetched;

    foreach (ref JSONValue f; friendsArr)
    {
        string location;
        if (const(JSONValue)* v = "location" in f)
            location = v.str;

        string worldId = WorldCache.extractWorldId(location);
        if (worldId is null)
            continue;
        if (worldId in seen)
            continue;
        seen[worldId] = true;

        if (rateLimiter)
        {
            if (rateLimiter.isBlocked())
            {
                logWarning("World-name backfill stopping: rate limited");
                break;
            }
            int remaining = rateLimiter.getRemaining();
            if (remaining >= 0 && remaining < REPAIR_HEADROOM)
            {
                logWarning("World-name backfill stopping: headroom low (%d)", remaining);
                break;
            }
        }

        // resolveLocked returns the cached name if fresh, otherwise fetches.
        // It only incurs a REST call on a true cache miss.
        string name = worldCache.resolveLocked(worldId);
        if (name && name != worldId)
            ++fetched;
    }

    return fetched;
}

/// Walk the friend list, extract unique public instance locations, and
/// call InstanceCache.resolveLocked on each so snapshot builds can return
/// occupancy via tryGet. Caller must hold vrcApiMutex.
private int backfillInstancesLocked(JSONValue[] friendsArr,
    InstanceCache instanceCache, RateLimitTracker rateLimiter)
{
    if (instanceCache is null)
        return 0;

    bool[string] seen;
    int fetched;

    foreach (ref JSONValue f; friendsArr)
    {
        string location;
        if (const(JSONValue)* v = "location" in f)
            location = v.str;

        if (InstanceCache.isResolvable(location) == false)
            continue;
        if (location in seen)
            continue;
        seen[location] = true;

        if (rateLimiter)
        {
            if (rateLimiter.isBlocked())
            {
                logWarning("Instance backfill stopping: rate limited");
                break;
            }
            int remaining = rateLimiter.getRemaining();
            if (remaining >= 0 && remaining < REPAIR_HEADROOM)
            {
                logWarning("Instance backfill stopping: headroom low (%d)", remaining);
                break;
            }
        }

        InstanceInfo info = instanceCache.resolveLocked(location);
        if (info.known)
            ++fetched;
    }

    return fetched;
}

/// Take one VRChat event the way the live stream does: enrich it, update the
/// roster, store and broadcast what is not noise, and fold it into the inbox
/// and groups. `worldCache` and `dropaPortal` may be null.
///
/// Orchestrates: enrich -> tracker -> (maybe suppress raw) -> store/broadcast
/// synthetics -> push friends snapshot. Suppression: when the tracker
/// produces a synthetic avatar-change, the triggering raw event
/// (friend-location/friend-update/user-update/user-location) is just noise
/// so we drop it instead of polluting the log and the live feed.
void ingestEvent(VRCEvent event, APIServer apiServer, Database store,
    WorldCache worldCache, DropaPortal dropaPortal)
{
    logDebug("ingestEvent: type=%s", event.typeRaw);
    FriendsTracker tracker = apiServer.getFriendsTracker();

    tracker.enrichContent(event);
    if (worldCache)
        worldCache.enrichWorldName(event);

    // Process event to see if a friend changed
    EventChange friendsChanged = tracker.processEvent(event);
    VRCEvent[] synthetics = tracker.takePendingSynthetics();

    // Surface self world transitions to the DropAPortal sidecar.
    // Filter raw events here so the sidecar stays self-contained.
    // enqueueVisit is mutex-guarded and safe to call regardless of
    // thread state, so no liveness check is needed.
    if (dropaPortal && event.type == EventType.userLocation)
    {
        string selfId = tracker.getSelfUserId();
        string evUserId;
        if (const(JSONValue)* v = "userId" in event.content)
            if (v.type == JSONType.string)
                evUserId = v.str;
        if (selfId.length > 0 && evUserId == selfId)
        {
            string location;
            if (const(JSONValue)* v = "location" in event.content)
                if (v.type == JSONType.string)
                    location = v.str;
            string worldId = WorldCache.extractWorldId(location);
            if (worldId.length > 0)
                dropaPortal.enqueueVisit(worldId, event.receivedAt.toUnixTime!long());
        }
    }

    // A friend-location with location="traveling" is the first half of a
    // world transition; the arrival event follows seconds later carrying
    // the concrete instance. Persisting both produces feed doubles. Emit
    // an ephemeral friend-traveling instead — broadcast live so clients
    // can show a "Joining X" indicator, but never stored. Tracker state
    // already absorbed the transient via processEvent above.
    VRCEvent traveling;
    bool isTraveling = false;
    if (event.type == EventType.friendLocation)
    {
        if (const(JSONValue)* v = "location" in event.content)
        {
            if (v.type == JSONType.string && v.str == "traveling")
                isTraveling = true;
        }
    }
    if (isTraveling)
    {
        JSONValue tc;
        tc["userId"] = JSONValue("");
        if (const(JSONValue)* v = "userId" in event.content)       tc["userId"] = *v;
        if (const(JSONValue)* v = "displayName" in event.content)  tc["displayName"] = *v;
        if (const(JSONValue)* v = "travelingToLocation" in event.content) tc["travelingToLocation"] = *v;
        if (const(JSONValue)* v = "worldName" in event.content)    tc["worldName"] = *v;
        if (const(JSONValue)* v = "world" in event.content)        tc["world"] = *v;
        traveling = VRCEvent(
            EventType.friendTraveling,
            "friend-traveling",
            tc,
            event.receivedAt,
            JSONValue([
                "type":    JSONValue("friend-traveling"),
                "content": JSONValue(tc.toString()),
            ]).toString()
        );
    }

    // Drop avatar-noise raws when they bring no new info: nothing in our
    // cached friend state moved that a synthetic does not already report
    // (VRChat re-emits friend-update / friend-location even when no
    // observable property changed).
    // A picture change alone does not count: it follows the avatar for
    // anyone without an icon set, so it redraws the roster without
    // earning a row in the log.
    // Also drop traveling friend-locations; currently no use for saving it.
    bool suppressRaw = isTraveling
        || (isAvatarNoiseEvent(event.type) && friendsChanged.loggable == false);
    if (suppressRaw)
    {
        logTrace("suppressed raw %s (synthetics=%d loggable=%s traveling=%s)",
            event.typeRaw, synthetics.length, friendsChanged.loggable, isTraveling);
    }
    else
    {
        long eventId = store.storeEvent(event);
        logTrace("[#%d %s] %s", eventId, event.typeRaw, event.content.toString());
        apiServer.broadcast(event, eventId);
        apiServer.processPromotions(event);
    }

    // Ephemeral broadcast: id=0 signals "not persisted, do not advance
    // client high-water mark."
    if (isTraveling)
    {
        logTrace("[#0 friend-traveling] %s", traveling.content.toString());
        apiServer.broadcast(traveling, 0);
    }

    foreach (ref syn; synthetics)
    {
        long synId = store.storeEvent(syn);
        logInfo("[#%d %s] %s", synId, syn.typeRaw, syn.content.toString());
        apiServer.broadcast(syn, synId);
        apiServer.processPromotions(syn);
    }

    // The inbox lives server-side: fold the event in and push the new
    // snapshot, so a front-end connecting later still sees a request
    // that arrived -- or stops seeing one answered -- while it was down.
    if (isNotificationEvent(event.type))
        apiServer.processNotificationEvent(event);

    if (isGroupEvent(event.type))
        apiServer.processGroupEvent(event);

    if (friendsChanged.snapshot)
        apiServer.broadcastFriendsSnapshot();

    if (tracker.takePendingSelfChange())
        apiServer.broadcastSelf();

    // Saved so a server restart does not forget it.
    string lastLocation = tracker.takeLastLocationChange();
    if (lastLocation.length > 0)
        store.setState(SELF_LAST_LOCATION_KEY, lastLocation);
}

// As per tradition, keep main() at the end of module
int main(string[] args)
{
    version (Posix)
    {
        import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;

        // OpenSSL and libcurl both write with write(2) and neither passes
        // MSG_NOSIGNAL: a front-end that hangs up mid-response, or a VRChat
        // connection that drops, would otherwise kill the daemon outright
        // from whichever thread happened to be writing. Ignored, the write
        // fails, the call returns an error, and the connection is dropped
        // the way any other lost connection is.
        signal(SIGPIPE, SIG_IGN);
    }

    Config config = Config.defaults();
    uint cliSet; // Bitmask of fields explicitly set by CLI.
    bool helpConfig;

    GetoptResult opts = void;
    try opts = getopt(args,
        std.getopt.config.caseSensitive,
        "basedir|b", "Base directory for all config/data files", (string _, string val) {
            config.setBaseDir(val);
            cliSet |= Config.SET_DB | Config.SET_AUTH | Config.SET_COOKIE_JAR;
        },
        "config|c", "Path to config file", (string _, string val) {
            config.configPath = val;
        },
        "db|d",     "Path to SQLite database", (string _, string val) {
            config.dbPath = val;
            cliSet |= Config.SET_DB;
        },
        "listen|l", "Listen address (host:port)", (string _, string val) {
            config.parseListen(val);
            config.listenRequested = true;
            cliSet |= Config.SET_LISTEN;
        },
        "stdio",    "Serve the launching front-end over stdin/stdout (embedded mode)", () {
            config.stdio = true;
        },
        "secret",   "Shared secret for client auth", (string _, string val) {
            config.apiSecret = val;
            cliSet |= Config.SET_SECRET;
        },
        "totp-secret", "Base32 TOTP secret to auto-answer VRChat's 2FA prompt", (string _, string val) {
            config.totpSecret = val;
            cliSet |= Config.SET_TOTP;
        },
        "auth|a",   "Path to credentials file", (string _, string val) {
            config.credentialsPath = val;
            cliSet |= Config.SET_AUTH;
        },
        "verbose|v","Enable verbose logging", () {
            config.verbose = true;
            cliSet |= Config.SET_VERBOSE;
        },
        "log-file|L","Append log output to file", (string _, string val) {
            config.logFilePath = val;
            cliSet |= Config.SET_LOG_FILE;
        },
        "reconnect-interval", "Base seconds between VRChat WS reconnect attempts (doubles per failure)", (string _, string val) {
            import std.conv : to;
            import core.time : dur;
            config.reconnectInterval = dur!"seconds"(val.to!int);
        },
        "reconnect-max", "Cap on the exponential reconnect backoff in seconds", (string _, string val) {
            import std.conv : to;
            import core.time : dur;
            config.reconnectMax = dur!"seconds"(val.to!int);
        },
        "prune-retain", "Delete events older than AMOUNT UNIT (e.g. '3 months')", (string _, string val) {
            import server.config : parsePruneRetain;
            config.pruneRetain = parsePruneRetain(val);
            cliSet |= Config.SET_PRUNE;
        },
        "tls-cert", "Path to PEM TLS certificate (enables TLS when paired with --tls-key)", (string _, string val) {
            config.tlsCertPath = val;
            cliSet |= Config.SET_TLS_CERT;
        },
        "tls-key",  "Path to PEM TLS private key", (string _, string val) {
            config.tlsKeyPath = val;
            cliSet |= Config.SET_TLS_KEY;
        },
        "tls-ca",   "Path to CA certificate for client verification (mTLS)", (string _, string val) {
            config.tlsCaPath = val;
            cliSet |= Config.SET_TLS_CA;
        },
        "tls-verify-client", "Require clients to present a valid certificate", () {
            config.tlsVerifyClient = true;
            cliSet |= Config.SET_TLS_VERIFY;
        },
        "tls-port", "Separate port for TLS connections", (string _, string val) {
            import std.conv : to;
            config.tlsPort = val.to!ushort;
            cliSet |= Config.SET_TLS_PORT;
        },
        "tls-only", "Disable plain TCP listener when TLS is active", () {
            config.tlsOnly = true;
            cliSet |= Config.SET_TLS_ONLY;
        },
        "no-auto-claim", "Do not claim inventory bundles (drops, gifts) as they arrive", () {
            config.autoClaim = false;
            cliSet |= Config.SET_AUTO_CLAIM;
        },
        "import-vrcx", "Import a VRCX database's friend history once signed in", (string _, string val) {
            config.importVRCXPath = val;
        },
        "undo-import", "Undo an import by ID at startup (see the 'imports' command)", (string _, string val) {
            import std.conv : to;
            config.undoImportId = val.to!long;
        },
        "mock", "Serve a scenario file instead of connecting to VRChat (in-memory database)", (string _, string val) {
            config.mockPath = val;
        },
        "version",  "Show version page and exit", &cliVersion,
        "help-config", "Show effective config paths and exit", &helpConfig,
    );
    catch (Exception ex)
    {
        stderr.writeln("error: ", ex.msg);
        return 1;
    }

    // Load config file after CLI so we can use --config to set the path.
    // Fields explicitly set on CLI are preserved; file fills in the rest.
    config.loadFromFile(config.configPath, cliSet);

    if (opts.helpWanted)
    {
        defaultGetoptPrinter(
            "vrcd server - VRChat event recorder\n" ~
            "\n" ~
            "Usage: server [commands...] [options...]\n" ~
            "\n" ~
            "Commands:\n" ~
            "  run      Start the server (default)\n" ~
            "  auth     Interactive login to VRChat\n" ~
            "  events   Query stored events\n" ~
            "  imports  List finished imports\n" ~
            "\n" ~
            "Options:",
            opts.options,
        );
        return 0;
    }

    if (helpConfig)
    {
        import std.file : exists;
        import std.conv : text;
        printline("Config file", config.configPath ~ (exists(config.configPath) ? " (loaded)" : " (not found)"));
        printline("Database", config.dbPath);
        printline("Credentials", config.credentialsPath);
        printline("Cookie jar", config.cookieJarPath);
        printline("Listen", text(config.listenAddr, ":", config.listenPort));
        printline("Secret", config.apiSecret.length > 0 ? "(set)" : "(not set)");
        printline("Log file", config.logFilePath.length > 0 ? config.logFilePath : "(not set)");
        printline("Verbose", config.verbose ? "true" : "false");
        printline("Prune retain", config.pruneRetain.length > 0 ? config.pruneRetain : "(disabled)");
        printline("Auto-claim", config.autoClaim ? "true" : "false");
        return 0;
    }

    // Set up logging, if log-file is set, do not bother creating the console appender
    LogLevel logLevel = config.verbose ? LogLevel.trace : LogLevel.info;
    if (config.logFilePath.length > 0)
    {
        try
        {
            FileAppender fileAppender = new FileAppender(config.logFilePath);
            fileAppender.setLevels(logUpTo(logLevel));
            logAddAppender(fileAppender);
        }
        catch (Exception ex)
        {
            stderr.writeln("error: could not open log file '", config.logFilePath, "': ", ex.msg);
            return 1;
        }
    }
    else
    {
        ConsoleAppender logAppender = new ConsoleAppender();
        logAppender.setLevels(logUpTo(logLevel));
        logAddAppender(logAppender);
    }
    
    // Useless: [ddcurl.utils:35] data=74DF5C6EE6ED size=105
    logSetModuleLevels("ddcurl.utils", LogLevel.none);
    // Noise at rest: [ddcurl.websocket:86] curl_ws_recv: code=0 curl_ws_frame
    // { age=0 flags=1 offset=0 left=0 len=2976 }. Kept under --verbose anyway:
    // `flags` is the only place the frame *kind* is visible, since ddcurl's
    // WebSocketMessage carries a status and a close code but not the opcode.
    logSetModuleLevels("ddcurl.websocket", logUpTo(config.verbose ? LogLevel.trace : LogLevel.none));
    // Do NOT mute this module: server.main only logs the two transitions,
    // never why. Close codes, handshake HTTP status, curl errors and the
    // backoff decision are all reported from here, and a muted module is how
    // a flapping connection reads as a clean log.
    logSetModuleLevels("server.vrchat.websocket", logUpTo(config.verbose ? LogLevel.debugging : LogLevel.info));
    // Useless: [server.api:473] sendLine: len=16
    // The other two offenders (per-message dispatch and "pong received") no
    // longer fire for ping/pong at all, so only the trace level needs capping.
    // Do NOT mute this module outright: client connects, drops, pong timeouts
    // and stalled sends are all reported from here, and losing those warnings
    // means a client silently stops receiving events with nothing in the log.
    logSetModuleLevels("server.api", logUpTo(config.verbose ? LogLevel.debugging : LogLevel.info));
    // ddhttp.http has some useful and useless entries, don't disable it yet
    
    // Throws and prints by default
    if (args.length > 1)
    {
        foreach (string command; args[1..$])
        {
            switch (command)
            {
                case "run":
                    cmdRun(config);
                    break;
                case "auth":
                    cmdAuth(config);
                    break;
                case "events":
                    cmdEvents(config);
                    break;
                case "imports":
                    cmdImports(config);
                    break;
                default:
                    logError("Unknown command: %s", command);
                    break;
            }
        }
    }
    else // by default, run
    {
        cmdRun(config);
    }
    
    return 0;
}