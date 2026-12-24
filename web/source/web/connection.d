/// Link to vrcd-server over the JSON-L server-client API.
///
/// A single background thread owns the socket: it connects, authenticates,
/// answers keepalive pings, and keeps a snapshot of the logged-in user that
/// HTTP request handlers read from any ddhttpd thread.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module web.connection;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration, dur;
import std.base64 : Base64;
import std.conv : to;
import std.json;
import std.socket;
import std.string : indexOf, strip;

import ddlogger;
import vrcd.debugging;
import vrcd.events;
import vrcd.friends;
import vrcd.notifications;
import vrcd.promotions;
import web.images;
import web.profiles;

/// First reconnect delay; doubles on every consecutive failure.
private enum Duration RECONNECT_BASE = dur!"seconds"(2);
/// Upper bound for the reconnect backoff.
private enum Duration RECONNECT_MAX = dur!"seconds"(60);

/// How many past events to pull on connect. The server caps `fetch_older` at
/// 500 per request.
private enum int FEED_BACKLOG = 200;

/// Protocol version that added `get_notifications`. An older server answers
/// it with an `error`, so the inbox asks only when it will be understood.
private enum long PROTOCOL_NOTIFICATIONS = 4;

/// Protocol version that added the content API (`get_inventory`,
/// `inventory_action`, `get_image`).
private enum long PROTOCOL_CONTENT = 2;

/// Protocol version that added the moderation API (`get_moderations`,
/// `moderate_user`, `unfriend`).
private enum long PROTOCOL_MODERATION = 3;

/// Protocol version that added full user profiles (`get_user`).
private enum long PROTOCOL_PROFILES = 7;

/// Protocol version that added profile editing (`set_profile`). An older
/// server answers it with an `error`, so the editor is not drawn at all rather
/// than offering a SAVE that cannot work.
private enum long PROTOCOL_PROFILE_EDIT = 8;

/// Protocol version that added filtered inventory listings, which is how the
/// exclusive stickers and emoji are asked for apart from the props in the inventory.
private enum long PROTOCOL_INVENTORY_FILTER = 11;

/// Protocol version that added promotion rules (`get_promotions`, `set_promotions`).
private enum long PROTOCOL_PROMOTIONS = 15;

/// Protocol version that echoes a save's `request_id`, which is how a save
/// tells its own answer from another front-end's.
private enum long PROTOCOL_PROMOTION_IDS = 16;

/// Protocol version that added `status-change` events and rules that
/// require a status (`statuses`).
private enum long PROTOCOL_STATUS_RULES = 17;

/// Protocol version that added groups (`get_groups`, `get_group`, `group_action`).
private enum long PROTOCOL_GROUPS = 18;

/// Protocol version that added `get_group_announcement`.
private enum long PROTOCOL_ANNOUNCEMENTS = 19;

/// Protocol version that added `friend_request`.
private enum long PROTOCOL_FRIEND_REQUESTS = 20;

/// Protocol version that added group admin (`get_group_admin`, `group_admin`).
private enum long PROTOCOL_GROUP_ADMIN = 22;

/// Protocol version whose `world` replies carry the world details.
private enum long PROTOCOL_WORLDS = 23;

/// Protocol version that added user notes (`set_note`, `user_note`).
private enum long PROTOCOL_NOTES = 24;

/// Protocol version that added `get_user_history`.
private enum long PROTOCOL_HISTORY = 25;

/// Protocol version that echoes a `request_id` on every answer, `error` included.
private enum long PROTOCOL_REQUEST_IDS = 26;

/// Seconds a fetched history is served. It moves with every friend event and
/// costs vrcd-server no VRChat call, so this only spares a redraw loop.
private enum long HISTORY_TTL = 10;

/// Byte budget for proxied images. Thumbnails run tens of kilobytes each, so
/// this holds a few hundred of them; past that the oldest are dropped and
/// re-fetched if they are looked at again.
private enum size_t IMAGE_CACHE_BYTES = 32 * 1024 * 1024;

/// Snapshot of the logged-in VRChat user, from the server's `self` message.
struct SelfInfo
{
    /// False until the server has told us who is logged in.
    bool known;
    string id;
    string displayName;
    string status;
    string statusDescription;
    string bio;
    string pronouns;
    string[] bioLinks;
    /// Own profile picture, as a file for the image proxy. Same shape as a
    /// friend's, since the profile tab draws both through one path.
    string imageFileId;
    long imageVersion;
    /// Last instance VRChat put us in, kept after leaving it, and its world.
    string lastLocation;
    string lastWorldName;
}

/// Snapshot of the link to vrcd-server itself.
struct LinkStatus
{
    /// Connected and authenticated to vrcd-server.
    bool connected;
    /// vrcd-server's own VRChat WebSocket state, from its `status` message.
    bool vrchatConnected;
    /// Protocol version reported in `auth_ok`. Zero when unknown.
    long serverVersion;
    /// Last connection or authentication error.
    string lastError;
}

/// vrcd-server's SQLite store, as its `stats` reply describes it.
///
/// These are the server's own numbers, not this front-end's: the event count
/// is every event ever logged, while the feed here holds the last page of them.
struct StoreStats
{
    /// False until the first `stats` reply lands.
    bool known;
    long eventCount;
    long worldCacheCount;
    long avatarCacheCount;
    long dbSizeBytes;
}

/// One event, labelled and reduced to what the feed shows. The timestamp
/// stays as the server's ISO 8601 UTC string so the browser can render it in
/// the viewer's own timezone.
struct FeedEntry
{
    long id;
    string eventType;
    string label;
    string user;
    string detail;
    string receivedAt;
}

/// Outcome of the most recent self-invite, for feedback on the page.
struct JoinResult
{
    /// False until a join has been attempted this session.
    bool attempted;
    string location;
    bool success;
    string error;
    /// Number of the answer, so the page tells a repeat of the last one from old news.
    long answered;
}

/// Outcome of the most recent status change, for feedback on the page.
struct StatusUpdate
{
    /// False until a status change has been asked for this session.
    bool attempted;
    /// True while vrcd-server has yet to answer for one. Held here rather than
    /// in the browser because the answer arrives as a broadcast: every browser
    /// showing the profile has to be able to tell that one is on its way.
    bool pending;
    /// What was asked for, which the reply does not carry. Empty for a field
    /// the request left alone.
    string status;
    string statusDescription;
    bool success;
    string error;
    /// Number of the answer, so the page tells a repeat of the last one from old news.
    long answered;
}

/// Which fields a profile edit carries. Separate from the values, since an
/// empty bio is a bio somebody cleared and an absent one is a bio the editor
/// did not touch.
struct ProfileFields
{
    bool bio;
    bool pronouns;
    bool links;
    bool languages;

    /// Whether anything at all is being changed.
    bool any() const
    {
        return bio || pronouns || links || languages;
    }
}

/// Outcome of the most recent profile edit, on the same terms as
/// `StatusUpdate`: the page is waiting on it, and so is every other browser
/// open on the same profile.
struct ProfileUpdate
{
    /// False until a profile edit has been asked for this session.
    bool attempted;
    /// True while vrcd-server has yet to answer for one.
    bool pending;
    bool success;
    string error;
}

/// Outcome of the most recent note edit, on the same terms as `ProfileUpdate`.
struct NoteUpdate
{
    /// False until a note edit has been asked for this session.
    bool attempted;
    /// True while vrcd-server has yet to answer for one.
    bool pending;
    bool success;
    string error;
    /// Who the note is about.
    string userId;
}

/// Last note change vrcd-server announced, so the page can patch the profile
/// it holds. `revision` counts changes this session, so a page that missed one
/// knows to drop what it holds.
struct NoteChange
{
    long revision;
    string userId;
    string note;
}

/// A VRChat sign-in prompt vrcd-server has delegated to its front-ends.
///
/// vrcd-server holds the VRChat session. When it runs headless and needs
/// credentials or a 2FA code it asks whoever is connected over the JSON-L API,
/// and the first answer wins. This is the same delegation the desktop app
/// answers, so either front-end can sign the server in.
struct AuthPrompt
{
    /// False when nothing is being asked for.
    bool active;
    /// "credentials" or "two_factor".
    string kind;
    /// 2FA method on a two_factor prompt: "totp", "otp", or "emailOtp".
    string method;
    /// What went wrong last time (e.g. "Invalid code"). Empty on a first ask.
    string error;
}

/// Outcome of the most recent accept/hide, for feedback on the page.
struct NotifyActionResult
{
    /// False until a notification action has been taken this session.
    bool attempted;
    string notificationId;
    string action;
    bool success;
    string error;
    /// Number of the answer, so the page tells a repeat of the last one from old news.
    long answered;
}

/// What a tracked request asked for.
private enum RequestKind { join, notification, status }

/// A request vrcd-server may refuse with a plain `error`.
private struct Request
{
    RequestKind kind;
    /// Location or notification ID. Empty for a status change.
    string target;
    /// Notification action.
    string action;
}

/// The STUFF sections, in the order the page shows them.
///
/// The first four are tags on VRChat's files API, the last two have endpoints
/// of their own. They are one list here because the page treats them as one:
/// six lists of pictures with an action or two attached.
immutable string[6] CONTENT_SECTIONS =
    [ "gallery", "icon", "sticker", "emoji", "prints", "inventory" ];

/// How many entries a files page asks for. vrcd-server caps this at 100, and
/// VRChat caps most of these sections well below that, so one page is usually
/// the whole section.
enum int CONTENT_PAGE = 100;

/// Index of a section in `CONTENT_SECTIONS`, or -1 when the name is not one.
/// Doubles as validation for a section name arriving over HTTP.
ptrdiff_t contentSectionIndex(string section)
{
    foreach (size_t i, string name; CONTENT_SECTIONS)
    {
        if (name == section)
            return i;
    }
    return -1;
}

/// Whether this section is a tag on the files API, as opposed to prints or
/// the inventory, which have endpoints of their own.
bool isFilesSection(string section)
{
    switch (section)
    {
    case "gallery", "icon", "sticker", "emoji": return true;
    default:                                    return false;
    }
}

/// Whether this section has a second group of entries VRChat handed out.
///
/// Stickers and emoji are the two the account can both upload and be given:
/// an upload is a file, a gift is an inventory entry, and only the filtered
/// inventory listing separates the second from the props.
bool hasExclusives(string section)
{
    switch (section) {
    case "sticker", "emoji": return true;
    default:                 return false;
    }
}

/// One section's entries, exactly as vrcd-server trimmed them.
///
/// Entries are handed to the browser over HTTP rather than in the state
/// broadcast: a few hundred would ride along with every friend movement, and
/// the tab that shows them is usually not even open.
struct ContentSnapshot
{
    /// True while a request for this section is outstanding.
    bool loading;
    /// True once a reply has landed. Stays true across a refresh, so the list
    /// on screen is not blanked while a newer one is on its way.
    bool loaded;
    /// Bumped on every change. The page re-fetches the entries when it moves.
    long revision;
    /// True when the last page came back full, so there may be another.
    bool more;
    /// Total VRChat reports for the inventory, which can exceed what is held:
    /// vrcd-server stops paging at 500 items. Zero for the other sections,
    /// which report no total of their own.
    long totalCount;
    /// Entries as vrcd-server trimmed them, held rather than re-modelled: this
    /// side renders them and has no opinion about what a file is.
    JSONValue[] items;
    string error;
    /// The stickers or emoji VRChat handed out, which are inventory items
    /// rather than files: a second listing, drawn as a second group under the
    /// same section. Empty for every other section. Its own loading flag and
    /// error, since neither of the section's two answers should hold the
    /// other's list back.
    JSONValue[] exclusive;
    bool exclusiveLoading;
    string exclusiveError;
}

/// Outcome of the most recent action on a piece of content: an equip, a
/// delete, an icon change, an upload.
struct ContentActionResult
{
    /// False until an action has been taken this session.
    bool attempted;
    /// The action asked for: "equip", "delete_file", "upload_image", ...
    string action;
    /// What it was aimed at: an item, file or print ID, or the tag an upload
    /// went to. Empty when the action carries no target (clearing the icon).
    string id;
    bool success;
    string error;
}

/// One muted or blocked user.
///
/// A player moderation is not limited to friends, so the entry carries the
/// display name VRChat last had for them: there may be no roster entry to look
/// it up in.
struct ModeratedUser
{
    string userId;
    string displayName;
}

/// The mute and block lists, as vrcd-server last gave them.
///
/// These ride in the state broadcast rather than being fetched like the STUFF
/// sections: an entry is a name and an ID, and nothing asks for them until a
/// browser has already been sent a roster many times their size.
struct ModerationSnapshot
{
    /// True while a `get_moderations` is outstanding.
    bool loading;
    /// True once a reply has landed. Stays true across a refresh, so the lists
    /// on screen are not blanked while newer ones are on their way.
    bool loaded;
    ModeratedUser[] muted;
    ModeratedUser[] blocked;
    string error;
}

/// Outcome of the most recent moderation: a mute, a block, an unfriend, or a
/// friend request.
struct ModerationActionResult
{
    /// False until one has been taken this session.
    bool attempted;
    /// "mute", "unmute", "block", "unblock", "unfriend", "friend_request" or
    /// "cancel_friend_request".
    string action;
    string userId;
    /// Who that was, for the page's toast. vrcd-server fills it in from the
    /// roster or from VRChat's answer, so it survives a name this side never
    /// had.
    string displayName;
    bool success;
    string error;
}

/// The user's groups, as vrcd-server last gave them.
struct GroupSnapshot
{
    /// True while a `get_groups` is outstanding.
    bool loading;
    /// True once a list has landed. Stays set across a refresh.
    bool loaded;
    /// Entries as vrcd-server built them, passed through to the page.
    JSONValue groups;
    string error;
}

/// Outcome of the most recent group action.
struct GroupActionResult
{
    /// False until one has been taken this session.
    bool attempted;
    string action;
    string groupId;
    /// Group name for the page's toast, when known.
    string name;
    /// Visibility asked for, for the `visibility` action.
    string value;
    /// What a join became: "member" or "requested".
    string membershipStatus;
    bool success;
    string error;
    /// Counts answers, so two identical ones still read as two.
    long serial;
}

/// Outcome of a group admin action, for the page's toast.
struct GroupAdminResult
{
    /// False until one has been taken this session.
    bool attempted;
    string action;
    string groupId;
    string userId;
    string roleId;
    /// Group name for the toast, when known.
    string name;
    bool success;
    string error;
    /// Counts answers, so two identical ones still read as two.
    long serial;
}

/// Cache key of one admin list page. Starts with the group ID and a slash.
private string adminPageKey(string groupId, string list, long offset, string query)
{
    import std.conv : to;

    return groupId ~ "/" ~ list ~ "/" ~ offset.to!string ~ "/" ~ query;
}

