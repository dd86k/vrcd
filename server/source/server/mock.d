/// Offline stand-in for VRChat: a fixed scenario served over the normal API.
///
/// For working on the front-ends without a VRChat session, and for taking the
/// same screenshot twice. Nothing here talks to VRChat, and the database is
/// in memory, so every run starts from the scenario and nothing else.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module server.mock;

import core.thread : Thread;
import core.time : Duration, dur;
import std.algorithm.mutation : SwapStrategy;
import std.algorithm.sorting : sort;
import std.algorithm.comparison : clamp, max, min;
import std.conv : to;
import std.datetime.systime : SysTime, Clock;
import std.file : exists, isDir, read, readText;
import std.path : absolutePath, buildPath, dirName;
import std.json;

import ddlogger;

import server.api;
import server.authdelegate : AuthDelegator, AuthRequest, AuthRequestKind, AuthResponse;
import server.content : ImageResult, InventoryFilter, isImageTag, isValidFileId,
    passesFilter, sniffImageMime, trimFile, trimInventoryItem, trimPrint;
import server.database;
import server.events;
import server.friends;
import server.groups : GroupsTracker, isMemberOf;
import server.userimage : UserImage;
import vrcd.notifications;

/// One scenario event, `offset` from when the server started.
struct MockEvent
{
    Duration offset;
    string type;
    JSONValue content;
}

/// A scenario file, parsed.
///
/// The file is a JSON object, every key optional:
/// - `now`: ISO 8601 time the scenario happens at, for repeatable screenshots.
///   Absent means the time the server started.
/// - `self`: the signed-in user, shaped like VRChat's user object
/// - `friends`: the roster, shaped like VRChat's friends listing
/// - `notifications`, `notificationsV2`: the inbox, as VRChat's two listings
/// - `users`: anyone a profile may be opened for, shaped like VRChat's user
///   object. Self and the roster answer too, so this is for strangers and for
///   fuller friend profiles.
/// - `moderations`: mutes and blocks, as VRChat's player moderation listing
/// - `groups`: full group objects. Those you are a member of make your list,
///   the rest only answer when their pane is opened.
/// - `announcements`: each group's current announcement, as VRChat's
///   announcement object. `groupId` picks the group.
/// - `groupAdmin`: per group ID, `members`, `bans`, `requests` and `audit`
///   as VRChat lists them, for the admin view.
/// - `files`: your uploads (icons, gallery, stickers, emoji), as VRChat's file
///   objects. `tags` picks the section and `versions` the picture.
/// - `prints`, `inventory`: as VRChat lists them. An inventory item with
///   `isArchived` only shows under the archive.
/// - `images`: folder of pictures named `<file id>.png`, relative to the file
/// - `events`: `{"at": "-5m", "type": "friend-online", "content": {...}}`
/// - `signIn`: 2FA method a delegated sign-in asks for after the credentials,
///   "totp", "otp" or "emailOtp". Absent means already signed in.
///
/// An event at or before zero is history, stored as is. One after zero is
/// sent live at that time through the same path as a VRChat event, so it
/// moves the roster and the inbox too.
struct MockScenario
{
    /// SysTime.init when the file sets none.
    SysTime now;
    JSONValue self;
    JSONValue[] friends;
    JSONValue[] notificationsV1;
    JSONValue[] notificationsV2;
    JSONValue[] moderations;
    JSONValue[] files;
    JSONValue[] prints;
    JSONValue[] inventory;
    /// Group objects by group ID.
    JSONValue[string] groups;
    /// Announcement objects by group ID.
    JSONValue[string] announcements;
    /// Admin lists by group ID, each an object of arrays by list name.
    JSONValue[string] groupAdmin;
    /// Profiles by user ID, `users` winning over the roster and self.
    JSONValue[string] users;
    /// Absolute, or null when the file sets none.
    string imageDir;
    /// Oldest first.
    MockEvent[] history;
    /// Soonest first.
    MockEvent[] live;
    /// 2FA method of the delegated sign-in, or null for none.
    string signIn;
}