/// Promotion rules, as vrcd-server last broadcast them.
struct PromotionsSnapshot
{
    /// True once a `promotions` message has landed.
    bool loaded;
    PromotionRule[] rules;
    /// True while a `set_promotions` sent from this link is unanswered.
    bool saving;
    /// Bumped on each answer to a save from this link, so the page can tell a new one.
    long answered;
    /// Why the last save from here was refused, empty when it went through.
    string error;
}

/// TCP client for the vrcd-server JSON-L API.
///
/// Only the messages the web front-end renders are interpreted (`self`,
/// `status`, `friends`, `join_instance_result`); everything else is logged and
/// dropped. TLS is not wired up yet, so this expects a plain listener
/// (loopback, or a tunnel).
class ServerLink
{
    this(string host, ushort port, string secret)
    {
        this.host = host;
        this.port = port;
        this.secret = secret;
        this.stateMutex = new Mutex();
        this.sendMutex = new Mutex();
        this.images = new ImageCache(IMAGE_CACHE_BYTES);
        this.profiles = new ProfileCache();
        this.groupPanes = new ProfileCache();
        this.groupAnnouncements = new ProfileCache();
        this.groupAdminPages = new ProfileCache();
        this.worldPanes = new ProfileCache();
        this.histories = new ProfileCache(HISTORY_TTL);
    }

    /// Set the callback fired after any state change worth re-rendering.
    /// Runs on the network thread, outside the state lock.
    void setChangeCallback(void delegate() callback)
    {
        this.onChange = callback;
    }

    /// Set the callback fired when feed entries arrive. `reset` marks a fresh
    /// backlog that replaces whatever the browser is showing; otherwise the
    /// entries are appended.
    void setFeedCallback(void delegate(FeedEntry[] entries, bool reset) callback)
    {
        this.onFeed = callback;
    }

    /// Start the network thread. Returns immediately; the link connects and
    /// reconnects on its own for the lifetime of the process.
    void start()
    {
        Thread thread = new Thread(&runLoop);
        thread.isDaemon = true;
        thread.start();
    }

    /// Current snapshot of the logged-in user.
    SelfInfo self()
    {
        synchronized (stateMutex)
            return selfInfo;
    }

    /// Current snapshot of the link state.
    LinkStatus status()
    {
        synchronized (stateMutex)
            return linkStatus;
    }

    /// vrcd-server's database counters. Unknown until the first `stats` reply.
    StoreStats stats()
    {
        synchronized (stateMutex)
            return storeStats;
    }

    /// Current friend roster. Empty until the first `friends` snapshot lands.
    FriendRoster roster()
    {
        synchronized (stateMutex)
            return friendRoster;
    }

    /// Outcome of the most recent self-invite.
    JoinResult joinResult()
    {
        synchronized (stateMutex)
            return lastJoin;
    }

    /// Outcome of the most recent status change.
    StatusUpdate statusResult()
    {
        synchronized (stateMutex)
            return lastStatus;
    }

    /// Outcome of the most recent profile edit.
    ProfileUpdate profileResult()
    {
        synchronized (stateMutex)
            return lastProfile;
    }

    /// Whether vrcd-server is new enough to take a profile edit at all.
    bool canEditProfile()
    {
        synchronized (stateMutex)
            return linkStatus.serverVersion >= PROTOCOL_PROFILE_EDIT;
    }

    /// Outcome of the most recent note edit.
    NoteUpdate noteResult()
    {
        synchronized (stateMutex)
            return lastNote;
    }

    /// Last note change vrcd-server announced.
    NoteChange noteChange()
    {
        synchronized (stateMutex)
            return lastNoteChange;
    }

    /// Whether vrcd-server is new enough to take a note edit.
    bool canEditNotes()
    {
        synchronized (stateMutex)
            return linkStatus.serverVersion >= PROTOCOL_NOTES;
    }

    /// Pending notifications, oldest first. Empty until the server's
    /// `notifications` snapshot lands.
    NotificationInfo[] notifications()
    {
        synchronized (stateMutex)
            return inbox;
    }

    /// Outcome of the most recent accept/hide.
    NotifyActionResult notifyResult()
    {
        synchronized (stateMutex)
            return lastNotifyAction;
    }

    /// The VRChat sign-in prompt the server is waiting on, if any.
    AuthPrompt authPrompt()
    {
        synchronized (stateMutex)
            return pendingAuth;
    }

    /// One section's snapshot. Empty until its first reply, and empty for a
    /// name that is not a section.
    ContentSnapshot content(string section)
    {
        ptrdiff_t index = contentSectionIndex(section);
        if (index < 0)
            return ContentSnapshot.init;

        synchronized (stateMutex)
            return sections[index];
    }

    /// Outcome of the most recent content action: equip, delete, icon, upload.
    ContentActionResult contentResult()
    {
        synchronized (stateMutex)
            return lastContentAction;
    }

    /// The mute and block lists. Empty until the first reply lands.
    ModerationSnapshot moderations()
    {
        synchronized (stateMutex)
            return moderationList;
    }

    /// Promotion rules and the state of a save from here.
    PromotionsSnapshot promotions()
    {
        synchronized (stateMutex)
            return promotionList;
    }

    /// Whether vrcd-server can hold promotion rules.
    bool canPromote()
    {
        LinkStatus current = status();
        return current.connected && current.serverVersion >= PROTOCOL_PROMOTIONS;
    }

    /// Whether vrcd-server can run rules on status changes.
    bool canRequireStatus()
    {
        return status().serverVersion >= PROTOCOL_STATUS_RULES;
    }

    /// Replace the whole rule set. Safe to call from an HTTP thread.
    void requestSetPromotions(PromotionRule[] rules)
    {
        string error;
        LinkStatus current = status();
        if (current.connected == false)
            error = "Not connected to vrcd-server";
        else if (current.serverVersion < PROTOCOL_PROMOTIONS)
            error = "This vrcd-server is too old for notification rules (needs protocol v15)";

        if (error is null)
        {
            string requestId;
            synchronized (stateMutex)
            {
                promotionList.saving = true;
                promotionList.error = null;
                promotionRequestId = "save-" ~ (++promotionSaveCount).to!string;
                requestId = promotionRequestId;
            }
            notifyChange();
            logInfo("Saving %d promotion rule(s)", rules.length);
            if (sendMessage(JSONValue([
                "type":       JSONValue("set_promotions"),
                "rules":      buildRulesJSON(rules),
                "request_id": JSONValue(requestId),
            ])))
                return;
            error = "Not connected to vrcd-server";
        }

        synchronized (stateMutex)
        {
            promotionList.saving = false;
            promotionList.error = error;
            ++promotionList.answered;
        }
        notifyChange();
        logWarning("Promotion rules dropped: %s", error);
    }

    /// Outcome of the most recent mute, block or unfriend.
    ModerationActionResult moderationResult()
    {
        synchronized (stateMutex)
            return lastModeration;
    }

    /// Ask vrcd-server for the mute and block lists. Safe to call from an HTTP
    /// thread.
    ///
    /// VRChat sends no WebSocket events for player moderations, so nothing
    /// else keeps these current: they are asked for once per connection and
    /// then only when the page presses refresh, which is what `force` is. A
    /// moderation made from here updates them without a refetch, since
    /// vrcd-server re-broadcasts the lists after its own successful calls.
    ///
    /// Params:
    ///   force = Re-fetch even when the lists are already held.
    void requestModerations(bool force)
    {
        bool ask;
        synchronized (stateMutex)
        {
            if (moderationList.loading)
                return;
            if (force == false && moderationList.loaded)
                return;

            // Fills in the reason when it says no, so the page hears why
            // rather than sitting on "Loading...".
            ask = moderationsUnavailable() == false;
            if (ask)
            {
                moderationList.loading = true;
                moderationList.error = null;
            }
        }
        notifyChange();

        if (ask == false)
            return;

        logInfo("Requesting moderations");
        if (sendMessage(JSONValue([ "type": JSONValue("get_moderations") ])))
            return;

        failModerations("Not connected to vrcd-server");
    }

    /// Mute, unmute, block, unblock, unfriend or friend request someone.
    ///
    /// Params:
    ///   action = "mute", "unmute", "block", "unblock", "unfriend",
    ///            "friend_request" or "cancel_friend_request".
    ///   userId = Who it is aimed at. Not necessarily a friend: a moderation
    ///            outlives the friendship it started in.
    void requestModeration(string action, string userId)
    {
        logInfo("Moderation %s: %s", action, userId);

        // Connected first: a link that is down reports version zero, and
        // "too old" would be the wrong thing to say about a server that has
        // not been asked yet.
        LinkStatus current = status();
        if (current.connected == false)
        {
            failModeration(action, userId, "Not connected to vrcd-server");
            return;
        }

        if (current.serverVersion < PROTOCOL_MODERATION)
        {
            failModeration(action, userId, "This vrcd-server is too old to " ~
                "moderate (needs protocol v3)");
            return;
        }

        bool friendRequest = action == "friend_request" ||
            action == "cancel_friend_request";
        if (friendRequest && current.serverVersion < PROTOCOL_FRIEND_REQUESTS)
        {
            failModeration(action, userId, "This vrcd-server is too old to " ~
                "send friend requests (needs protocol v20)");
            return;
        }

        // Unfriending and friend requests are not player moderations and have
        // their own calls, but they reach the page through the same result
        // slot: all are "something was done to a person", and one at a time is
        // all the page offers.
        JSONValue message;
        if (friendRequest)
            message = JSONValue([
                "type":    JSONValue("friend_request"),
                "action":  JSONValue(action == "friend_request" ? "send" : "cancel"),
                "user_id": JSONValue(userId),
            ]);
        else if (action == "unfriend")
            message = JSONValue([
                "type":    JSONValue("unfriend"),
                "user_id": JSONValue(userId),
            ]);
        else
            message = JSONValue([
                "type":    JSONValue("moderate_user"),
                "action":  JSONValue(action),
                "user_id": JSONValue(userId),
            ]);

        if (sendMessage(message) == false)
            failModeration(action, userId, "Not connected to vrcd-server");
    }

    /// The user's groups. Empty until the first reply lands.
    GroupSnapshot groups()
    {
        synchronized (stateMutex)
            return groupList;
    }

    /// Outcome of the most recent group action.
    GroupActionResult groupResult()
    {
        synchronized (stateMutex)
            return lastGroupAction;
    }

    /// Ask vrcd-server for the group list. Safe to call from an HTTP thread.
    /// Without `force` this does nothing once a list is held.
    void requestGroups(bool force)
    {
        bool ask;
        synchronized (stateMutex)
        {
            if (groupList.loading)
                return;
            if (force == false && groupList.loaded)
                return;

            ask = groupsUnavailable() == false;
            if (ask)
            {
                groupList.loading = true;
                groupList.error = null;
            }
        }
        notifyChange();

        if (ask == false)
            return;

        logInfo("Requesting groups");
        if (sendMessage(JSONValue([ "type": JSONValue("get_groups") ])))
            return;

        synchronized (stateMutex)
        {
            groupList.loading = false;
            groupList.error = "Not connected to vrcd-server";
        }
        notifyChange();
    }

    /// Run a member-side group action. Safe to call from an HTTP thread.
    ///
    /// Params:
    ///   action = "represent", "unrepresent", "subscribe", "unsubscribe",
    ///            "visibility", "join", "cancel_request" or "leave".
    ///   groupId = Group it is aimed at.
    ///   value = Visibility for the `visibility` action, else empty.
    void requestGroupAction(string action, string groupId, string value)
    {
        logInfo("Group %s: %s", action, groupId);

        string error;
        LinkStatus current = status();
        if (current.connected == false)
            error = "Not connected to vrcd-server";
        else if (current.serverVersion < PROTOCOL_GROUPS)
            error = "This vrcd-server is too old for groups (needs protocol v18)";

        if (error is null)
        {
            JSONValue message = JSONValue([
                "type":     JSONValue("group_action"),
                "action":   JSONValue(action),
                "group_id": JSONValue(groupId),
            ]);
            if (value.length > 0)
                message["value"] = JSONValue(value);
            if (sendMessage(message))
                return;
            error = "Not connected to vrcd-server";
        }

        GroupActionResult result;
        result.attempted = true;
        result.action = action;
        result.groupId = groupId;
        result.value = value;
        result.error = error;
        synchronized (stateMutex)
        {
            result.serial = lastGroupAction.serial + 1;
            lastGroupAction = result;
        }
        notifyChange();

        logWarning("Group %s for %s dropped: %s", action, groupId, error);
    }

    /// Look one group pane up, asking vrcd-server for it when it is not held.
    /// Never blocks, on the same terms as `profile`.
    ProfileLookup group(string groupId)
    {
        bool startFetch;
        ProfileLookup found = groupPanes.lookup(groupId, startFetch);
        if (startFetch == false)
            return found;

        LinkStatus current = status();
        string unavailable;
        if (current.connected == false)
            unavailable = "Not connected to vrcd-server";
        else if (current.serverVersion < PROTOCOL_GROUPS)
            unavailable = "This vrcd-server is too old for groups (needs protocol v18)";

        if (unavailable.length > 0)
        {
            if (found.state == ProfileState.ready)
                return found;
            groupPanes.forget(groupId);
            return ProfileLookup(ProfileState.failed, null, unavailable);
        }

        logDebug("Fetching group %s", groupId);
        bool sent = sendMessage(JSONValue([
            "type":     JSONValue("get_group"),
            "group_id": JSONValue(groupId),
        ]));

        if (sent == false)
        {
            if (found.state == ProfileState.ready)
                return found;
            groupPanes.storeFailure(groupId, "Not connected to vrcd-server");
            return ProfileLookup(ProfileState.failed, null,
                "Not connected to vrcd-server");
        }
        return found;
    }

    /// Details of one world, on the same terms as group().
    ProfileLookup world(string worldId)
    {
        bool startFetch;
        ProfileLookup found = worldPanes.lookup(worldId, startFetch);
        if (startFetch == false)
            return found;

        LinkStatus current = status();
        string unavailable;
        if (current.connected == false)
            unavailable = "Not connected to vrcd-server";
        else if (current.serverVersion < PROTOCOL_WORLDS)
            unavailable = "This vrcd-server is too old for world details (needs protocol v23)";

        if (unavailable.length > 0)
        {
            if (found.state == ProfileState.ready)
                return found;
            worldPanes.forget(worldId);
            return ProfileLookup(ProfileState.failed, null, unavailable);
        }

        logDebug("Fetching world %s", worldId);
        bool sent = sendMessage(JSONValue([
            "type":     JSONValue("get_world"),
            "world_id": JSONValue(worldId),
        ]));

        if (sent == false)
        {
            if (found.state == ProfileState.ready)
                return found;
            worldPanes.storeFailure(worldId, "Not connected to vrcd-server");
            return ProfileLookup(ProfileState.failed, null,
                "Not connected to vrcd-server");
        }
        return found;
    }