/// Read and check the scenario at `path`. Throws with a message naming the
/// offending entry.
MockScenario loadScenario(string path)
{
    JSONValue root = parseJSON(readText(path));
    if (root.type != JSONType.object)
        throw new Exception("scenario is not a JSON object");

    MockScenario s;

    if (const(JSONValue)* v = "now" in root)
    {
        if (v.type != JSONType.string)
            throw new Exception("'now' is not a string");
        try s.now = SysTime.fromISOExtString(v.str);
        catch (Exception ex)
            throw new Exception("'now': " ~ ex.msg);
    }

    if (const(JSONValue)* v = "self" in root)
    {
        if (v.type != JSONType.object)
            throw new Exception("'self' is not an object");
        s.self = *v;
    }

    s.friends = objectArray(root, "friends");
    s.notificationsV1 = objectArray(root, "notifications");
    s.notificationsV2 = objectArray(root, "notificationsV2");

    s.moderations = objectArray(root, "moderations");
    s.files = objectArray(root, "files");
    s.prints = objectArray(root, "prints");
    s.inventory = objectArray(root, "inventory");
    foreach (size_t i, JSONValue entry; objectArray(root, "groups"))
    {
        const(JSONValue)* id = "id" in entry;
        if (id is null || id.type != JSONType.string || id.str.length == 0)
            throw new Exception("groups[" ~ i.to!string ~ "]: 'id' is missing or not a string");
        s.groups[id.str] = entry;
    }
    foreach (size_t i, JSONValue entry; objectArray(root, "announcements"))
    {
        const(JSONValue)* id = "groupId" in entry;
        if (id is null || id.type != JSONType.string || id.str.length == 0)
            throw new Exception("announcements[" ~ i.to!string ~ "]: 'groupId' is missing or not a string");
        s.announcements[id.str] = entry;
    }
    if (const(JSONValue)* v = "groupAdmin" in root)
    {
        if (v.type != JSONType.object)
            throw new Exception("'groupAdmin' is not an object");
        foreach (string id, ref const(JSONValue) lists; v.object)
        {
            if (lists.type != JSONType.object)
                throw new Exception("groupAdmin." ~ id ~ ": not an object");
            s.groupAdmin[id] = lists;
        }
    }

    if (s.self.type == JSONType.object)
        addUser(s, s.self, "self");
    foreach (size_t i, JSONValue entry; s.friends)
    {
        // The friends listing leaves this out, it being the listing.
        JSONValue friend = entry;
        if (("isFriend" in friend) is null)
            friend["isFriend"] = JSONValue(true);
        addUser(s, friend, "friends[" ~ i.to!string ~ "]");
    }
    foreach (size_t i, JSONValue entry; objectArray(root, "users"))
        addUser(s, entry, "users[" ~ i.to!string ~ "]");

    if (const(JSONValue)* v = "images" in root)
    {
        if (v.type != JSONType.string)
            throw new Exception("'images' is not a string");
        s.imageDir = absolutePath(v.str, dirName(absolutePath(path)));
        if (exists(s.imageDir) == false || isDir(s.imageDir) == false)
            throw new Exception("'images': not a folder: " ~ s.imageDir);
    }

    foreach (size_t i, JSONValue entry; objectArray(root, "events"))
    {
        string where = "events[" ~ i.to!string ~ "]";
        MockEvent e;

        const(JSONValue)* at = "at" in entry;
        if (at is null || at.type != JSONType.string)
            throw new Exception(where ~ ": 'at' is missing or not a string");
        try e.offset = parseOffset(at.str);
        catch (Exception ex)
            throw new Exception(where ~ ": " ~ ex.msg);

        const(JSONValue)* type = "type" in entry;
        if (type is null || type.type != JSONType.string || type.str.length == 0)
            throw new Exception(where ~ ": 'type' is missing or not a string");
        e.type = type.str;

        e.content = JSONValue.emptyObject;
        if (const(JSONValue)* v = "content" in entry)
        {
            if (v.type != JSONType.object)
                throw new Exception(where ~ ": 'content' is not an object");
            e.content = *v;
        }

        if (e.offset > Duration.zero)
            s.live ~= e;
        else
            s.history ~= e;
    }

    if (const(JSONValue)* v = "signIn" in root)
    {
        if (v.type != JSONType.string || (v.str != "totp" && v.str != "otp" && v.str != "emailOtp"))
            throw new Exception("'signIn' is not \"totp\", \"otp\" or \"emailOtp\"");
        s.signIn = v.str;
    }

    // Stable, so events at the same time keep their file order.
    sort!((a, b) => a.offset < b.offset, SwapStrategy.stable)(s.history);
    sort!((a, b) => a.offset < b.offset, SwapStrategy.stable)(s.live);
    return s;
}