    /// One person's history out of vrcd-server's event log, on the same terms
    /// as world().
    ProfileLookup history(string userId)
    {
        bool startFetch;
        ProfileLookup found = histories.lookup(userId, startFetch);
        if (startFetch == false)
            return found;

        LinkStatus current = status();
        string unavailable;
        if (current.connected == false)
            unavailable = "Not connected to vrcd-server";
        else if (current.serverVersion < PROTOCOL_HISTORY)
            unavailable = "This vrcd-server is too old for history (needs protocol v25)";

        if (unavailable.length > 0)
        {
            if (found.state == ProfileState.ready)
                return found;
            histories.forget(userId);
            return ProfileLookup(ProfileState.failed, null, unavailable);
        }

        logDebug("Fetching history for %s", userId);
        bool sent = sendMessage(JSONValue([
            "type":    JSONValue("get_user_history"),
            "user_id": JSONValue(userId),
        ]));

        if (sent == false)
        {
            if (found.state == ProfileState.ready)
                return found;
            histories.storeFailure(userId, "Not connected to vrcd-server");
            return ProfileLookup(ProfileState.failed, null,
                "Not connected to vrcd-server");
        }
        return found;
    }

    /// Whether vrcd-server is new enough to keep histories.
    bool canHistory()
    {
        synchronized (stateMutex)
            return linkStatus.serverVersion >= PROTOCOL_HISTORY;
    }

    /// Outcome of the most recent group admin action.
    GroupAdminResult groupAdminResult()
    {
        synchronized (stateMutex)
            return lastGroupAdmin;
    }

    /// Look one page of a group's admin list up (`members`, `bans`,
    /// `requests` or `audit`, `query` searching members), asking vrcd-server
    /// for it when it is not held. Never blocks, on the same terms as `group`.
    ProfileLookup groupAdmin(string groupId, string list, long offset, string query)
    {
        string key = adminPageKey(groupId, list, offset, query);
        bool startFetch;
        ProfileLookup found = groupAdminPages.lookup(key, startFetch);
        if (startFetch == false)
            return found;

        LinkStatus current = status();
        string unavailable;
        if (current.connected == false)
            unavailable = "Not connected to vrcd-server";
        else if (current.serverVersion < PROTOCOL_GROUP_ADMIN)
            unavailable = "This vrcd-server is too old for group admin (needs protocol v22)";

        if (unavailable.length > 0)
        {
            if (found.state == ProfileState.ready)
                return found;
            groupAdminPages.forget(key);
            return ProfileLookup(ProfileState.failed, null, unavailable);
        }

        logDebug("Fetching %s of %s at %d", list, groupId, offset);
        JSONValue message = JSONValue([
            "type":     JSONValue("get_group_admin"),
            "group_id": JSONValue(groupId),
            "list":     JSONValue(list),
            "offset":   JSONValue(offset),
        ]);
        if (query.length > 0)
            message["query"] = JSONValue(query);

        if (sendMessage(message) == false)
        {
            if (found.state == ProfileState.ready)
                return found;
            groupAdminPages.storeFailure(key, "Not connected to vrcd-server");
            return ProfileLookup(ProfileState.failed, null,
                "Not connected to vrcd-server");
        }
        return found;
    }

    /// Drop one held admin list page, so the next lookup asks vrcd-server.
    void forgetGroupAdmin(string groupId, string list, long offset, string query)
    {
        groupAdminPages.forget(adminPageKey(groupId, list, offset, query));
    }

    /// Run a group admin action on member or requester `userId`. Safe to call
    /// from an HTTP thread.
    ///
    /// Params:
    ///   action = "accept", "reject", "block", "kick", "ban", "unban",
    ///            "add_role" or "remove_role".
    ///   groupId = Group it is aimed at.
    ///   userId = Member, requester or banned user.
    ///   roleId = Role for the role actions, else empty.
    void requestGroupAdmin(string action, string groupId, string userId, string roleId)
    {
        logInfo("Group admin %s: %s in %s", action, userId, groupId);

        string error;
        LinkStatus current = status();
        if (current.connected == false)
            error = "Not connected to vrcd-server";
        else if (current.serverVersion < PROTOCOL_GROUP_ADMIN)
            error = "This vrcd-server is too old for group admin (needs protocol v22)";

        if (error is null)
        {
            JSONValue message = JSONValue([
                "type":     JSONValue("group_admin"),
                "action":   JSONValue(action),
                "group_id": JSONValue(groupId),
                "user_id":  JSONValue(userId),
            ]);
            if (roleId.length > 0)
                message["role_id"] = JSONValue(roleId);
            if (sendMessage(message))
                return;
            error = "Not connected to vrcd-server";
        }

        GroupAdminResult result;
        result.attempted = true;
        result.action = action;
        result.groupId = groupId;
        result.userId = userId;
        result.roleId = roleId;
        result.error = error;
        synchronized (stateMutex)
        {
            result.serial = lastGroupAdmin.serial + 1;
            lastGroupAdmin = result;
        }
        notifyChange();

        logWarning("Group admin %s for %s dropped: %s", action, groupId, error);
    }

    /// Look a group's announcement up, asking vrcd-server for it when it is
    /// not held. Never blocks, on the same terms as `group`.
    ProfileLookup announcement(string groupId)
    {
        bool startFetch;
        ProfileLookup found = groupAnnouncements.lookup(groupId, startFetch);
        if (startFetch == false)
            return found;

        LinkStatus current = status();
        string unavailable;
        if (current.connected == false)
            unavailable = "Not connected to vrcd-server";
        else if (current.serverVersion < PROTOCOL_ANNOUNCEMENTS)
            unavailable = "This vrcd-server is too old for announcements (needs protocol v19)";

        if (unavailable.length > 0)
        {
            if (found.state == ProfileState.ready)
                return found;
            groupAnnouncements.forget(groupId);
            return ProfileLookup(ProfileState.failed, null, unavailable);
        }

        logDebug("Fetching announcement for %s", groupId);
        bool sent = sendMessage(JSONValue([
            "type":     JSONValue("get_group_announcement"),
            "group_id": JSONValue(groupId),
        ]));

        if (sent == false)
        {
            if (found.state == ProfileState.ready)
                return found;
            groupAnnouncements.storeFailure(groupId, "Not connected to vrcd-server");
            return ProfileLookup(ProfileState.failed, null,
                "Not connected to vrcd-server");
        }
        return found;
    }

    /// Ask vrcd-server for one section. Safe to call from an HTTP thread.
    ///
    /// Without `force` this is a no-op once the section has been fetched, so
    /// the page can call it every time the section is opened. A request
    /// already in flight is never doubled up: the reply reaches every browser
    /// anyway.
    ///
    /// Params:
    ///   section = One of `CONTENT_SECTIONS`.
    ///   force = Re-fetch even when the section is already held.
    void requestContent(string section, bool force)
    {
        ptrdiff_t index = contentSectionIndex(section);
        if (index < 0)
            return;

        // Stickers and emoji come from two places: the files this account
        // uploaded, and the ones VRChat handed out, which live in the
        // inventory.
        bool exclusive = hasExclusives(section)
            && status().serverVersion >= PROTOCOL_INVENTORY_FILTER;

        bool ask;
        synchronized (stateMutex)
        {
            if (sections[index].loading)
                return;
            if (force == false && sections[index].loaded)
                return;

            // Fills in the reason and bumps the revision when it says no, so
            // the page hears why rather than sitting on "Loading...".
            if (sectionUnavailable(index) == false)
            {
                sections[index].loading = true;
                sections[index].error = null;
                if (exclusive)
                {
                    sections[index].exclusiveLoading = true;
                    sections[index].exclusiveError = null;
                }
                ++sections[index].revision;
                ask = true;
            }
        }
        notifyChange();

        if (ask == false)
            return;

        if (exclusive)
        {
            logInfo("Requesting exclusive %s", section);
            if (sendMessage(exclusiveRequest(section)) == false)
            {
                failSection(index, "Not connected to vrcd-server");
                return;
            }
        }

        logInfo("Requesting %s", section);
        if (sendMessage(sectionRequest(section, 0)))
            return;

        // The link went away between the check and the send. Nothing is going
        // to answer, so say so rather than spinning on "Loading...".
        failSection(index, "Not connected to vrcd-server");
    }

    /// Ask for the next page of a files section, appending to what is held.
    /// Only the files sections page: prints and the inventory come whole.
    void requestMoreContent(string section)
    {
        ptrdiff_t index = contentSectionIndex(section);
        if (index < 0 || isFilesSection(section) == false)
            return;

        int offset;
        bool ask;
        synchronized (stateMutex)
        {
            if (sections[index].loading || sections[index].more == false)
                return;

            offset = cast(int)sections[index].items.length;
            sections[index].loading = true;
            sections[index].error = null;
            ++sections[index].revision;
            ask = true;
        }
        notifyChange();

        if (ask == false)
            return;

        logInfo("Requesting %s from offset %d", section, offset);
        if (sendMessage(sectionRequest(section, offset)))
            return;

        failSection(index, "Not connected to vrcd-server");
    }

    /// Equip, unequip, or consume an inventory item. Safe to call from an HTTP
    /// thread; the reply arrives asynchronously as an
    /// `inventory_action_result`, which also triggers a refresh.
    void requestInventoryAction(string action, string inventoryId, string slot)
    {
        logInfo("Inventory %s: %s%s", action, inventoryId,
            slot.length > 0 ? " (slot " ~ slot ~ ")" : "");

        JSONValue message = JSONValue([
            "type":         JSONValue("inventory_action"),
            "action":       JSONValue(action),
            "inventory_id": JSONValue(inventoryId),
        ]);
        if (slot.length > 0)
            message["slot"] = JSONValue(slot);

        if (sendMessage(message) == false)
            failAction(action, inventoryId);
    }

    /// Delete a file or a print, or set the profile icon. Safe to call from an
    /// HTTP thread; the reply arrives as the matching `*_result`, which also
    /// refreshes the section it changed.
    ///
    /// Params:
    ///   action = "delete_file", "delete_print", or "set_icon".
    ///   id = File or print ID. Empty on a "set_icon", which clears the icon.
    void requestContentAction(string action, string id)
    {
        logInfo("Content %s: %s", action, id.length > 0 ? id : "(none)");

        JSONValue message;
        switch (action)
        {
        case "delete_file":
            message = JSONValue([
                "type":    JSONValue("delete_file"),
                "file_id": JSONValue(id),
            ]);
            break;

        case "delete_print":
            message = JSONValue([
                "type":     JSONValue("delete_print"),
                "print_id": JSONValue(id),
            ]);
            break;

        case "set_icon":
            message = JSONValue([
                "type":    JSONValue("set_user_icon"),
                "file_id": JSONValue(id),
            ]);
            break;

        default:
            logWarning("Refusing unknown content action: %s", action);
            return;
        }

        if (sendMessage(message) == false)
            failAction(action, id);
    }

    /// Upload a PNG as a gallery image, icon, sticker, emoji, or print.
    /// vrcd-server validates the picture (PNG, size, and square for stickers
    /// and emoji) and answers with an `upload_*_result`.
    ///
    /// Params:
    ///   tag = "gallery", "icon", "sticker", "emoji", or "print".
    ///   dataBase64 = The PNG, base64-encoded.
    ///   note = Caption, prints only.
    void requestUpload(string tag, string dataBase64, string note)
    {
        string action = tag == "print" ? "upload_print" : "upload_image";
        logInfo("Uploading %s (%u base64 bytes)", tag, dataBase64.length);

        JSONValue message;
        if (tag == "print")
        {
            message = JSONValue([
                "type":        JSONValue("upload_print"),
                "data_base64": JSONValue(dataBase64),
            ]);
            if (note.length > 0)
                message["note"] = JSONValue(note);
        }
        else
        {
            message = JSONValue([
                "type":        JSONValue("upload_image"),
                "tag":         JSONValue(tag),
                "data_base64": JSONValue(dataBase64),
            ]);
        }

        if (sendMessage(message) == false)
            failAction(action, tag);
    }

    /// Point image lookups at vrcd-server's own cache directory, for when the
    /// two run on one host. Null leaves every image going over the link.
    void setImageCacheDir(string dir)
    {
        this.imageCacheDir = dir;
    }

    /// Look one proxied image up, asking vrcd-server for it when it is not
    /// held yet. Never blocks: a caller that gets `pending` back replies 202
    /// and the browser comes for it again.
    ImageLookup image(string fileId, long fileVersion, int size)
    {
        string cacheKey = ImageCache.key(fileId, fileVersion, size);

        bool startFetch;
        ImageLookup found = images.lookup(cacheKey, startFetch);
        if (startFetch == false)
            return found;

        // vrcd-server has already downloaded most of what this page asks for,
        // and when it is on this host its cache is right there. Reading it is
        // a shortcut around base64 and a round trip, not around vrcd-server: a
        // miss still goes down the link, which is where the VRChat session and
        // the download spacing live.
        if (imageCacheDir.length > 0)
        {
            DiskImage onDisk = readFromServerCache(imageCacheDir, fileId, fileVersion, size);
            if (onDisk.found)
            {
                // Into memory too: the next look skips even the disk, and the
                // entry left pending by the lookup above has to be resolved.
                images.store(cacheKey, onDisk.data, onDisk.mimeType);
                logTrace("Image %s served from vrcd-server's cache", cacheKey);
                return ImageLookup(ImageState.ready, onDisk.data, onDisk.mimeType);
            }
        }

        logTrace("Fetching image %s", cacheKey);
        bool sent = sendMessage(JSONValue([
            "type":    JSONValue("get_image"),
            "file_id": JSONValue(fileId),
            "version": JSONValue(fileVersion),
            "size":    JSONValue(size),
        ]));

        if (sent == false)
        {
            images.storeFailure(cacheKey, "Not connected to vrcd-server");
            return ImageLookup(ImageState.failed, null, null,
                "Not connected to vrcd-server");
        }
        return found;
    }

    /// Look one user profile up, asking vrcd-server for it when it is not held
    /// yet. Never blocks: a caller that gets `pending` back replies 202 and the
    /// browser comes for it again.
    ///
    /// This is the only way to see anything about somebody who is not a friend
    /// -- most of all whoever just sent a friend request, who is a name and an
    /// ID until this answers.
    ProfileLookup profile(string userId)
    {
        // An invented person, answered here. Without this the one pane a fake
        // friend request exists to open would be a spinner and then an error,
        // which is the least useful thing it could be.
        if (debugFakes && isDebugUser(userId))
        {
            JSONValue fake = buildFakeProfile(userId);
            if (fake.type == JSONType.object)
                return ProfileLookup(ProfileState.ready, fake.toString());
        }

        bool startFetch;
        ProfileLookup found = profiles.lookup(userId, startFetch);
        if (startFetch == false)
            return found;

        long version_;
        bool connected;
        synchronized (stateMutex)
        {
            version_ = linkStatus.serverVersion;
            connected = linkStatus.connected;
        }

        // Both of these are answers, not failures to fetch, so they are given
        // straight back rather than remembered: a reconnect or a server upgrade
        // should not have to wait out a cached error. A stale-but-readable
        // entry outranks either: what we have beats saying nothing.
        string unavailable;
        if (connected == false)
            unavailable = "Not connected to vrcd-server";
        else if (version_ < PROTOCOL_PROFILES)
            unavailable = "This vrcd-server is too old to serve profiles " ~
                "(needs protocol v7)";

        if (unavailable.length > 0)
        {
            if (found.state == ProfileState.ready)
                return found;

            // Nothing was sent, so the mark the lookup left has to come off:
            // the next look should try again, not wait out a reply that is not
            // coming. Not stored as a failure either, for the reason above.
            profiles.forget(userId);
            return ProfileLookup(ProfileState.failed, null, unavailable);
        }

        logDebug("Fetching profile for %s", userId);
        bool sent = sendMessage(JSONValue([
            "type":    JSONValue("get_user"),
            "user_id": JSONValue(userId),
        ]));

        if (sent == false)
        {
            if (found.state == ProfileState.ready)
                return found;
            profiles.storeFailure(userId, "Not connected to vrcd-server");
            return ProfileLookup(ProfileState.failed, null,
                "Not connected to vrcd-server");
        }
        return found;
    }

    /// Look one badge image up, asking vrcd-server for it when it is not held
    /// yet. Never blocks, on the same terms as `image`.
    ///
    /// Badges are the one picture in a profile that is not a VRChat file: they
    /// sit on a public CDN, so there is no file ID and the request names a URL.
    /// It still goes through vrcd-server rather than the browser, because this
    /// page makes no external requests -- one that phoned out would break
    /// behind a tunnel and would tell VRChat's CDN who is looking at whom.
    ///
    /// Shares the image cache, keyed by the URL. Badge art is small, there is
    /// little of it, and it never changes under a given URL, so it belongs in
    /// the same byte budget as everything else with a picture in it.
    ImageLookup badgeImage(string url)
    {
        string cacheKey = "badge:" ~ url;

        bool startFetch;
        ImageLookup found = images.lookup(cacheKey, startFetch);
        if (startFetch == false)
            return found;

        logTrace("Fetching badge image %s", url);
        bool sent = sendMessage(JSONValue([
            "type": JSONValue("get_badge_image"),
            "url":  JSONValue(url),
        ]));

        if (sent == false)
        {
            images.storeFailure(cacheKey, "Not connected to vrcd-server");
            return ImageLookup(ImageState.failed, null, null,
                "Not connected to vrcd-server");
        }
        return found;
    }

    /// Answer a credentials prompt. Safe to call from an HTTP thread; the
    /// server either signs in or asks again with an error.
    bool submitCredentials(string username, string password)
    {
        logInfo("Sending VRChat credentials for %s to vrcd-server", username);
        return answerAuth(JSONValue([
            "type":     JSONValue("auth_response"),
            "kind":     JSONValue("credentials"),
            "username": JSONValue(username),
            "password": JSONValue(password),
        ]));
    }

    /// Answer a two-factor prompt.
    bool submitTwoFactor(string code)
    {
        logInfo("Sending a %d-digit 2FA code to vrcd-server", code.length);
        return answerAuth(JSONValue([
            "type": JSONValue("auth_response"),
            "kind": JSONValue("two_factor"),
            "code": JSONValue(code),
        ]));
    }

    /// Refuse the prompt. The server gives up on that sign-in attempt, which
    /// for a headless server means it stops waiting and exits.
    bool cancelAuth()
    {
        logWarning("Cancelling the VRChat sign-in vrcd-server asked for");
        return answerAuth(JSONValue([
            "type":      JSONValue("auth_response"),
            "cancelled": JSONValue(true),
        ]));
    }

    /// Ask the server to self-invite us to an instance. Safe to call from an
    /// HTTP thread: sends are serialized and the reply arrives asynchronously
    /// as a `join_instance_result`.
    void requestJoin(string location)
    {
        logInfo("Requesting self-invite to %s", location);
        string requestId = track(Request(RequestKind.join, location));
        if (sendMessage(JSONValue([
            "type":       JSONValue("join_instance"),
            "location":   JSONValue(location),
            "request_id": JSONValue(requestId),
        ])) == false)
            fail(requestId, "Not connected to vrcd-server");
    }

    /// Set our own VRChat status, custom message, or both. Safe to call from an
    /// HTTP thread; the reply arrives asynchronously as a `set_status_result`,
    /// preceded by a fresh `self` for every front-end.
    ///
    /// Params:
    ///   status = One of "active", "join me", "ask me", "busy". Empty leaves
    ///            the status as it is.
    ///   description = Custom status message. Only sent with `setDescription`.
    ///   setDescription = Whether to send the description at all. Separate from
    ///                    it being empty, which is how the message is cleared.
    void requestStatus(string status, string description, bool setDescription)
    {
        logInfo("Setting status%s%s",
            status.length > 0 ? " to " ~ status : "",
            setDescription ? ` with message "` ~ description ~ `"` : "");

        JSONValue message = JSONValue([ "type": JSONValue("set_status") ]);
        if (status.length > 0)
            message["status"] = JSONValue(status);
        if (setDescription)
            message["status_description"] = JSONValue(description);

        // Published before the send, not after: this is what the page draws
        // "saving" from, and it should be up while the request is on the wire.
        StatusUpdate asked;
        asked.attempted = true;
        asked.pending = true;
        asked.status = status;
        asked.statusDescription = description;

        // One lock for all three: a link dropping in between would forget the
        // request and leave the picker waiting on it.
        string requestId;
        synchronized (stateMutex)
        {
            requestId = track(Request(RequestKind.status));
            statusRequestId = requestId;
            lastStatus = asked;
        }
        notifyChange();

        message["request_id"] = JSONValue(requestId);
        if (sendMessage(message) == false)
            fail(requestId, "Not connected to vrcd-server");
    }

    /// Edit our own VRChat profile: bio, the links pinned under it, pronouns,
    /// languages. Safe to call from an HTTP thread; the reply arrives
    /// asynchronously as a `set_profile_result`.
    ///
    /// Each field is sent only when its flag is set, and the flag is separate
    /// from the value being empty because an empty value is how a field is
    /// cleared. The editor sets a flag for what it changed, so two browsers
    /// open on the same profile do not write each other's stale fields back.
    ///
    /// Params:
    ///   fields = Which of the four the request carries.
    ///   bio = Profile bio, sent when `fields.bio` is set.
    ///   pronouns = Pronouns, sent when `fields.pronouns` is set.
    ///   links = Links pinned under the bio, sent when `fields.links` is set.
    ///   languages = ISO 639-3 codes, sent when `fields.languages` is set.
    void requestProfile(ProfileFields fields, string bio, string pronouns,
        string[] links, string[] languages)
    {
        logInfo("Editing profile (%s%s%s%s)",
            fields.bio       ? "bio "       : "",
            fields.pronouns  ? "pronouns "  : "",
            fields.links     ? "links "     : "",
            fields.languages ? "languages"  : "");

        JSONValue message = JSONValue([ "type": JSONValue("set_profile") ]);
        if (fields.bio)
            message["bio"] = JSONValue(bio);
        if (fields.pronouns)
            message["pronouns"] = JSONValue(pronouns);
        if (fields.links)
            message["bio_links"] = JSONValue(links);
        if (fields.languages)
            message["languages"] = JSONValue(languages);

        // Published before the send, like a status change: this is what the
        // editor draws "saving" from, and it belongs up while the request is
        // on the wire.
        ProfileUpdate asked;
        asked.attempted = true;
        asked.pending = true;

        synchronized (stateMutex)
            lastProfile = asked;
        notifyChange();

        if (sendMessage(message))
            return;

        // Nothing carried it, so answer here: the page is waiting on a
        // set_profile_result that no one is going to send.
        asked.pending = false;
        asked.error = "Not connected to vrcd-server";

        synchronized (stateMutex)
            lastProfile = asked;
        notifyChange();

        logWarning("Profile edit dropped: no link to vrcd-server");
    }

    /// Write our note on `userId`, empty to clear it. Safe to call from an HTTP
    /// thread. The reply arrives as a `set_note_result`.
    void requestNote(string userId, string note)
    {
        logInfo("Editing note on %s", userId);

        NoteUpdate asked;
        asked.attempted = true;
        asked.pending = true;
        asked.userId = userId;

        // An invented person has no account for VRChat to file a note under.
        if (debugFakes && isDebugUser(userId))
        {
            asked.pending = false;
            asked.error = "Not sent: this person is a debug fake";
            synchronized (stateMutex)
                lastNote = asked;
            notifyChange();
            return;
        }

        synchronized (stateMutex)
            lastNote = asked;
        notifyChange();

        if (sendMessage(JSONValue([
            "type":    JSONValue("set_note"),
            "user_id": JSONValue(userId),
            "note":    JSONValue(note),
        ])))
            return;

        asked.pending = false;
        asked.error = "Not connected to vrcd-server";

        synchronized (stateMutex)
            lastNote = asked;
        notifyChange();

        logWarning("Note edit dropped: no link to vrcd-server");
    }

    /// Answer a notification: `accept` or `hide` on a v1 one, `respond` or
    /// `hide` on a v2 one, `boop` on either kind of boop. Safe to call from an
    /// HTTP thread; the reply arrives asynchronously as a
    /// `notification_action_result`.
    ///
    /// Params:
    ///   notificationId = Notification to act on.
    ///   action = "accept", "hide", "respond", or "boop".
    ///   apiVersion = Which notification system it belongs to, 1 or 2.
    ///   responseType = Which of its responses was pressed ("respond" only).
    ///   responseData = That response's opaque payload, sent back with it.
    ///   userId = Who to boop back ("boop" only).
    ///   emojiId = What to boop with, `default_<name>` or a file ID.
    ///   emojiVersion = The file's version, for a file emoji.
    ///   itemId = Inventory emoji to boop with (`inv_...`), sent in place of `emojiId`.
    void requestNotificationAction(string notificationId, string action,
        int apiVersion = 1, string responseType = null, string responseData = null,
        string userId = null, string emojiId = null, long emojiVersion = 0,
        string itemId = null)
    {
        // A fake notification has nowhere to go: VRChat has never heard of it,
        // and sending it down the link would only come back a 404. Answering
        // it here is also the point -- the row has to be dismissable, or the
        // inbox fills up with debris that only a restart clears.
        //
        // Gated on debug being on rather than on the ID alone, so a crafted ID
        // can never talk a normal build into reporting success for something
        // that never happened.
        if (debugFakes && isDebugNotification(notificationId))
        {
            answerFake(notificationId, action);
            return;
        }

        logInfo("Notification %s: %s", action, notificationId);
        string requestId = track(Request(RequestKind.notification, notificationId, action));
        if (sendMessage(JSONValue([
            "type":            JSONValue("notification_action"),
            "notification_id": JSONValue(notificationId),
            "action":          JSONValue(action),
            "api_version":     JSONValue(apiVersion),
            "response_type":   JSONValue(responseType),
            "response_data":   JSONValue(responseData),
            "user_id":         JSONValue(userId),
            "emoji_id":        JSONValue(emojiId),
            "emoji_version":   JSONValue(emojiVersion),
            "inventory_item_id": JSONValue(itemId),
            "request_id":      JSONValue(requestId),
        ])) == false)
            fail(requestId, "Not connected to vrcd-server");
    }

    /// Turn the fake-notification catalogue on. Set once at startup and only
    /// read after, so it needs no lock.
    void setDebugFakes(bool on)
    {
        this.debugFakes = on;
    }

    /// Whether fakes are on, which is what puts the `debug` key in the state
    /// snapshot and the chip on the page.
    bool debugEnabled() const
    {
        return debugFakes;
    }

    /// Put one fake notification in the inbox.
    ///
    /// It goes in where a real one would, so everything downstream -- the
    /// snapshot, the badge count, the row, its buttons -- is the real path.
    ///
    /// The sender is invented rather than taken from the roster. Borrowing a
    /// friend gave the row a real face, but it tested the wrong thing: a
    /// request from somebody already on the roster opens the *friend* pane,
    /// and the reason a friend request is worth faking is that its sender is a
    /// stranger. `profile()` answers for the invented ones, so the pane it
    /// opens is a full one.
    ///
    /// Returns: false when the action is not one of the catalogue's.
    bool addFakeNotification(string action)
    {
        if (debugFakes == false || isDebugFake(action) == false)
            return false;

        synchronized (stateMutex)
        {
            NotificationInfo fake = buildFakeNotification(action, ++fakeSequence);
            if (fake.id.length == 0)
                return false;

            inbox ~= fake; // Appends, like a real arrival: see the field comment.
        }

        notifyChange();
        logInfo("Debug: added a fake %s notification", action);
        return true;
    }

    /// Take every fake back out, leaving real notifications where they are.
    void clearFakeNotifications()
    {
        if (debugFakes == false)
            return;

        size_t removed;
        synchronized (stateMutex)
        {
            NotificationInfo[] kept;
            foreach (ref NotificationInfo entry; inbox)
            {
                if (isDebugNotification(entry.id))
                    ++removed;
                else
                    kept ~= entry;
            }
            inbox = kept;
        }

        notifyChange();
        logInfo("Debug: cleared %u fake notification(s)", removed);
    }

private:
    void delegate() onChange;
    /// Whether the fake-notification catalogue is on. Startup-only.
    bool debugFakes;
    /// Counter behind each fake's ID, so two presses make two rows.
    long fakeSequence;
    void delegate(FeedEntry[] entries, bool reset) onFeed;
    /// Backlog accumulating between `event_older` messages and the
    /// `older_fetched` that terminates them. Only touched on this thread.
    FeedEntry[] pendingBacklog;
    string host;
    ushort port;
    string secret;
    Socket socket;
    string recvBuffer;
    Mutex stateMutex;
    Mutex sendMutex;
    SelfInfo selfInfo;
    LinkStatus linkStatus;
    StoreStats storeStats;
    FriendRoster friendRoster;
    JoinResult lastJoin;
    /// Pending notifications, oldest first. Order is the server's, and new
    /// arrivals append: the inbox draws buttons per row, and re-ordering
    /// under a thumb that is already reaching for one is how the wrong
    /// friend request gets accepted.
    NotificationInfo[] inbox;
    NotifyActionResult lastNotifyAction;
    StatusUpdate lastStatus;
    ProfileUpdate lastProfile;
    NoteUpdate lastNote;
    NoteChange lastNoteChange;
    AuthPrompt pendingAuth;
    /// Requests not answered yet, by `request_id`. Emptied when the link drops.
    Request[string] requests;
    /// Counter behind each request's ID.
    long requestCount;
    /// ID of the status change `lastStatus` is about.
    string statusRequestId;
    /// Counter behind `answered` on the results.
    long answerCount;
    /// One per entry in CONTENT_SECTIONS, in that order.
    ContentSnapshot[CONTENT_SECTIONS.length] sections;
    ContentActionResult lastContentAction;
    ModerationSnapshot moderationList;
    ModerationActionResult lastModeration;
    PromotionsSnapshot promotionList;
    /// ID sent with the latest save from here, and the count it is made from.
    string promotionRequestId;
    long promotionSaveCount;
    /// Proxied VRChat images. Has its own lock: HTTP threads look images up
    /// while this thread stores them, and neither needs the state lock.
    ImageCache images;
    /// Fetched user profiles, on the same terms as `images`.
    ProfileCache profiles;
    /// Fetched group panes, keyed by group ID.
    ProfileCache groupPanes;
    /// Fetched group announcements, keyed by group ID.
    ProfileCache groupAnnouncements;
    /// Fetched admin list pages, keyed by `adminPageKey`.
    ProfileCache groupAdminPages;
    /// Fetched world details, keyed by world ID.
    ProfileCache worldPanes;
    /// Fetched user histories, keyed by user ID.
    ProfileCache histories;
    GroupSnapshot groupList;
    GroupActionResult lastGroupAction;
    GroupAdminResult lastGroupAdmin;