/// Load self, roster, inbox and history into `server` and `store`, with
/// history timestamps counted from `start`. Call before the server starts.
void applyScenario(ref MockScenario s, APIServer server, Database store, SysTime start)
{
    FriendsTracker tracker = server.getFriendsTracker();

    if (s.self.type == JSONType.object)
    {
        FriendsTracker.FriendState[string] built = FriendsTracker.buildFriendMap([ s.self ]);
        foreach (string id, ref FriendsTracker.FriendState f; built)
            tracker.setSelf(id, f.displayName, f.currentAvatar,
                f.status, f.statusDescription, f.bio, f.pronouns, f.bioLinks,
                UserImage(f.imageFileId, f.imageVersion));
    }

    tracker.replaceAll(FriendsTracker.buildFriendMap(s.friends));

    server.getModerationsTracker().replaceFromAPI(s.moderations);

    GroupsTracker groups = server.getGroupsTracker();
    // Empty, but marks the list loaded, which upsert needs.
    groups.replaceFromAPI(null);
    foreach (string id, ref JSONValue g; s.groups)
        if (isMemberOf(g))
            groups.upsert(g);

    // After the roster, which is where a sender's name comes from.
    NotificationInfo[] inbox;
    foreach (JSONValue entry; s.notificationsV1)
        inbox ~= parseNotificationObject(entry, senderName(tracker, entry));
    foreach (JSONValue entry; s.notificationsV2)
        inbox ~= parseNotificationV2Object(entry, senderName(tracker, entry));
    server.replaceNotifications(inbox);

    foreach (ref MockEvent e; s.history)
    {
        VRCEvent event = makeEvent(e, start + e.offset);
        tracker.enrichContent(event);
        store.storeEvent(event);
    }

    server.setStandIn(new MockStandIn(s));
    server.setVRChatStatus(true, null);

    logInfo("Mock: %d friend(s), %d group(s), %d notification(s), %d event(s), %d live",
        s.friends.length, s.groups.length, inbox.length, s.history.length, s.live.length);
}

/// Send the live events to `ingest` on a background thread, each its offset
/// from now, stamped with its offset from `start`.
void startLiveEvents(MockEvent[] live, SysTime start, void delegate(VRCEvent) ingest)
{
    if (live.length == 0)
        return;

    SysTime began = Clock.currTime();
    Thread t = new Thread({
        foreach (ref MockEvent e; live)
        {
            Duration wait = (began + e.offset) - Clock.currTime();
            if (wait > Duration.zero)
                Thread.sleep(wait);
            logInfo("Mock: live %s", e.type);
            ingest(makeEvent(e, start + e.offset));
        }
    });
    t.isDaemon = true;
    t.start();
}