    /// Whether the link cannot serve this section right now, filling in the
    /// reason as it says so. Caller holds the state lock.
    bool sectionUnavailable(ptrdiff_t index)
    {
        if (linkStatus.connected == false)
        {
            sections[index].error = "Not connected to vrcd-server";
            ++sections[index].revision;
            return true;
        }

        if (linkStatus.serverVersion < PROTOCOL_CONTENT)
        {
            sections[index].error = "This vrcd-server is too old to serve " ~
                "user content (needs protocol v2)";
            ++sections[index].revision;
            return true;
        }
        return false;
    }

    /// The message that fetches one section, from `offset` for the paged ones.
    JSONValue sectionRequest(string section, int offset)
    {
        switch (section)
        {
        case "prints":
            return JSONValue([ "type": JSONValue("get_prints") ]);

        case "inventory":
            return JSONValue([ "type": JSONValue("get_inventory") ]);

        default:
            return JSONValue([
                "type":   JSONValue("get_files"),
                "tag":    JSONValue(section),
                "n":      JSONValue(CONTENT_PAGE),
                "offset": JSONValue(offset),
            ]);
        }
    }

    /// The message that fetches what VRChat handed out for one section:
    /// inventory entries of that type minus the ones this account uploaded,
    /// which the files listing already carries.
    JSONValue exclusiveRequest(string section)
    {
        return JSONValue([
            "type":      JSONValue("get_inventory"),
            "types":     JSONValue(section),
            "not_flags": JSONValue("ugc"),
        ]);
    }

    /// Give up on a section that could not be asked for.
    void failSection(ptrdiff_t index, string error)
    {
        synchronized (stateMutex)
        {
            sections[index].loading = false;
            sections[index].error = error;
            if (sections[index].exclusiveLoading)
            {
                sections[index].exclusiveLoading = false;
                sections[index].exclusiveError = error;
            }
            ++sections[index].revision;
        }
        notifyChange();
    }

    /// Answer an action here, when nothing carried it. As with a join: the
    /// button that was pressed gets an answer rather than waiting on a result
    /// that no one is going to send.
    void failAction(string action, string id)
    {
        ContentActionResult result;
        result.attempted = true;
        result.action = action;
        result.id = id;
        result.error = "Not connected to vrcd-server";

        synchronized (stateMutex)
            lastContentAction = result;
        notifyChange();

        logWarning("Content %s for %s dropped: no link to vrcd-server", action,
            id.length > 0 ? id : "(none)");
    }

    /// Whether the link cannot serve the moderation lists right now, filling
    /// in the reason as it says so. Caller holds the state lock.
    bool moderationsUnavailable()
    {
        if (linkStatus.connected == false)
        {
            moderationList.error = "Not connected to vrcd-server";
            return true;
        }

        if (linkStatus.serverVersion < PROTOCOL_MODERATION)
        {
            moderationList.error = "This vrcd-server is too old to list mutes " ~
                "and blocks (needs protocol v3)";
            return true;
        }
        return false;
    }

    /// Whether the link cannot serve the group list right now, filling in the
    /// reason. Caller holds the state lock.
    bool groupsUnavailable()
    {
        if (linkStatus.connected == false)
        {
            groupList.error = "Not connected to vrcd-server";
            return true;
        }

        if (linkStatus.serverVersion < PROTOCOL_GROUPS)
        {
            groupList.error = "This vrcd-server is too old for groups (needs protocol v18)";
            return true;
        }
        return false;
    }

    /// Give up on a listing that could not be asked for.
    void failModerations(string error)
    {
        synchronized (stateMutex)
        {
            moderationList.loading = false;
            moderationList.error = error;
        }
        notifyChange();
    }

    /// Answer a moderation here, when nothing carried it. As with a content
    /// action: the button that was pressed gets an answer rather than waiting
    /// on a result no one is going to send.
    void failModeration(string action, string userId, string error)
    {
        ModerationActionResult result;
        result.attempted = true;
        result.action = action;
        result.userId = userId;
        result.displayName = displayNameFor(userId);
        result.error = error;

        synchronized (stateMutex)
            lastModeration = result;
        notifyChange();

        logWarning("Moderation %s for %s dropped: %s", action, userId, error);
    }

    /// Best-known name for a user: the roster first, then the moderation
    /// lists, which is where someone who is not a friend is named.
    string displayNameFor(string userId)
    {
        synchronized (stateMutex)
        {
            string name = displayNameOf(userId);
            if (name.length > 0)
                return name;

            foreach (ref ModeratedUser entry; moderationList.muted)
            {
                if (entry.userId == userId)
                    return entry.displayName;
            }

            foreach (ref ModeratedUser entry; moderationList.blocked)
            {
                if (entry.userId == userId)
                    return entry.displayName;
            }
        }
        return null;
    }

    /// vrcd-server's image cache when it shares this host, else null. Set
    /// once before the link starts and only read after, so it needs no lock.
    string imageCacheDir;

    /// Fire the change callback. Never called with the state lock held: the
    /// callback rebuilds a snapshot, which takes that same lock.
    void notifyChange()
    {
        if (onChange)
            onChange();
    }

    /// Write one `auth_response` and take the prompt down once it is away.
    ///
    /// The prompt is cleared here rather than on a reply, because there is no
    /// reply: the server either signs in or asks again. Every browser is
    /// looking at the same prompt, so the one that got answered has to close
    /// on all of them, and a wrong answer comes back as a fresh auth_request.
    bool answerAuth(JSONValue message)
    {
        if (sendMessage(message) == false)
        {
            logWarning("Sign-in answer dropped: no link to vrcd-server");
            return false;
        }

        synchronized (stateMutex)
            pendingAuth = AuthPrompt.init;
        notifyChange();
        return true;
    }

    void runLoop()
    {
        Duration backoff = RECONNECT_BASE;
        while (true)
        {
            if (connectAndAuth())
            {
                backoff = RECONNECT_BASE;
                receiveLoop();
            }

            closeSocket();
            synchronized (stateMutex)
            {
                linkStatus.connected = false;
                linkStatus.vrchatConnected = false;
                // An answer has nowhere to go now, and the server replays a
                // still-pending prompt after the next auth_ok. Leaving the
                // modal up would collect a password for a socket that is gone.
                pendingAuth = AuthPrompt.init;

                // Same for a status change: the set_status_result it is waiting
                // on died with the socket, and a picker stuck on "saving" is
                // worse than one that can be pressed again.
                if (lastStatus.pending)
                {
                    lastStatus.pending = false;
                    lastStatus.error = "Not connected to vrcd-server";
                    lastStatus.answered = ++answerCount;
                }
                requests = null;

                // And a profile edit, for the same reason: an editor stuck on
                // "saving" cannot even be pressed again.
                if (lastProfile.pending)
                {
                    lastProfile.pending = false;
                    lastProfile.error = "Not connected to vrcd-server";
                }
                if (lastNote.pending)
                {
                    lastNote.pending = false;
                    lastNote.error = "Not connected to vrcd-server";
                }

                // A request that was in flight died with the socket. The
                // entries themselves stay: they are worth reading while
                // disconnected, and the reconnect re-fetches them.
                foreach (ref ContentSnapshot snapshot; sections)
                {
                    if (snapshot.loading == false)
                        continue;

                    snapshot.loading = false;
                    snapshot.error = "Not connected to vrcd-server";
                    ++snapshot.revision;
                }

                // Same for the mute and block lists, which the reconnect asks
                // for again.
                if (moderationList.loading)
                {
                    moderationList.loading = false;
                    moderationList.error = "Not connected to vrcd-server";
                }

                if (groupList.loading)
                {
                    groupList.loading = false;
                    groupList.error = "Not connected to vrcd-server";
                }

                // And a rule save, whose answer died with the socket.
                if (promotionList.saving)
                {
                    promotionList.saving = false;
                    promotionList.error = "Not connected to vrcd-server";
                    ++promotionList.answered;
                }
            }

            // On the same terms as the content lists: profiles already fetched
            // stay readable, a request that died with the socket does not.
            profiles.dropUnresolved();
            groupPanes.dropUnresolved();
            groupAnnouncements.dropUnresolved();
            groupAdminPages.dropUnresolved();
            worldPanes.dropUnresolved();
            histories.dropUnresolved();
            notifyChange();

            logInfo("Reconnecting in %d second(s)", backoff.total!"seconds");
            Thread.sleep(backoff);
            backoff = backoff * 2 > RECONNECT_MAX ? RECONNECT_MAX : backoff * 2;
        }
    }

    bool connectAndAuth()
    {
        logInfo("Connecting to %s:%u", host, port);

        // Connect on a local reference and publish it only once it is up, so
        // a send from an HTTP thread never lands on a half-built socket.
        Socket sock = new TcpSocket();
        try sock.connect(new InternetAddress(host, port));
        catch (SocketException ex)
        {
            sock.close();
            setError(ex.msg);
            logError("Failed to connect to %s:%u: %s", host, port, ex.msg);
            return false;
        }

        recvBuffer = null;
        synchronized (sendMutex)
            socket = sock;

        sendMessage(JSONValue([
            "type":  JSONValue("auth"),
            "token": JSONValue(secret),
        ]));

        JSONValue response = readMessage();
        if (response.type != JSONType.object)
        {
            setError("Server closed the connection during authentication");
            logError("Server closed the connection during authentication");
            return false;
        }

        string type = jsonString(response, "type");
        if (type != "auth_ok")
        {
            string message = type == "auth_error"
                ? jsonString(response, "message")
                : "Unexpected auth response: " ~ type;
            setError(message);
            logError("Authentication failed: %s", message);
            return false;
        }

        long serverVersion;
        if (const(JSONValue) *v = "server_version" in response)
            if (v.type == JSONType.integer)
                serverVersion = v.integer;

        synchronized (stateMutex)
        {
            linkStatus.connected = true;
            linkStatus.serverVersion = serverVersion;
            linkStatus.lastError = null;
        }

        logInfo("Authenticated (server protocol v%d)", serverVersion);
        notifyChange();
        return true;
    }

    void receiveLoop()
    {
        // `status` and `self` arrive unprompted after auth_ok, and the server
        // re-broadcasts `friends` whenever it changes, so the roster only needs
        // asking for once.
        sendMessage(JSONValue([ "type": JSONValue("get_friends") ]));

        // The inbox cannot be rebuilt from the event log: the WebSocket only
        // reports changes, so anything that arrived while this process was
        // down has no event to replay. Ask the server for its authoritative
        // inbox; an APIv10 server re-broadcasts it on every change, and the
        // events keep it current against older servers.
        // Not cleared first: the reply replaces it a round trip later, and
        // blanking the inbox in between would blink every browser's list.
        if (status().serverVersion >= PROTOCOL_NOTIFICATIONS)
            sendMessage(JSONValue([ "type": JSONValue("get_notifications") ]));
        else
        {
            // Nothing is going to answer, so do not keep showing a list from
            // a connection that is gone.
            synchronized (stateMutex)
                inbox = null;
            logWarning("Server protocol is too old for the inbox " ~
                "(needs v%d, server is v%d)",
                PROTOCOL_NOTIFICATIONS, status().serverVersion);
        }

        // Player moderations have no WebSocket events of any kind, so this is
        // the only thing that ever fills the mute and block lists. Asked for
        // on connect rather than when the tab opens: a friend's pane draws
        // mute and block as toggles, and a toggle that does not know which way
        // it is pointing is worse than one call per connection.
        if (status().serverVersion >= PROTOCOL_MODERATION)
            requestModerations(true);
        else
        {
            synchronized (stateMutex)
            {
                moderationList = ModerationSnapshot.init;
                moderationsUnavailable();
            }
            notifyChange();

            logWarning("Server protocol is too old for mutes and blocks " ~
                "(needs v%d, server is v%d)",
                PROTOCOL_MODERATION, status().serverVersion);
        }

        // Asked on connect so the TOOLS chip has a count, then kept current by
        // vrcd-server's broadcasts.
        if (status().serverVersion >= PROTOCOL_GROUPS)
            requestGroups(true);
        else
        {
            synchronized (stateMutex)
            {
                groupList = GroupSnapshot.init;
                groupsUnavailable();
            }
            notifyChange();
        }

        // Rules are broadcast on every change, so one ask per connection.
        if (status().serverVersion >= PROTOCOL_PROMOTIONS)
            sendMessage(JSONValue([ "type": JSONValue("get_promotions") ]));
        else
        {
            synchronized (stateMutex)
                promotionList = PromotionsSnapshot.init;
            notifyChange();
        }

        // The database counters. Nothing announces them, so they are asked for
        // here and then again off each keepalive: the counts move as events
        // land, and the ping is the only clock this thread already has.
        sendMessage(JSONValue([ "type": JSONValue("get_stats") ]));

        // Seed the feed with the newest events. `fetch_older` is the right
        // call rather than `catch_up`: catch-up walks forward from an ID and
        // would hand us the *oldest* page of a long backlog, while this page
        // wants the most recent events. A reconnect re-seeds from scratch, so
        // the feed is a live view rather than an archive with gap tracking.
        pendingBacklog = null;
        sendMessage(JSONValue([
            "type":      JSONValue("fetch_older"),
            "before_id": JSONValue(long.max),
            "limit":     JSONValue(FEED_BACKLOG),
        ]));

        // Only sections someone has already looked at: each one costs
        // vrcd-server a VRChat call, and a browser that never opened the tab
        // does not need them spent every reconnect. What was fetched before is
        // refreshed, since it may have changed while the link was down and no
        // event replays that.
        foreach (size_t i, string section; CONTENT_SECTIONS)
        {
            bool loaded;
            synchronized (stateMutex)
                loaded = sections[i].loaded;
            if (loaded)
                requestContent(section, true);
        }

        while (true)
        {
            JSONValue message = readMessage();
            if (message.type != JSONType.object)
            {
                logWarning("Server closed the connection");
                return;
            }

            processMessage(message);
        }
    }

    void processMessage(ref JSONValue message)
    {
        string type = jsonString(message, "type");
        string requestId = jsonString(message, "request_id");
        if (type != "error" && requestId.length > 0)
            synchronized (stateMutex)
                requests.remove(requestId);

        switch (type)
        {
        case "self":
            SelfInfo info;
            info.known             = true;
            info.id                = jsonString(message, "id");
            info.displayName       = jsonString(message, "displayName");
            info.status            = jsonString(message, "status");
            info.statusDescription = jsonString(message, "statusDescription");
            info.bio               = jsonString(message, "bio");
            info.pronouns          = jsonString(message, "pronouns");
            if (const(JSONValue) *v = "bioLinks" in message)
                if (v.type == JSONType.array)
                    foreach (const(JSONValue) link; v.array)
                        if (link.type == JSONType.string)
                            info.bioLinks ~= link.str;
            info.imageFileId = jsonString(message, "imageFileId");
            if (const(JSONValue) *v = "imageVersion" in message)
                if (v.type == JSONType.integer)
                    info.imageVersion = v.integer;
            info.lastLocation  = jsonString(message, "lastLocation");
            info.lastWorldName = jsonString(message, "lastWorldName");

            synchronized (stateMutex)
                selfInfo = info;
            notifyChange();

            logInfo("Self: %s (%s)", info.displayName, info.status);
            break;

        case "friends":
            FriendRoster parsed = parseFriendsMessage(message);
            synchronized (stateMutex)
                friendRoster = parsed;
            notifyChange();

            logInfo("Friends: %d online in %d instance(s), %d elsewhere, %d offline",
                parsed.all.length - parsed.offline.length - parsed.activeElsewhere.length,
                parsed.instances.length, parsed.activeElsewhere.length,
                parsed.offline.length);
            break;

        case "event":
            // Live events maintain the inbox; the backlog below deliberately
            // does not. Replaying old events over the server's snapshot would
            // resurrect notifications that were answered long ago.
            applyInboxEvent(message);
            applyContentRefresh(message);

            if (onFeed)
                onFeed([ toFeedEntry(message) ], false);
            break;

        case "events_reset":
            // History was rewritten under the feed; seed it again, which
            // replaces what every browser holds.
            pendingBacklog = null;
            sendMessage(JSONValue([
                "type":      JSONValue("fetch_older"),
                "before_id": JSONValue(long.max),
                "limit":     JSONValue(FEED_BACKLOG),
            ]));
            break;

        case "event_older":
            // Delivered newest first; held until older_fetched terminates it.
            pendingBacklog ~= toFeedEntry(message);
            break;

        case "older_fetched":
            // Flip to oldest-first so the browser can treat the feed as an
            // ordered log regardless of how it was filled.
            FeedEntry[] backlog;
            backlog.reserve(pendingBacklog.length);
            foreach_reverse (ref FeedEntry entry; pendingBacklog)
                backlog ~= entry;
            pendingBacklog = null;

            if (onFeed)
                onFeed(backlog, true);

            logInfo("Feed seeded with %d event(s)", backlog.length);
            break;

        case "notifications":
            string listError = jsonString(message, "error");
            if (listError.length > 0)
            {
                logWarning("Could not fetch notifications: %s", listError);
                break;
            }

            NotificationInfo[] parsed = parseNotificationsMessage(message);
            synchronized (stateMutex)
            {
                // Since APIv10 this arrives on every server-side inbox
                // change, not just as the answer to get_notifications, and a
                // bare replacement would silently take the fakes with it.
                if (debugFakes)
                    foreach (ref NotificationInfo entry; inbox)
                        if (isDebugNotification(entry.id))
                            parsed ~= entry;
                inbox = parsed;
            }
            notifyChange();

            logInfo("Inbox: %d notification(s)", parsed.length);
            break;

        case "notification_action_result":
            NotifyActionResult result;
            result.attempted = true;
            result.notificationId = jsonString(message, "notification_id");
            result.action = jsonString(message, "action");
            result.error = jsonString(message, "error");
            if (const(JSONValue) *v = "success" in message)
                result.success = v.type == JSONType.true_;

            synchronized (stateMutex)
            {
                result.answered = ++answerCount;
                lastNotifyAction = result;
                // VRChat does send a hide/response event for this, but it
                // arrives whenever it arrives; dropping the row now means the
                // button the user just pressed stops offering itself again.
                if (result.success)
                    removeFromInbox(result.notificationId);
            }
            notifyChange();

            if (result.success)
                logInfo("Notification %s: %s", result.action, result.notificationId);
            else
                logWarning("Notification %s for %s failed: %s",
                    result.action, result.notificationId, result.error);
            break;

        case "moderations":
            applyModerations(message);
            break;

        case "promotions":
            applyPromotions(message);
            break;

        case "moderate_result":
            applyModerationResult(message, jsonString(message, "action"));
            break;

        case "unfriend_result":
            applyModerationResult(message, "unfriend");
            break;

        case "friend_request_result":
            // vrcd-server dropped its copy of the profile, whose
            // `friendRequestStatus` is what the page draws the button from.
            profiles.forget(jsonString(message, "user_id"));
            applyModerationResult(message,
                jsonString(message, "action") == "cancel"
                    ? "cancel_friend_request" : "friend_request");
            break;

        case "inventory":
            // Three of the page's sections are listings of this one endpoint,
            // and the echoed filter is what says which: the inventory asks
            // unfiltered, the exclusive groups by type.
            string types = jsonString(message, "types");
            if (hasExclusives(types))
                applyExclusive(types, message);
            else
                applySection("inventory", message, "items", 0);
            break;

        case "prints":
            applySection("prints", message, "prints", 0);
            break;

        case "files":
            // The reply echoes the offset it was asked for, which is what
            // tells a "load more" page apart from a fresh listing: the first
            // replaces, the rest append.
            long offset;
            if (const(JSONValue) *v = "offset" in message)
                if (v.type == JSONType.integer)
                    offset = v.integer;
            applySection(jsonString(message, "tag"), message, "files", offset);
            break;

        case "inventory_action_result":
            applyActionResult(message, jsonString(message, "action"),
                jsonString(message, "inventory_id"), "inventory");
            break;

        case "delete_file_result":
            // The file's own section is not in the reply, so every files
            // section is refreshed. It is one listing each, only for sections
            // someone has actually opened, and only on a delete.
            applyActionResult(message, "delete_file",
                jsonString(message, "file_id"), null);
            break;

        case "delete_print_result":
            applyActionResult(message, "delete_print",
                jsonString(message, "print_id"), "prints");
            break;

        case "set_user_icon_result":
            // Nothing in a section changed, so nothing is re-listed: the icon
            // lives on the user, not in the files list.
            applyActionResult(message, "set_icon",
                jsonString(message, "file_id"), "");
            break;

        case "upload_image_result":
            applyActionResult(message, "upload_image",
                jsonString(message, "tag"), jsonString(message, "tag"));
            break;

        case "upload_print_result":
            applyActionResult(message, "upload_print", "print", "prints");
            break;

        case "image":
            applyImage(message);
            break;

        case "user":
            applyUser(message);
            break;

        case "groups":
            applyGroups(message);
            break;

        case "group":
            applyGroup(message);
            break;

        case "world":
            applyWorld(message);
            break;

        case "user_history":
            applyHistory(message);
            break;

        case "group_announcement":
            applyAnnouncement(message);
            break;

        case "group_action_result":
            applyGroupActionResult(message);
            break;

        case "group_admin":
            applyGroupAdminPage(message);
            break;

        case "group_admin_result":
            applyGroupAdminResult(message);
            break;

        case "badge_image":
            applyBadgeImage(message);
            break;

        case "join_instance_result":
            JoinResult result;
            result.attempted = true;
            result.location = jsonString(message, "location");
            result.error = jsonString(message, "error");
            if (const(JSONValue) *v = "success" in message)
                result.success = v.type == JSONType.true_;

            synchronized (stateMutex)
            {
                result.answered = ++answerCount;
                lastJoin = result;
            }
            notifyChange();

            if (result.success)
                logInfo("Self-invite sent for %s", result.location);
            else
                logWarning("Self-invite for %s failed: %s", result.location, result.error);
            break;

        case "set_status_result":
            string statusError = jsonString(message, "error");
            bool statusOK;
            if (const(JSONValue) *v = "success" in message)
                statusOK = v.type == JSONType.true_;

            // The reply says only how it went, so what was asked for stays as
            // requestStatus left it: the page names it in the failure. A
            // success has already arrived as a `self` of its own, which is what
            // moves the picker.
            synchronized (stateMutex)
            {
                lastStatus.attempted = true;
                lastStatus.pending = false;
                lastStatus.success = statusOK;
                lastStatus.error = statusError;
                lastStatus.answered = ++answerCount;
            }
            notifyChange();

            if (statusOK)
                logInfo("Status updated");
            else
                logWarning("Status update failed: %s", statusError);
            break;

        case "set_profile_result":
            string profileError = jsonString(message, "error");
            bool profileOK;
            if (const(JSONValue) *v = "success" in message)
                profileOK = v.type == JSONType.true_;

            string editedId;
            synchronized (stateMutex)
            {
                lastProfile.attempted = true;
                lastProfile.pending = false;
                lastProfile.success = profileOK;
                lastProfile.error = profileError;
                editedId = selfInfo.id;
            }

            // The cached profile now describes the profile as it was. Only some
            // of what was written comes back in the `self` snapshot -- languages
            // are not in it at all, and a field that was cleared is empty there,
            // which is exactly the case the merge lets the older record win. So
            // the copy held here goes, and the page's next look re-fetches it.
            if (profileOK && editedId.length > 0)
                profiles.forget(editedId);
            notifyChange();

            if (profileOK)
                logInfo("Profile updated");
            else
                logWarning("Profile update failed: %s", profileError);
            break;

        case "set_note_result":
            string noteError = jsonString(message, "error");
            bool noteOK;
            if (const(JSONValue) *v = "success" in message)
                noteOK = v.type == JSONType.true_;

            synchronized (stateMutex)
            {
                lastNote.attempted = true;
                lastNote.pending = false;
                lastNote.success = noteOK;
                lastNote.error = noteError;
                lastNote.userId = jsonString(message, "user_id");
            }
            notifyChange();

            if (noteOK)
                logInfo("Note saved");
            else
                logWarning("Note edit failed: %s", noteError);
            break;

        case "user_note":
            string notedId = jsonString(message, "user_id");
            if (notedId.length == 0)
                break;
            string note = jsonString(message, "note");
            profiles.setNote(notedId, note);
            synchronized (stateMutex)
            {
                ++lastNoteChange.revision;
                lastNoteChange.userId = notedId;
                lastNoteChange.note = note;
            }
            notifyChange();
            break;

        case "auth_request":
            // The server cannot reach VRChat without this, so it goes into the
            // snapshot and the page puts a modal over everything. A server
            // connecting mid-prompt replays it after auth_ok, so a browser
            // that arrives late still sees it.
            AuthPrompt asked;
            asked.active = true;
            asked.kind   = jsonString(message, "kind");
            asked.method = jsonString(message, "method");
            asked.error  = jsonString(message, "error");

            synchronized (stateMutex)
                pendingAuth = asked;
            notifyChange();

            logInfo("vrcd-server is asking for %s", asked.kind == "credentials"
                ? "VRChat credentials"
                : "a 2FA code (" ~ asked.method ~ ")");
            break;

        case "auth_cancelled":
            // vrcd-server gave up waiting and restarts its login, so a fresh
            // auth_request follows. The modal comes down in the meantime: it
            // would otherwise collect a code for a prompt nobody is on.
            synchronized (stateMutex)
                pendingAuth = AuthPrompt.init;
            notifyChange();

            logWarning("vrcd-server's sign-in prompt timed out; it is asking again");
            break;

        case "status":
            bool vrchatConnected;
            if (const(JSONValue) *v = "vrchat_connected" in message)
                vrchatConnected = v.type == JSONType.true_;

            synchronized (stateMutex)
                linkStatus.vrchatConnected = vrchatConnected;
            notifyChange();

            logInfo("VRChat WebSocket %s", vrchatConnected ? "connected" : "disconnected");
            break;

        case "stats":
            StoreStats counted;
            counted.known = true;
            if (const(JSONValue) *v = "event_count" in message)
                if (v.type == JSONType.integer)
                    counted.eventCount = v.integer;
            if (const(JSONValue) *v = "world_cache_count" in message)
                if (v.type == JSONType.integer)
                    counted.worldCacheCount = v.integer;
            if (const(JSONValue) *v = "avatar_cache_count" in message)
                if (v.type == JSONType.integer)
                    counted.avatarCacheCount = v.integer;
            if (const(JSONValue) *v = "db_size_bytes" in message)
                if (v.type == JSONType.integer)
                    counted.dbSizeBytes = v.integer;

            bool moved;
            synchronized (stateMutex)
            {
                moved = storeStats != counted;
                storeStats = counted;
            }
            // Only when a number actually changed: this arrives every keepalive,
            // and a snapshot to every browser twice a minute for an unchanged
            // count would redraw the page for nothing.
            if (moved)
                notifyChange();

            logTrace("Stats: %d events, %d worlds, %d avatars, %d bytes",
                counted.eventCount, counted.worldCacheCount,
                counted.avatarCacheCount, counted.dbSizeBytes);
            break;

        case "ping":
            sendMessage(JSONValue([ "type": JSONValue("pong") ]));
            sendMessage(JSONValue([ "type": JSONValue("get_stats") ]));
            break;

        case "error":
            string refusal = jsonString(message, "message");
            logWarning("Server error: %s", refusal);
            // An older server does not say which request failed. Only a status
            // change can be guessed at, since one is pending at a time.
            synchronized (stateMutex)
                if (linkStatus.serverVersion < PROTOCOL_REQUEST_IDS && lastStatus.pending)
                    requestId = statusRequestId;
            fail(requestId, refusal.length > 0 ? refusal : "Refused by vrcd-server");
            break;

        default:
            // Events, friend snapshots, and the rest of the API are not used
            // by this prototype.
            logTrace("Ignoring message type: %s", type);
            break;
        }
    }