/// Ask the front-ends through `d` for credentials, then a `method` 2FA code,
/// on a background thread. The password "wrong" and a code that is not six
/// digits are refused with VRChat's retry errors, the rest is accepted.
/// Cancelling stops the asking.
void startMockSignIn(AuthDelegator d, string method)
{
    import std.algorithm.searching : all;
    import std.ascii : isDigit;

    Thread t = new Thread({
        string error;
        for (;;)
        {
            AuthResponse r = d.requestFromClient(AuthRequest(AuthRequestKind.credentials, null, error));
            if (r.cancelled)
                return logInfo("Mock: sign-in cancelled");
            if (r.username.length > 0 && r.password != "wrong")
                break;
            error = "Invalid Username/Email or Password";
        }
        error = null;
        for (;;)
        {
            AuthResponse r = d.requestFromClient(AuthRequest(AuthRequestKind.twoFactor, method, error));
            if (r.cancelled)
                return logInfo("Mock: sign-in cancelled");
            if (r.code.length == 6 && r.code.all!isDigit)
                break;
            error = "Invalid code, try again";
        }
        logInfo("Mock: signed in");
    });
    t.isDaemon = true;
    t.start();
}

/// Parse a signed offset such as "-5m", "+10s" or "-1h30m". Units are s, m, h
/// and d. Throws on anything else.
Duration parseOffset(string text)
{
    import std.ascii : isDigit;

    string s = text;
    bool negative;
    if (s.length > 0 && (s[0] == '-' || s[0] == '+'))
    {
        negative = s[0] == '-';
        s = s[1 .. $];
    }
    if (s.length == 0)
        throw new Exception("bad offset '" ~ text ~ "'");

    Duration total;
    while (s.length > 0)
    {
        size_t i;
        while (i < s.length && isDigit(s[i]))
            ++i;
        if (i == 0 || i == s.length)
            throw new Exception("bad offset '" ~ text ~ "'");

        long n = s[0 .. i].to!long;
        switch (s[i])
        {
            case 's': total += dur!"seconds"(n); break;
            case 'm': total += dur!"minutes"(n); break;
            case 'h': total += dur!"hours"(n); break;
            case 'd': total += dur!"days"(n); break;
            default:
                throw new Exception("bad unit '" ~ s[i] ~ "' in offset '" ~ text ~ "'");
        }
        s = s[i + 1 .. $];
    }
    return negative ? -total : total;
}
unittest
{
    assert(parseOffset("-5m") == -dur!"minutes"(5));
    assert(parseOffset("+10s") == dur!"seconds"(10));
    assert(parseOffset("10s") == dur!"seconds"(10));
    assert(parseOffset("-1h30m") == -(dur!"hours"(1) + dur!"minutes"(30)));
    assert(parseOffset("0s") == Duration.zero);

    foreach (string bad; [ "", "-", "5", "m", "5x", "-5m3" ])
    {
        bool threw;
        try parseOffset(bad);
        catch (Exception) threw = true;
        assert(threw, bad);
    }
}

private:

/// Array of objects under `key` in `root`, empty when absent. Throws when
/// it is something else.
JSONValue[] objectArray(JSONValue root, string key)
{
    JSONValue* v = key in root;
    if (v is null)
        return null;
    if (v.type != JSONType.array)
        throw new Exception("'" ~ key ~ "' is not an array");
    foreach (size_t i, ref JSONValue entry; v.array)
        if (entry.type != JSONType.object)
            throw new Exception(key ~ "[" ~ i.to!string ~ "] is not an object");
    return v.array;
}

/// Add `entry` to the profiles under its ID, `where` naming it in an error.
void addUser(ref MockScenario s, JSONValue entry, string where)
{
    const(JSONValue)* id = "id" in entry;
    if (id is null || id.type != JSONType.string || id.str.length == 0)
        throw new Exception(where ~ ": 'id' is missing or not a string");
    s.users[id.str] = entry;
}

/// Profiles, groups, pictures and content from the scenario, for the server to
/// answer with.
class MockStandIn : StandIn
{
    /// Serve what `s` holds. Pictures come from its image folder, if any.
    this(ref MockScenario s)
    {
        this.s = s;
    }