    /// Remember `request` until it is answered. Returns the ID to send it with.
    string track(Request request)
    {
        synchronized (stateMutex)
        {
            string id = "req-" ~ (++requestCount).to!string;
            requests[id] = request;
            return id;
        }
    }

    /// Report request `requestId` as failed with `error`, where its result
    /// would have landed. Does nothing for one that is not tracked.
    void fail(string requestId, string error)
    {
        synchronized (stateMutex)
        {
            Request* found = requestId in requests;
            if (found is null)
                return;
            Request request = *found;
            requests.remove(requestId);

            final switch (request.kind)
            {
            case RequestKind.join:
                lastJoin = JoinResult(true, request.target, false, error, ++answerCount);
                break;
            case RequestKind.notification:
                lastNotifyAction = NotifyActionResult(true, request.target, request.action,
                    false, error, ++answerCount);
                break;
            case RequestKind.status:
                // A newer change has its own answer coming.
                if (requestId != statusRequestId)
                    return;
                lastStatus.pending = false;
                lastStatus.success = false;
                lastStatus.error = error;
                lastStatus.answered = ++answerCount;
                break;
            }
            logWarning("Request failed (%s %s): %s", request.kind, request.target, error);
        }
        notifyChange();
    }

    /// Fold one live event into the inbox. Most events are not notification
    /// events and fall straight back out.
    void applyInboxEvent(ref JSONValue message)
    {
        string eventType = jsonString(message, "event_type");

        NotificationInfo added = void;
        string[] removedIds;
        NotificationChange change = applyNotificationEvent(eventType, message,
            null, jsonString(message, "received_at"), added, removedIds);
        if (change == NotificationChange.none)
            return;

        if (change == NotificationChange.removed)
        {
            synchronized (stateMutex)
                foreach (string id; removedIds)
                    removeFromInbox(id);
            notifyChange();
            return;
        }

        // An edit to something already on the page. Nothing is added for one:
        // an update for a row this front-end never saw is an update to a
        // notification the user already answered.
        if (change == NotificationChange.updated)
        {
            synchronized (stateMutex)
                foreach (ref NotificationInfo entry; inbox)
                {
                    if (entry.id != added.id)
                        continue;
                    mergeNotificationUpdate(entry, added);
                    break;
                }
            notifyChange();
            return;
        }

        // A new announcement replaces the one held for its group.
        if (added.notificationType == "group.announcement")
            groupAnnouncements.forget(added.senderUserId);

        synchronized (stateMutex)
        {
            // VRChat stopped sending sender names, so fall back to the
            // roster: a friend request is nearly always from someone already
            // in it, and a bare usr_ ID reads as nothing.
            if (added.senderName.length == 0 && added.senderUserId.length > 0)
                added.senderName = displayNameOf(added.senderUserId);

            // Repeats happen (a reconnect on VRChat's side re-emits), and the
            // same notification twice would draw two rows with the same
            // buttons.
            foreach (ref NotificationInfo entry; inbox)
            {
                if (entry.id == added.id)
                    return;
            }
            inbox ~= added; // Appends: see the `inbox` field comment.
        }
        notifyChange();

        logInfo("Notification: %s from %s", added.notificationType, added.senderName);
    }

    /// Fold the mute and block lists in.
    ///
    /// A failure is reported inside the message rather than as an `error`, so
    /// this is also where a refresh that did not work resolves. The lists that
    /// are on screen survive it: they are still the last thing VRChat said.
    void applyModerations(ref JSONValue message)
    {
        static ModeratedUser[] parseList(ref JSONValue message, string key)
        {
            ModeratedUser[] users;
            if (const(JSONValue) *v = key in message)
            {
                if (v.type != JSONType.array)
                    return users;

                users.reserve(v.array.length);
                foreach (const(JSONValue) entry; v.array)
                {
                    if (entry.type != JSONType.object)
                        continue;

                    ModeratedUser user;
                    user.userId = jsonString(entry, "user_id");
                    user.displayName = jsonString(entry, "display_name");
                    if (user.userId.length > 0)
                        users ~= user;
                }
            }
            return users;
        }

        string error = jsonString(message, "error");
        ModeratedUser[] muted = parseList(message, "muted");
        ModeratedUser[] blocked = parseList(message, "blocked");

        synchronized (stateMutex)
        {
            moderationList.loading = false;
            if (error.length > 0)
                moderationList.error = error;
            else
            {
                moderationList.error = null;
                moderationList.loaded = true;
                moderationList.muted = muted;
                moderationList.blocked = blocked;
            }
        }
        notifyChange();

        if (error.length > 0)
            logWarning("Could not fetch moderations: %s", error);
        else
            logInfo("Moderations: %d muted, %d blocked", muted.length, blocked.length);
    }

    /// Fold a `promotions` message in: a broadcast, or the refusal of our own save.
    void applyPromotions(ref JSONValue message)
    {
        PromotionRule[] rules = parsePromotionsMessage(message);
        string error = jsonString(message, "error");
        string requestId = jsonString(message, "request_id");

        synchronized (stateMutex)
        {
            promotionList.loaded = true;
            promotionList.rules = rules;
            // An older server sends no ID, so any answer during a save counts as ours.
            bool ours = promotionList.saving
                && (linkStatus.serverVersion < PROTOCOL_PROMOTION_IDS
                    || requestId == promotionRequestId);
            if (ours || error.length > 0)
            {
                promotionList.saving = false;
                promotionList.error = error;
                ++promotionList.answered;
            }
        }
        notifyChange();

        if (error.length > 0)
            logWarning("Promotion rules refused: %s", error);
        else
            logInfo("Promotion rules: %d", rules.length);
    }

    /// Fold one moderation reply into the last-moderation slot.
    ///
    /// Nothing is re-listed here: vrcd-server broadcasts fresh `moderations`
    /// and `friends` snapshots of its own after a successful call, which reach
    /// every browser rather than only the one that pressed the button.
    void applyModerationResult(ref JSONValue message, string action)
    {
        ModerationActionResult result;
        result.attempted = true;
        result.action = action;
        result.userId = jsonString(message, "user_id");
        result.displayName = jsonString(message, "display_name");
        result.error = jsonString(message, "error");
        if (const(JSONValue) *v = "success" in message)
            result.success = v.type == JSONType.true_;

        if (result.displayName.length == 0)
            result.displayName = displayNameFor(result.userId);

        synchronized (stateMutex)
            lastModeration = result;
        notifyChange();

        if (result.success)
            logInfo("Moderation %s done: %s", action, result.userId);
        else
            logWarning("Moderation %s for %s failed: %s", action, result.userId,
                result.error);
    }

    /// Fold one listing reply into its section.
    ///
    /// Params:
    ///   section = Section the reply belongs to.
    ///   message = The reply itself.
    ///   arrayKey = Where the entries are: "items", "files", or "prints".
    ///   offset = Offset the page was asked for. Past zero this appends,
    ///            which is what a "load more" does.
    void applySection(string section, ref JSONValue message, string arrayKey,
        long offset)
    {
        ptrdiff_t index = contentSectionIndex(section);
        if (index < 0)
        {
            logWarning("Listing reply for an unknown section: %s", section);
            return;
        }

        string error = jsonString(message, "error");
        long totalCount;
        if (const(JSONValue) *v = "total_count" in message)
            if (v.type == JSONType.integer)
                totalCount = v.integer;

        JSONValue[] entries;
        if (JSONValue *v = arrayKey in message)
            if (v.type == JSONType.array)
                entries = v.array;

        synchronized (stateMutex)
        {
            sections[index].loading = false;

            // A failed refresh keeps the list that is on screen: it is still
            // the last thing VRChat told us, and blanking it turns a hiccup
            // into an empty section.
            if (error.length > 0)
                sections[index].error = error;
            else
            {
                sections[index].error = null;
                sections[index].loaded = true;
                sections[index].totalCount = totalCount;
                // Only the files sections page; a full page means there may be
                // another behind it.
                sections[index].more = isFilesSection(section) &&
                    entries.length >= CONTENT_PAGE;

                if (offset > 0)
                    sections[index].items ~= entries;
                else
                    sections[index].items = entries;
            }
            ++sections[index].revision;
        }
        notifyChange();

        if (error.length > 0)
            logWarning("Could not fetch %s: %s", section, error);
        else
            logInfo("%s: %d entries", section, entries.length);
    }

    /// Fold an exclusive listing into its section's second group. Kept apart
    /// from `applySection` because it shares a section with the files listing:
    /// neither reply may clear the other's list, its error, or the paging the
    /// files half is doing.
    void applyExclusive(string section, ref JSONValue message)
    {
        ptrdiff_t index = contentSectionIndex(section);
        string error = jsonString(message, "error");

        JSONValue[] entries;
        if (JSONValue *v = "items" in message)
            if (v.type == JSONType.array)
                entries = v.array;

        synchronized (stateMutex)
        {
            sections[index].exclusiveLoading = false;
            // A failed refresh keeps what is on screen, same as a section's.
            if (error.length > 0)
                sections[index].exclusiveError = error;
            else
            {
                sections[index].exclusiveError = null;
                sections[index].exclusive = entries;
            }
            ++sections[index].revision;
        }
        notifyChange();

        if (error.length > 0)
            logWarning("Could not fetch exclusive %s: %s", section, error);
        else
            logInfo("Exclusive %s: %d entries", section, entries.length);
    }

    /// Fold one action reply into the last-action slot, then re-list whatever
    /// it changed: VRChat's own view has moved and nothing else says how.
    ///
    /// Params:
    ///   message = The reply.
    ///   action = What was asked for, for the page's toast.
    ///   id = What it was aimed at.
    ///   refreshSection = Section to re-list on success. Empty refreshes
    ///                    nothing; null refreshes every files section, for a
    ///                    reply that does not say which one it changed.
    void applyActionResult(ref JSONValue message, string action, string id,
        string refreshSection)
    {
        ContentActionResult result;
        result.attempted = true;
        result.action = action;
        result.id = id;
        result.error = jsonString(message, "error");
        if (const(JSONValue) *v = "success" in message)
            result.success = v.type == JSONType.true_;

        synchronized (stateMutex)
            lastContentAction = result;
        notifyChange();

        string what = id.length > 0 ? id : "(none)";
        if (result.success == false)
        {
            logWarning("Content %s for %s failed: %s", action, what, result.error);
            return;
        }

        logInfo("Content %s done: %s", action, what);

        if (refreshSection is null)
            refreshFilesSections();
        else if (refreshSection.length > 0)
            requestContent(refreshSection, true);
    }

    /// Re-list every files section that has been looked at, for a reply that
    /// does not name the section it changed.
    void refreshFilesSections()
    {
        foreach (size_t i, string section; CONTENT_SECTIONS)
        {
            if (isFilesSection(section) == false)
                continue;

            bool loaded;
            synchronized (stateMutex)
                loaded = sections[i].loaded;
            if (loaded)
                requestContent(section, true);
        }
    }

    /// Refresh a section when VRChat says it changed somewhere else: an
    /// in-game upload, a drop, another device. Only when the section has been
    /// fetched at least once, since nothing is waiting on the others.
    void applyContentRefresh(ref JSONValue message)
    {
        if (jsonString(message, "event_type") != "content-refresh")
            return;

        const(JSONValue) *content = "content" in message;
        if (content is null || content.type != JSONType.object)
            return;

        string section = sectionForContentType(jsonString(*content, "contentType"),
            jsonString(*content, "itemType"));
        if (section.length == 0)
            return;

        bool loaded;
        synchronized (stateMutex)
            loaded = sections[contentSectionIndex(section)].loaded;
        if (loaded == false)
            return;

        logInfo("%s changed elsewhere, refreshing", section);
        requestContent(section, true);
    }

    /// File one proxied image away. No state change is published: the browser
    /// is already coming back for it, and a broadcast per thumbnail would put
    /// a whole grid's worth of snapshots on every socket.
    /// Take in one `user` reply. A failure is stored as one: the page has a
    /// pane open waiting on this, and it needs to be told there is nothing
    /// coming rather than retrying until it gives up.
    void applyUser(ref JSONValue message)
    {
        string userId = jsonString(message, "user_id");
        if (userId.length == 0)
            return;

        bool success;
        if (const(JSONValue) *v = "success" in message)
            success = v.type == JSONType.true_;

        const(JSONValue) *user = "user" in message;
        if (success == false || user is null || user.type != JSONType.object)
        {
            string error = jsonString(message, "error");
            profiles.storeFailure(userId, error.length > 0 ? error : "Profile unavailable");
            logDebug("Profile for %s failed: %s", userId, error);
            return;
        }

        // Stored as it arrived: the page is the only thing that reads it, and
        // re-parsing on the way out would only be to build the same bytes.
        profiles.store(userId, user.toString());
        logDebug("Profile for %s cached", userId);
    }

    /// Fold a `groups` message in: a reply, a broadcast, or a failed refresh.
    /// A failure keeps the list on screen.
    void applyGroups(ref JSONValue message)
    {
        string error = jsonString(message, "error");
        JSONValue list = JSONValue.emptyArray;
        if (const(JSONValue) *v = "groups" in message)
            if (v.type == JSONType.array)
                list = *v;

        synchronized (stateMutex)
        {
            groupList.loading = false;
            if (error.length > 0)
                groupList.error = error;
            else
            {
                groupList.error = null;
                groupList.loaded = true;
                groupList.groups = list;
            }
        }
        notifyChange();

        if (error.length > 0)
            logWarning("Could not fetch groups: %s", error);
        else
            logInfo("Groups: %d", list.array.length);
    }

    /// Take in one `world` reply into the world cache.
    void applyWorld(ref JSONValue message)
    {
        string worldId = jsonString(message, "world_id");
        if (worldId.length == 0)
            return;

        bool success;
        if (const(JSONValue) *v = "success" in message)
            success = v.type == JSONType.true_;

        const(JSONValue) *world = "world" in message;
        if (success == false || world is null || world.type != JSONType.object)
        {
            string error = jsonString(message, "error");
            worldPanes.storeFailure(worldId, error.length > 0 ? error : "World unavailable");
            logDebug("World %s failed: %s", worldId, error);
            return;
        }

        worldPanes.store(worldId, world.toString());
    }

    /// Take in one `user_history` reply into the history cache.
    void applyHistory(ref JSONValue message)
    {
        string userId = jsonString(message, "user_id");
        if (userId.length == 0)
            return;

        bool success;
        if (const(JSONValue) *v = "success" in message)
            success = v.type == JSONType.true_;

        const(JSONValue) *history = "history" in message;
        if (success == false || history is null || history.type != JSONType.object)
        {
            string error = jsonString(message, "error");
            histories.storeFailure(userId, error.length > 0 ? error : "History unavailable");
            logDebug("History for %s failed: %s", userId, error);
            return;
        }

        histories.store(userId, history.toString());
    }

    /// Take in one `group` reply into the pane cache.
    void applyGroup(ref JSONValue message)
    {
        string groupId = jsonString(message, "group_id");
        if (groupId.length == 0)
            return;

        bool success;
        if (const(JSONValue) *v = "success" in message)
            success = v.type == JSONType.true_;

        const(JSONValue) *group = "group" in message;
        if (success == false || group is null || group.type != JSONType.object)
        {
            string error = jsonString(message, "error");
            groupPanes.storeFailure(groupId, error.length > 0 ? error : "Group unavailable");
            logDebug("Group %s failed: %s", groupId, error);
            return;
        }

        groupPanes.store(groupId, group.toString());
    }

    /// Take in one `group_announcement` reply. The JSON kept is the
    /// announcement itself, `{}` when the group has none.
    void applyAnnouncement(ref JSONValue message)
    {
        string groupId = jsonString(message, "group_id");
        if (groupId.length == 0)
            return;

        bool success;
        if (const(JSONValue) *v = "success" in message)
            success = v.type == JSONType.true_;

        const(JSONValue) *announcement = "announcement" in message;
        if (success == false || announcement is null || announcement.type != JSONType.object)
        {
            string error = jsonString(message, "error");
            groupAnnouncements.storeFailure(groupId,
                error.length > 0 ? error : "Announcement unavailable");
            logDebug("Announcement for %s failed: %s", groupId, error);
            return;
        }

        groupAnnouncements.store(groupId, announcement.toString());
    }

    /// Fold a `group_action_result` in. A success drops the cached pane,
    /// since membership fields in it just went stale.
    void applyGroupActionResult(ref JSONValue message)
    {
        GroupActionResult result;
        result.attempted = true;
        result.action = jsonString(message, "action");
        result.groupId = jsonString(message, "group_id");
        result.name = jsonString(message, "name");
        result.value = jsonString(message, "value");
        result.membershipStatus = jsonString(message, "membership_status");
        result.error = jsonString(message, "error");
        if (const(JSONValue) *v = "success" in message)
            result.success = v.type == JSONType.true_;

        if (result.success && result.groupId.length > 0)
            groupPanes.forget(result.groupId);

        synchronized (stateMutex)
        {
            result.serial = lastGroupAction.serial + 1;
            lastGroupAction = result;
        }
        notifyChange();

        if (result.success)
            logInfo("Group %s done: %s", result.action, result.groupId);
        else
            logWarning("Group %s for %s failed: %s", result.action, result.groupId,
                result.error);
    }

    /// Take in one `group_admin` reply. The JSON kept is `{entries, more}`.
    void applyGroupAdminPage(ref JSONValue message)
    {
        string groupId = jsonString(message, "group_id");
        if (groupId.length == 0)
            return;
        long offset;
        if (const(JSONValue) *v = "offset" in message)
            if (v.type == JSONType.integer)
                offset = v.integer;
        string key = adminPageKey(groupId, jsonString(message, "list"), offset,
            jsonString(message, "query"));

        bool success;
        if (const(JSONValue) *v = "success" in message)
            success = v.type == JSONType.true_;

        JSONValue *entries = "entries" in message;
        if (success == false || entries is null || entries.type != JSONType.array)
        {
            string error = jsonString(message, "error");
            groupAdminPages.storeFailure(key, error.length > 0 ? error : "List unavailable");
            logDebug("Group list %s failed: %s", key, error);
            return;
        }

        bool more;
        if (const(JSONValue) *v = "more" in message)
            more = v.type == JSONType.true_;
        groupAdminPages.store(key, JSONValue([
            "entries": *entries,
            "more":    JSONValue(more),
        ]).toString());
    }

    /// Fold a `group_admin_result` in. A success drops every held list page
    /// of the group and its pane, the member count included.
    void applyGroupAdminResult(ref JSONValue message)
    {
        GroupAdminResult result;
        result.attempted = true;
        result.action = jsonString(message, "action");
        result.groupId = jsonString(message, "group_id");
        result.userId = jsonString(message, "user_id");
        result.roleId = jsonString(message, "role_id");
        result.name = jsonString(message, "name");
        result.error = jsonString(message, "error");
        if (const(JSONValue) *v = "success" in message)
            result.success = v.type == JSONType.true_;

        if (result.success && result.groupId.length > 0)
        {
            groupAdminPages.forgetPrefix(result.groupId ~ "/");
            groupPanes.forget(result.groupId);
        }

        synchronized (stateMutex)
        {
            result.serial = lastGroupAdmin.serial + 1;
            lastGroupAdmin = result;
        }
        notifyChange();

        if (result.success)
            logInfo("Group admin %s done: %s in %s", result.action, result.userId,
                result.groupId);
        else
            logWarning("Group admin %s for %s failed: %s", result.action, result.groupId,
                result.error);
    }

    /// Take in one `badge_image` reply, into the same cache as everything else
    /// with a picture in it, under the URL that was asked for.
    void applyBadgeImage(ref JSONValue message)
    {
        string url = jsonString(message, "url");
        if (url.length == 0)
            return;

        string cacheKey = "badge:" ~ url;

        bool success;
        if (const(JSONValue) *v = "success" in message)
            success = v.type == JSONType.true_;

        if (success == false)
        {
            string error = jsonString(message, "error");
            images.storeFailure(cacheKey,
                error.length > 0 ? error : "Badge image unavailable");
            logDebug("Badge image %s failed: %s", url, error);
            return;
        }

        string encoded = jsonString(message, "data_base64");
        ubyte[] data;
        try data = Base64.decode(encoded);
        catch (Exception ex)
        {
            images.storeFailure(cacheKey, "Malformed image data");
            logWarning("Badge image %s came back malformed: %s", url, ex.msg);
            return;
        }

        string mimeType = jsonString(message, "mime_type");
        images.store(cacheKey, data,
            mimeType.length > 0 ? mimeType : "application/octet-stream");
        logTrace("Badge image %s cached (%u bytes)", url, data.length);
    }

    void applyImage(ref JSONValue message)
    {
        string fileId = jsonString(message, "file_id");
        long fileVersion = 1;
        int size;
        if (const(JSONValue) *v = "version" in message)
            if (v.type == JSONType.integer)
                fileVersion = v.integer;
        if (const(JSONValue) *v = "size" in message)
            if (v.type == JSONType.integer)
                size = cast(int)v.integer;

        string cacheKey = ImageCache.key(fileId, fileVersion, size);

        bool success;
        if (const(JSONValue) *v = "success" in message)
            success = v.type == JSONType.true_;

        if (success == false)
        {
            string error = jsonString(message, "error");
            images.storeFailure(cacheKey, error.length > 0 ? error : "Image unavailable");
            logDebug("Image %s failed: %s", cacheKey, error);
            return;
        }

        string encoded = jsonString(message, "data_base64");
        ubyte[] data;
        try data = Base64.decode(encoded);
        catch (Exception ex)
        {
            images.storeFailure(cacheKey, "Malformed image data");
            logWarning("Image %s came back malformed: %s", cacheKey, ex.msg);
            return;
        }

        string mimeType = jsonString(message, "mime_type");
        images.store(cacheKey, data, mimeType.length > 0 ? mimeType : "application/octet-stream");
        logTrace("Image %s cached (%u bytes)", cacheKey, data.length);
    }

    /// Drop one notification. Caller holds the state lock.
    void removeFromInbox(string notificationId)
    {
        NotificationInfo[] kept;
        foreach (ref NotificationInfo entry; inbox)
        {
            if (entry.id != notificationId)
                kept ~= entry;
        }
        inbox = kept;
    }

    /// Answer a fake notification, here rather than down the link.
    ///
    /// The outcome is written into the same slot a real answer's
    /// `notification_action_result` lands in, so the page's toast, its button
    /// bookkeeping and the row leaving the list all happen exactly as they
    /// would for a real one. That is the point: the parts being exercised are
    /// the page's, not VRChat's.
    void answerFake(string notificationId, string action)
    {
        NotifyActionResult result;
        result.attempted = true;
        result.notificationId = notificationId;
        result.action = action;
        result.success = true;

        synchronized (stateMutex)
        {
            removeFromInbox(notificationId);
            result.answered = ++answerCount;
            lastNotifyAction = result;
        }
        notifyChange();

        logInfo("Debug: answered fake notification %s with %s",
            notificationId, action);
    }

    /// Roster display name for a user ID, empty when they are not a friend.
    /// Caller holds the state lock.
    string displayNameOf(string userId)
    {
        foreach (ref FriendInfo friend; friendRoster.all)
        {
            if (friend.userId == userId)
                return friend.displayName;
        }
        return null;
    }

    /// Write one JSON-L message. Returns false when nothing went out, which
    /// callers on an HTTP thread have to answer for themselves.
    ///
    /// The socket is read once under sendMutex rather than touched directly:
    /// HTTP threads call this, the network thread replaces the socket on
    /// every reconnect, and between the two there is a window where there is
    /// no socket at all. Reaching for the field each time meant a join
    /// pressed during a reconnect dereferenced null.
    bool sendMessage(JSONValue message)
    {
        string line = message.toString() ~ "\n";

        sendMutex.lock();
        scope(exit) sendMutex.unlock();

        Socket sock = socket;
        if (sock is null)
            return false;

        const(void)[] remaining = cast(const(void)[])line;
        while (remaining.length > 0)
        {
            ptrdiff_t sent = sock.send(remaining);
            if (sent <= 0)
                return false; // Disconnected; the receive loop will notice.
            remaining = remaining[sent .. $];
        }
        return true;
    }

    /// Block until one complete JSON-L message arrives. Returns a null
    /// JSONValue when the connection is gone.
    JSONValue readMessage()
    {
        char[4096] buffer = void;
        while (true)
        {
            ptrdiff_t newline = recvBuffer.indexOf('\n');
            if (newline >= 0)
            {
                string line = recvBuffer[0 .. newline].strip();
                recvBuffer = recvBuffer[newline + 1 .. $];
                if (line.length == 0)
                    continue;

                try return parseJSON(line);
                catch (JSONException ex)
                {
                    logError("Malformed server message: %s", ex.msg);
                    continue;
                }
            }

            ptrdiff_t received = socket.receive(buffer);
            if (received <= 0)
                return JSONValue(null);

            recvBuffer ~= cast(string)buffer[0 .. received];
        }
    }

    void closeSocket()
    {
        // Clear the field under sendMutex so a send already in flight on an
        // HTTP thread finishes on the old socket instead of racing the close.
        Socket sock;
        synchronized (sendMutex)
        {
            sock = socket;
            socket = null;
        }

        if (sock is null)
            return;

        try sock.shutdown(SocketShutdown.BOTH);
        catch (SocketException) {} // Already down.
        sock.close();
    }

    void setError(string message)
    {
        synchronized (stateMutex)
        {
            linkStatus.connected = false;
            linkStatus.vrchatConnected = false;
            linkStatus.lastError = message;
        }
    }
}

/// Reduce an `event` or `event_older` message to what the feed shows.
private FeedEntry toFeedEntry(ref JSONValue message)
{
    FeedEntry entry;
    if (const(JSONValue) *v = "id" in message)
        if (v.type == JSONType.integer)
            entry.id = v.integer;

    entry.eventType = jsonString(message, "event_type");
    entry.receivedAt = jsonString(message, "received_at");

    size_t index = feedEventIndex(entry.eventType);
    entry.label = index == size_t.max ? entry.eventType : feedEventLabels[index];

    extractEventFields(entry.eventType, message, entry.user, entry.detail);
    return entry;
}

/// Section a `content-refresh` event names, or null when it names something
/// this front-end does not show. VRChat's own wording is the section name for
/// four of the six.
///
/// An inventory refresh also names the item's type, and a sticker or emoji
/// landing there is one of the exclusives rather than an inventory entry.
private string sectionForContentType(string contentType, string itemType)
{
    switch (contentType)
    {
    case "gallery", "icon", "sticker", "emoji": return contentType;
    case "print", "prints":                     return "prints";
    case "inventory": return hasExclusives(itemType) ? itemType : "inventory";
    default:                                    return null;
    }
}

/// Read a string field out of a JSON object, or null when absent or not a string.
private string jsonString(ref const(JSONValue) object, string key)
{
    if (const(JSONValue) *v = key in object)
        if (v.type == JSONType.string)
            return v.str;
    return null;
}

// A plain `error` lands on the request it names and nothing else, every time.
unittest
{
    Socket[2] pair = socketPair();
    scope(exit) foreach (Socket s; pair) s.close();

    ServerLink link = new ServerLink("127.0.0.1", 0, null);
    link.socket = pair[0];
    link.linkStatus.connected = true;
    link.linkStatus.serverVersion = PROTOCOL_REQUEST_IDS;

    // ID the last request went out with.
    string sentId()
    {
        char[4096] buf;
        ptrdiff_t n = pair[1].receive(buf);
        return parseJSON(buf[0 .. n])["request_id"].str;
    }
    void refuse(string id)
    {
        JSONValue message = JSONValue([ "type": JSONValue("error"), "message": JSONValue("Rate limited") ]);
        if (id.length > 0)
            message["request_id"] = JSONValue(id);
        link.processMessage(message);
    }

    link.requestStatus("busy", null, false);
    string status = sentId();
    link.requestJoin("wrld_a:1");
    string join = sentId();
    link.requestNotificationAction("not_a", "accept");
    string notification = sentId();

    refuse(null);
    refuse("req-999");
    assert(link.statusResult().pending);

    refuse(join);
    assert(link.joinResult().location == "wrld_a:1");
    assert(link.joinResult().error == "Rate limited");
    assert(link.statusResult().pending);
    assert(link.notifyResult().attempted == false);

    refuse(notification);
    assert(link.notifyResult().notificationId == "not_a");
    assert(link.notifyResult().action == "accept");
    assert(link.notifyResult().success == false);

    refuse(status);
    StatusUpdate first = link.statusResult();
    assert(first.pending == false);
    assert(first.status == "busy");
    assert(first.error == "Rate limited");
    assert(link.requests.length == 0);

    // The same refusal again is a new answer.
    link.requestStatus("busy", null, false);
    refuse(sentId());
    assert(link.statusResult().answered > first.answered);

    // Late refusal of a change since replaced.
    link.requestStatus("busy", null, false);
    string older = sentId();
    link.requestStatus("active", null, false);
    string newer = sentId();
    refuse(older);
    assert(link.statusResult().pending);
    refuse(newer);
    assert(link.statusResult().pending == false);

    // An older server names nothing: the pending status change takes it.
    link.linkStatus.serverVersion = PROTOCOL_REQUEST_IDS - 1;
    link.requestStatus("busy", null, false);
    sentId();
    refuse(null);
    assert(link.statusResult().pending == false);

    // No link to carry it.
    link.socket = null;
    link.requestStatus("busy", null, false);
    assert(link.statusResult().pending == false);
    assert(link.statusResult().error == "Not connected to vrcd-server");
}