    JSONValue user(string userId)
    {
        if (JSONValue* v = userId in s.users)
            return *v;
        return JSONValue.init;
    }

    JSONValue group(string groupId)
    {
        if (JSONValue* v = groupId in s.groups)
            return *v;
        return JSONValue.init;
    }

    JSONValue announcement(string groupId)
    {
        if (JSONValue* v = groupId in s.announcements)
            return *v;
        // A known group without one has none.
        if (groupId in s.groups)
            return JSONValue.emptyObject;
        return JSONValue.init;
    }

    JSONValue[] groupAdmin(string groupId, string list)
    {
        JSONValue[] entries;
        if (JSONValue* lists = groupId in s.groupAdmin)
            if (JSONValue* v = list in *lists)
                if (v.type == JSONType.array)
                    entries = v.array;
        return entries;
    }

    ImageResult image(string fileId)
    {
        ImageResult result;
        // The ID lands in a path.
        if (s.imageDir.length == 0 || isValidFileId(fileId) == false)
        {
            result.error = "Not in the mock scenario";
            return result;
        }
        string path = buildPath(s.imageDir, fileId ~ ".png");
        if (exists(path) == false)
        {
            result.error = "Not in the mock scenario";
            return result;
        }
        result.data = cast(const(ubyte)[]) read(path);
        result.mimeType = sniffImageMime(result.data);
        result.success = true;
        return result;
    }

    JSONValue listFiles(string tag, int n, int offset)
    {
        if (isImageTag(tag) == false)
            throw new Exception("Invalid tag: " ~ tag);

        JSONValue[] tagged;
        foreach (JSONValue file; s.files)
            if (hasString(file, "tags", tag))
                tagged ~= file;

        size_t from = min(cast(size_t) max(offset, 0), tagged.length);
        size_t to = min(from + clamp(n, 1, 100), tagged.length);
        JSONValue files = JSONValue.emptyArray;
        foreach (JSONValue file; tagged[from .. to])
            files.array ~= trimFile(file);
        return files;
    }

    JSONValue listPrints()
    {
        JSONValue prints = JSONValue.emptyArray;
        foreach (JSONValue print; s.prints)
            prints.array ~= trimPrint(print);
        return prints;
    }

    JSONValue listInventory(InventoryFilter filter, out long totalCount)
    {
        JSONValue items = JSONValue.emptyArray;
        foreach (JSONValue item; s.inventory)
        {
            bool archived;
            if (const(JSONValue)* v = "isArchived" in item)
                archived = v.type == JSONType.true_;
            if (archived != filter.archived || passesFilter(item, filter) == false)
                continue;
            items.array ~= trimInventoryItem(item);
        }
        totalCount = items.array.length;
        return items;
    }

    JSONValue listInventoryDrops()
    {
        return JSONValue.emptyArray;
    }

private:
    MockScenario s;
}

/// Whether the array under `key` in `obj` holds the string `want`.
bool hasString(JSONValue obj, string key, string want)
{
    if (const(JSONValue)* v = key in obj)
        if (v.type == JSONType.array)
            foreach (const(JSONValue) e; v.array)
                if (e.type == JSONType.string && e.str == want)
                    return true;
    return false;
}

/// Roster name of a notification's sender, or null.
string senderName(FriendsTracker tracker, JSONValue entry)
{
    if (const(JSONValue)* v = "senderUserId" in entry)
        if (v.type == JSONType.string)
            return tracker.getDisplayName(v.str);
    return null;
}

/// Build the event VRChat would have sent for `e`, received at `at`.
VRCEvent makeEvent(ref MockEvent e, SysTime at)
{
    return VRCEvent(toEventType(e.type), e.type, e.content, at,
        JSONValue([
            "type":    JSONValue(e.type),
            "content": JSONValue(e.content.toString()),
        ]).toString());
}
