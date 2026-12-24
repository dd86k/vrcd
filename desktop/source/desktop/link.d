/// Link to vrcd-server: settings, connection, log watcher, and the
/// signals the views read.
///
/// Network and log threads post into the shared MessageQueue and wake the UI
/// with an SDL event. `pump` drains it at the start of each frame and sets the
/// signals in one batch. Profile edits are saved, and so is the event cursor
/// once caught up and at exit. A mock run saves nothing.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.link;

import core.thread : Thread;
import core.time : Duration, MonoTime, dur;
import std.base64 : Base64;
import std.conv : to;
import std.format : format;
import std.json;
import std.path : baseName;
import std.string : indexOf, strip;

import ddlogger;
import dentrite.image : Image;
import dentrite.sdlimage : decodeImage;
import dentrite.signals : Signal, batch, signal, untracked;

import vrcd.debugging : buildFakeNotification, buildFakeProfile, isDebugNotification, isDebugUser;
import vrcd.events : extractEventFields, feedEventIndex, feedEventLabels, isSelfEvent;
import vrcd.friends : FriendRoster, parseFriendsMessage;
import vrcd.notifications : NotificationChange, NotificationInfo, applyNotificationEvent, mergeNotificationUpdate,
    parseNotificationsMessage;
import vrcd.promotions : PromotionRule, WATCH_RULE_COOLDOWN, WATCH_RULE_EVENT, WATCH_RULE_ID, WATCH_RULE_NAME,
    buildRulesJSON, parsePromotionsMessage;
import desktop.connection : PROTOCOL_ANNOUNCEMENTS, PROTOCOL_FRIEND_REQUESTS, PROTOCOL_GROUP_ADMIN, PROTOCOL_GROUPS,
    PROTOCOL_HISTORY, PROTOCOL_INVENTORY_FILTER, PROTOCOL_MODERATION, PROTOCOL_NOTES, PROTOCOL_PROFILE_EDIT,
    PROTOCOL_PROFILES, PROTOCOL_PROMOTIONS, PROTOCOL_PROMOTION_IDS, PROTOCOL_REFRESH, PROTOCOL_REQUEST_IDS,
    ServerConnection;
import desktop.content : FILES_PAGE, FilesPage, InventoryPage, parseFilesReply, parseInventoryReply, parsePrintsReply,
    refreshedSection, saveImageAs, uploadProblem;
import desktop.directories : userDownloadsDir, vrcdAppDataPath;
import desktop.embedded : EmbeddedServer;
import desktop.feeddetail : eventContent, eventContentText;
import desktop.groups : AnnouncementCache, AnnouncementLookup, GroupAdminCache, GroupAdminLookup, GroupCache, GroupEntry,
    GroupLookup, groupActionLabel, groupAdminKey, groupAdminLabel, parseGroupAdminPage, parseGroupAnnouncement,
    parseGroupEntry, parseGroupProfile;
import desktop.history : HistoryCache, HistoryLookup, parseUserHistory;
import desktop.logwatcher : LogWatcher;
import desktop.notifications : dispatchNotification, sendTestNotification;
import desktop.profiles : CacheOf, LookupOf, ProfileCache, ProfileLookup, ProfileState, UserProfile,
    parseUserProfile;
import desktop.faces : FaceCache, faceKey;
import desktop.imagedisk : ImageDisk;
import desktop.logring : LogLine, LogRing;
import desktop.settings : FeedColumn, Profile, Settings, loadSettings, newProfileBaseDir, saveSettings, settingsReadOnly;
import desktop.state : ConnectionState, ContentFile, EventSource, FEED_CAPACITY, INV_SECTIONS, InvSection,
    InventoryEntry, MessageQueue, ModerationEntry, NotificationAction, PrintEntry, invSectionExclusiveType,
    invSectionTag;
import desktop.stream : Stream;
import desktop.utils : IPCJoinPoll, IPCJoinStart, clockNow, openBrowser, openVRChatInstance, pollVRChatIPCJoin,
    startVRChatIPCJoin;
version (linux) import desktop.utils : isVRChatRunning;

/// Events asked for per press of LOAD OLDER.
private enum int OLDER_PAGE = 100;

/// Time without edits before preferences are written.
private enum Duration PREFS_DELAY = dur!"seconds"(1);

/// Wait for the roster a friends REFRESH started before the button is offered again.
private enum Duration REFRESH_DEADLINE = dur!"seconds"(120);

/// First `FeedRow.seq` of new rows, rows fetched older count down from under it.
private enum ulong SEQ_BASE = 1UL << 62;

/// Feed rows per page in `s`, kept to what its slider offers.
private size_t pageSize(ref const Settings s)
{
    import std.algorithm.comparison : clamp;
    import std.math : isNaN;

    return s.feedPageSize.isNaN ? 25 : cast(size_t) clamp(s.feedPageSize, 10f, 100f);
}

/// Feed entry with a key of its own, since local entries carry no event ID.
struct FeedRow
{
    ulong seq;          /// unique, higher for newer rows
    long id;            /// server event ID, 0 for local and system entries
    size_t kind;        /// index into `feedEventLabels`, or size_t.max for a type it lacks
    bool self;          /// about the signed-in account, not a friend
    string label;       /// event type as the feed names it
    string user;        /// display name
    string detail;      /// world name or whatever the event is about
    string time;        /// "MM-DD HH:MM:SS"
    EventSource source; /// where it came from
    string content;     /// event content JSON, empty for local and system rows
    string status;      /// new VRChat status of a status change, empty otherwise
}

/// What a pending sign-in asks for.
enum AuthKind { none, credentials, twoFactor }

/// Sign-in vrcd-server is waiting for.
struct AuthPrompt
{
    AuthKind kind; /// none when nothing is asked
    string method; /// 2FA method: "totp", "otp" or "emailOtp"
    string error;  /// why the last answer was refused, or empty
    uint serial;   /// counts prompts, so a new one is told from one put aside
}

/// Drop a Portal pairing, as vrcd-server last reported it.
enum DapState { unknown, unpaired, pairing, paired }

/// Profile picture by VRChat file.
struct Picture
{
    string fileId; /// VRChat file, or empty when there is none
    long revision; /// version of that file
}

/// Changes to your own profile. A field goes out only when its flag is set, and an empty one clears it.
struct ProfileEdit
{
    bool hasBio, hasPronouns, hasLinks, hasLanguages; /// which fields go out
    string bio;         /// profile bio
    string pronouns;    /// pronouns, stripped
    string[] links;     /// links pinned under the bio, blanks dropped
    string[] languages; /// ISO 639-3 codes

    /// True if nothing would change.
    bool empty() const
    {
        return (hasBio || hasPronouns || hasLinks || hasLanguages) == false;
    }

    /// The `set_profile` fields.
    JSONValue toJSON() const
    {
        JSONValue j = JSONValue(string[string].init);
        if (hasBio)
            j["bio"] = bio;
        if (hasPronouns)
            j["pronouns"] = pronouns;
        if (hasLinks)
            j["bio_links"] = links.dup;
        if (hasLanguages)
            j["languages"] = languages.dup;
        return j;
    }
}

/// What turns profile `p` into `bio`, `pronouns`, `links` and `languages`, only the fields that moved.
ProfileEdit profileChanges(ref const(UserProfile) p, string bio, string pronouns, string[] links,
    string[] languages)
{
    ProfileEdit e;
    e.bio = bio;
    e.hasBio = bio != p.bio;
    e.pronouns = strip(pronouns);
    e.hasPronouns = e.pronouns != p.pronouns;
    foreach (string l; links)
        if (strip(l).length > 0)
            e.links ~= strip(l);
    e.hasLinks = e.links != p.bioLinks;
    e.languages = languages;
    e.hasLanguages = languages != p.languages;
    return e;
}

unittest
{
    UserProfile p;
    p.bio = "hi";
    p.pronouns = "they/them";
    p.bioLinks = ["https://a.invalid"];
    p.languages = ["eng"];
    assert(profileChanges(p, "hi", " they/them ", ["", " https://a.invalid", ""], ["eng"]).empty);
    ProfileEdit e = profileChanges(p, "", "they/them", [], ["eng", "fra"]);
    assert(e.hasBio && e.bio == "");
    assert(e.hasPronouns == false);
    assert(e.hasLinks && e.links.length == 0);
    assert(e.hasLanguages);
    JSONValue j = e.toJSON();
    assert("pronouns" !in j && j["bio"].str == "" && j["bio_links"].array.length == 0);
}

/// Inbox notification and what the link tracks about it.
struct InboxEntry
{
    NotificationInfo info; /// as vrcd-server sent it
    uint revision;         /// bumped when an update changes it in place
    bool pending;          /// answered, waiting for the result
    bool seen;             /// shown while the inbox was open
}

/// STUFF section as vrcd-server last listed it.
struct Shelf
{
    ContentFile[] files;        /// files you uploaded, in the gallery, icon, sticker and emoji sections
    PrintEntry[] prints;        /// prints, in their section
    InventoryEntry[] items;     /// items, in their section
    InventoryEntry[] exclusive; /// stickers or emoji VRChat gave you rather than ones you uploaded
    bool loaded;                /// listed since the link came up
    bool loading;               /// asked for, no answer yet
    bool stale;                 /// changed elsewhere since it was listed
    bool more;                  /// last files page was full, so more may follow
    bool exclusiveLoading;      /// `exclusive` asked for, no answer yet
    string error;               /// why the last listing failed, or empty
    string exclusiveError;      /// why the last listing of `exclusive` failed, or empty
    long total;                 /// items VRChat counts, in the items section
}

/// Server link and the state built from it. UI thread only, except `queue`.
final class Link
{
    Signal!bool connected;         /// link is up
    Signal!string serverStatus;    /// vrcd-server link, as a sentence
    Signal!string vrchatStatus;    /// vrcd-server's own VRChat link
    Signal!string rateLimit;       /// remaining VRChat calls, or empty
    Signal!string stats;           /// database counts, or empty until asked
    Signal!bool caughtUp;          /// first catch-up landed
    Signal!bool fetchingOlder;     /// a page of older events was asked for
    Signal!bool noOlder;           /// vrcd-server has nothing before the oldest entry
    Signal!(FeedRow[]) feed;       /// newest first
    Signal!FriendRoster roster;    /// friends bucketed by instance
    Signal!bool friendsRefreshing; /// friends REFRESH started a re-read, its roster not back yet
    Signal!string friendsRefreshNote; /// why the last friends REFRESH started nothing, or empty
    Signal!string selfName;        /// signed-in VRChat account
    Signal!string selfId;          /// user ID of that account
    Signal!string selfStatus;      /// VRChat status word
    Signal!string selfDescription; /// VRChat status message
    Signal!string selfPronouns;    /// VRChat pronouns
    Signal!string selfBio;         /// VRChat bio
    Signal!(string[]) selfLinks;   /// links pinned under the bio
    Signal!Picture selfPicture;    /// profile picture of that account
    Signal!string selfLastPlace;   /// last instance VRChat put that account in, kept by vrcd-server
    Signal!string selfLastWorld;   /// world name of that instance, or empty
    Signal!bool statusPending;     /// SET STATUS sent, no answer yet
    Signal!string statusError;     /// why the last status change failed, or empty
    Signal!bool profileSaving;     /// SAVE PROFILE sent, no answer yet
    Signal!string profileError;    /// why the last profile edit failed, or empty
    Signal!uint profileSaved;      /// bumped as VRChat takes a profile edit
    Signal!bool noteSaving;        /// SAVE NOTE sent, no answer yet
    Signal!string noteError;       /// why the last note edit failed, or empty
    Signal!uint noteSaved;         /// bumped as VRChat takes a note this front-end sent
    Signal!string location;        /// own instance from the local log
    Signal!AuthPrompt auth;        /// sign-in vrcd-server is waiting for
    Signal!(string[]) profiles;    /// saved connection names, in order
    Signal!size_t activeProfile;   /// index into `profiles`
    Signal!(InboxEntry[]) inbox;   /// pending notifications, oldest first, never re-sorted
    Signal!(ModerationEntry[]) muted;   /// people VRChat mutes for you, by name
    Signal!(ModerationEntry[]) blocked; /// people VRChat blocks for you, by name
    Signal!bool moderationsLoaded;      /// both lists landed since the link came up
    Signal!bool moderationsLoading;     /// lists asked for, no answer yet
    Signal!string moderationsError;     /// why the last fetch of the lists failed, or empty
    Signal!string moderating;           /// user ID a mute, block or unfriend waits on, or empty
    Signal!string moderationOutcome;    /// what the last mute, block or unfriend came to, or empty
    Signal!(GroupEntry[]) groups;       /// groups you are in, by name
    Signal!bool groupsLoaded;           /// the list landed since the link came up
    Signal!bool groupsLoading;          /// list asked for, no answer yet
    Signal!string groupsError;          /// why the last fetch of the list failed, or empty
    Signal!string groupActing;          /// group ID an action waits on, or empty
    Signal!string groupOutcome;         /// what the last group action came to, or empty
    Signal!uint groupsLanded;           /// bumped as group pages and announcements land, fail, or are dropped
    Signal!string adminActing;          /// group admin action waiting on VRChat, keyed `group/user`, or empty
    Signal!string adminOutcome;         /// what the last group admin action came to, or empty
    Signal!(PromotionRule[]) rules;     /// notification rules vrcd-server runs, as it last sent them
    Signal!bool rulesLoaded;            /// the rules landed since the link came up
    Signal!bool rulesSaving;            /// a rule set was sent from here, no answer yet
    Signal!string rulesError;           /// why the last save was refused, or empty
    Signal!uint rulesSaved;             /// bumped as vrcd-server takes a save sent from here
    Signal!long protocol;          /// vrcd-server protocol version, 0 until connected
    Signal!bool tray;              /// system tray icon wanted, as saved
    Signal!bool actionLabels;      /// names under the inbox action icons, as saved
    Signal!size_t feedPageSize;    /// feed rows per page, as saved
    Signal!uint profilesLanded;    /// bumped as fetched profiles land, fail, or are dropped
    Signal!uint historiesLanded;   /// bumped as fetched histories land, fail, or are dropped
    Signal!bool joining;           /// OPEN waits on VRChat's launch pipe
    Signal!string joinOutcome;     /// what the last OPEN or self-invite came to, or empty
    Signal!uint facesLanded;       /// bumped as fetched pictures land, fail, or are dropped
    Signal!DapState dap;           /// Drop a Portal pairing
    Signal!string dapNote;         /// account paired as, or the code to approve while pairing
    Signal!Shelf[INV_SECTIONS] shelves; /// STUFF sections by `InvSection`
    Signal!string stuffActing;     /// file, print or item ID a delete, icon or item action waits on, or empty
    Signal!bool uploading;         /// an upload was sent, no answer yet
    Signal!string stuffOutcome;    /// what the last STUFF action or upload came to, or empty
    Signal!bool stuffFailed;       /// `stuffOutcome` is a failure
    Signal!(LogLine[]) log;        /// recent log lines, oldest first, from `logs`
    LogRing logs;                  /// where `log` comes from, or null
    immutable bool fakes;          /// fake notifications offered, see --debug

    private Settings saved;
    private bool prefsDirty;    /// preferences edited and not written yet
    private MonoTime prefsEdited; /// when preferences were last edited
    private MonoTime refreshDeadline; /// when `friendsRefreshing` gives up
    private InboxEntry[] notes; /// `inbox` as edited, published by copy
    private bool inboxDirty;
    private long cursor;        /// highest event ID seen from the active server
    private long epoch;         /// event epoch `cursor` belongs to
    private uint prompts;       /// sign-in prompts received
    private MessageQueue queue;
    private ServerConnection conn;
    private EmbeddedServer embedded;
    private Thread netThread;
    private LogWatcher watcher;
    private ulong logSeen;      /// lines of `logs` already in `log`
    private uint wakeType;
    private string mockScenario;
    private string replayPath;

    private FeedRow[] rows;     /// oldest first, published reversed
    private bool[long] seen;    /// server event IDs in `rows`
    private ulong nextSeq = SEQ_BASE;     /// key of the next new row
    private ulong olderSeq = SEQ_BASE - 1; /// key of the next row fetched by LOAD OLDER
    private bool feedDirty;
    private FeedRow[] olderPage; /// older events of the page being fetched, newest first
    private ProfileCache profileCache; /// profiles fetched with `get_user`
    private bool invitePending; /// self-invite sent, no answer yet
    private FaceCache faceCache; /// pictures fetched with `get_image`
    private ImageDisk imageDisk;   /// those pictures as sent, kept across restarts
    private GroupCache groupCache; /// group pages fetched with `get_group`
    private AnnouncementCache postCache; /// announcements fetched with `get_group_announcement`
    private HistoryCache historyCache; /// histories fetched with `get_user_history`
    private GroupAdminCache adminCache; /// admin list pages fetched with `get_group_admin`
    private long fakeSequence;   /// counter behind each fake's ID
    private string rulesRequestId; /// ID the last rule save went out with
    private string statusRequestId; /// same for SET STATUS
    private string inviteRequestId; /// same for the self-invite
    private string dapRequestId;    /// same for PAIR
    private uint requestCount;     /// counter behind each request's ID
    private InvSection uploadSection; /// section the upload waited on goes to
    private string originalKey;    /// full-size picture kept, see `original`
    private ubyte[] originalBytes; /// that picture as VRChat sent it, empty until it lands

    /// Link for `saved`'s active profile, waking the UI with SDL event `wakeType`, offering fake notifications
    /// when `fakes`.
    this(Settings saved, uint wakeType, string mockScenario, string replayPath, bool fakes)
    {
        this.fakes = fakes;
        this.saved = saved;
        this.wakeType = wakeType;
        this.mockScenario = mockScenario;
        this.replayPath = replayPath;
        settingsReadOnly = mockScenario.length > 0;
        if (settingsReadOnly == false)
            imageDisk.open(vrcdAppDataPath("imagecache"));
        epoch = saved.active().eventsEpoch;

        connected = signal(false);
        serverStatus = signal("Disconnected");
        vrchatStatus = signal("Unknown");
        rateLimit = signal("");
        stats = signal("");
        caughtUp = signal(false);
        fetchingOlder = signal(false);
        noOlder = signal(false);
        feed = signal(cast(FeedRow[]) null);
        roster = signal(FriendRoster.init);
        friendsRefreshing = signal(false);
        friendsRefreshNote = signal("");
        selfName = signal("");
        selfId = signal("");
        selfStatus = signal("");
        selfDescription = signal("");
        selfPronouns = signal("");
        selfBio = signal("");
        selfLinks = signal(cast(string[]) null);
        selfPicture = signal(Picture.init);
        selfLastPlace = signal("");
        selfLastWorld = signal("");
        statusPending = signal(false);
        statusError = signal("");
        profileSaving = signal(false);
        profileError = signal("");
        profileSaved = signal(0u);
        noteSaving = signal(false);
        noteError = signal("");
        noteSaved = signal(0u);
        location = signal("");
        auth = signal(AuthPrompt.init);
        profiles = signal(profileNames());
        activeProfile = signal(saved.activeProfile);
        inbox = signal(cast(InboxEntry[]) null);
        muted = signal(cast(ModerationEntry[]) null);
        blocked = signal(cast(ModerationEntry[]) null);
        moderationsLoaded = signal(false);
        moderationsLoading = signal(false);
        moderationsError = signal("");
        moderating = signal("");
        moderationOutcome = signal("");
        groups = signal(cast(GroupEntry[]) null);
        groupsLoaded = signal(false);
        groupsLoading = signal(false);
        groupsError = signal("");
        groupActing = signal("");
        groupOutcome = signal("");
        groupsLanded = signal(0u);
        adminActing = signal("");
        adminOutcome = signal("");
        rules = signal(cast(PromotionRule[]) null);
        rulesLoaded = signal(false);
        rulesSaving = signal(false);
        rulesError = signal("");
        rulesSaved = signal(0u);
        protocol = signal(0L);
        tray = signal(saved.tray);
        actionLabels = signal(saved.actionLabels);
        feedPageSize = signal(pageSize(saved));
        profilesLanded = signal(0u);
        historiesLanded = signal(0u);
        joining = signal(false);
        joinOutcome = signal("");
        facesLanded = signal(0u);
        dap = signal(DapState.unknown);
        dapNote = signal("");
        foreach (ref Signal!Shelf s; shelves)
            s = signal(Shelf.init);
        stuffActing = signal("");
        uploading = signal(false);
        stuffOutcome = signal("");
        stuffFailed = signal(false);
        log = signal(cast(LogLine[]) null);
    }

    /// Active profile's display name, or where its server runs. Read in an effect, follows profile changes.
    string profileName()
    {
        profiles.get;
        activeProfile.get;
        return nameOf(saved.active());
    }

    /// Names of the saved profiles, in order.
    private string[] profileNames()
    {
        string[] names;
        foreach (ref Profile p; saved.profiles)
            names ~= nameOf(p);
        return names;
    }

    /// Writes the profiles into the settings file, the rest of the file as it is there. Nothing in a mock run.
    private void persist()
    {
        batch(() {
            profiles.set(profileNames());
            activeProfile.set(saved.activeProfile);
        });
        writeProfiles();
    }

    /// Stores `edited` over the active profile, keeping the event cursor, which the form's copy may be behind.
    private void store(Profile edited)
    {
        saved.active() = edited;
        saved.active().lastEventId = cursor;
        saved.active().eventsEpoch = epoch;
    }

    /// Writes the event cursor into the active profile, so the next run catches up from there.
    private void saveCursor()
    {
        Profile* p = &saved.active();
        if (p.lastEventId == cursor && p.eventsEpoch == epoch)
            return;
        p.lastEventId = cursor;
        p.eventsEpoch = epoch;
        writeProfiles();
    }

    /// Writes the profiles over those in the settings file. Nothing in a mock run.
    private void writeProfiles()
    {
        if (settingsReadOnly)
            return;
        Settings disk = loadSettings();
        disk.profiles = saved.profiles.dup;
        disk.activeProfile = saved.activeProfile;
        saveSettings(disk);
    }

    /// Names the active profile `displayName`, the account its server is signed in as, when it has no name.
    private void nameFromSelf(string displayName)
    {
        if (displayName.length == 0 || saved.active().name.length > 0)
            return;
        saved.active().name = displayName;
        persist();
        logTrace("link: profile %d named '%s' from self", saved.activeProfile, displayName);
    }

    /// Drops what described the server being left and starts from the active profile's cursor. The roster
    /// and self come again on connect, the feed is only ever added to.
    private void leaveServer()
    {
        rows = null;
        seen = null;
        notes = null;
        dropOlder();
        noOlder.set(false);
        batch(() {
            feed.set(null);
            roster.set(FriendRoster.init);
            friendsRefreshing.set(false);
            friendsRefreshNote.set("");
            selfName.set("");
            selfId.set("");
            selfStatus.set("");
            selfDescription.set("");
            selfPronouns.set("");
            selfBio.set("");
            selfLinks.set(null);
            selfPicture.set(Picture.init);
            selfLastPlace.set("");
            selfLastWorld.set("");
            statusPending.set(false);
            statusError.set("");
            profileSaving.set(false);
            profileError.set("");
            noteSaving.set(false);
            noteError.set("");
            vrchatStatus.set("Unknown");
            rateLimit.set("");
            stats.set("");
            inbox.set(null);
            muted.set(null);
            blocked.set(null);
            moderationsLoaded.set(false);
            moderationsLoading.set(false);
            moderationsError.set("");
            moderating.set("");
            moderationOutcome.set("");
            joinOutcome.set("");
            groups.set(null);
            groupsLoaded.set(false);
            groupsLoading.set(false);
            groupsError.set("");
            groupActing.set("");
            groupOutcome.set("");
            groupCache = GroupCache.init;
            postCache = AnnouncementCache.init;
            adminCache = GroupAdminCache.init;
            adminActing.set("");
            adminOutcome.set("");
            groupsLanded.set(groupsLanded.peek + 1);
            profileCache = ProfileCache.init;
            rules.set(null);
            rulesLoaded.set(false);
            rulesSaving.set(false);
            rulesError.set("");
            historyCache = HistoryCache.init;
            historiesLanded.set(historiesLanded.peek + 1);
            profilesLanded.set(profilesLanded.peek + 1);
            faceCache.dropUnresolved();
            faceCache.dropFailures();
            facesLanded.set(facesLanded.peek + 1);
            dap.set(DapState.unknown);
            dapNote.set("");
        });
        cursor = saved.active().lastEventId;
        epoch = saved.active().eventsEpoch;
    }

    /// Copy of the active profile, for editing.
    Profile profile()
    {
        return saved.active();
    }

    /// Stores `edited` over the active profile, saves, and reconnects.
    void connectWith(Profile edited)
    {
        store(edited);
        persist();
        reconnect();
    }

    /// Stores `edited` over the active profile, then connects to profile `i`.
    void switchProfile(size_t i, Profile edited)
    {
        if (i >= saved.profiles.length || i == saved.activeProfile)
            return;
        store(edited);
        saved.activeProfile = i;
        leaveServer();
        persist();
        reconnect();
    }

    /// Stores `edited` over the active profile, then adds a local server profile and connects to it.
    void addProfile(Profile edited)
    {
        store(edited);
        Profile p;
        p.embeddedServer = true;
        p.baseDir = newProfileBaseDir(saved.profiles);
        saved.profiles ~= p;
        saved.activeProfile = saved.profiles.length - 1;
        leaveServer();
        persist();
        reconnect();
    }

    /// Removes the active profile, never the last one, and connects to the one before it. The server's own
    /// files stay.
    void removeProfile()
    {
        if (saved.profiles.length <= 1)
            return;
        size_t i = saved.activeProfile;
        saved.profiles = saved.profiles[0 .. i] ~ saved.profiles[i + 1 .. $];
        saved.activeProfile = i > 0 ? i - 1 : 0;
        leaveServer();
        persist();
        reconnect();
    }

    /// Answers the pending sign-in with VRChat `username` and `password`.
    void signIn(string username, string password)
    {
        answer(JSONValue([
            "type": JSONValue("auth_response"),
            "kind": JSONValue("credentials"),
            "username": JSONValue(username),
            "password": JSONValue(password),
        ]));
    }

    /// Answers the pending sign-in with two-factor `code`.
    void sendCode(string code)
    {
        answer(JSONValue([
            "type": JSONValue("auth_response"),
            "kind": JSONValue("two_factor"),
            "code": JSONValue(code),
        ]));
    }

    /// Sends `msg` and takes the prompt down. A refused answer comes back as a new prompt.
    private void answer(JSONValue msg)
    {
        if (conn)
            conn.sendAuthResponse(msg);
        auth.set(AuthPrompt.init);
    }

    /// Starts the link from event `sinceId` and the log watcher. False when an embedded server would not start.
    bool start(long sinceId)
    {
        cursor = sinceId;
        queue = new MessageQueue();
        bool ok = startLink(sinceId);
        startWatcher();
        return ok;
    }

    /// Writes what is unsaved, the event cursor included, and stops the log watcher and the link.
    void stop()
    {
        flushPrefs();
        saveCursor();
        stopWatcher();
        stopLink();
    }

    /// Drops the link and brings it up again from the last event seen.
    void reconnect()
    {
        // The watcher posts into the queue it was made with, so it follows the new one.
        stopWatcher();
        stopLink();
        queue = new MessageQueue();
        caughtUp.set(false);
        dropOlder();
        startLink(cursor);
        startWatcher();
    }

    /// Asks vrcd-server for its database counts.
    void askStats()
    {
        if (conn && connected.peek)
            conn.requestStats();
    }

    /// Feed event types shown, by `feedEventLabels` index, as saved.
    bool[feedEventLabels.length] feedVisible()
    {
        return saved.feedEventVisible;
    }

    /// Whether events about the signed-in account are shown, as saved.
    bool feedShowSelf()
    {
        return saved.feedShowSelfEvents;
    }

    /// Saves the feed filter: event types shown in `visible`, and `showSelf`. Nothing in a mock run.
    void saveFeedFilter(bool[feedEventLabels.length] visible, bool showSelf)
    {
        if (saved.feedEventVisible == visible && saved.feedShowSelfEvents == showSelf)
            return;
        saved.feedEventVisible = visible;
        saved.feedShowSelfEvents = showSelf;
        if (settingsReadOnly)
            return;
        Settings disk = loadSettings();
        disk.feedEventVisible = visible;
        disk.feedShowSelfEvents = showSelf;
        saveSettings(disk);
    }

    /// Feed table columns as saved, empty for the default layout.
    const(FeedColumn)[] feedColumns()
    {
        return saved.feedColumns;
    }

    /// Saves the feed table columns `cols`. Nothing in a mock run.
    void saveFeedColumns(FeedColumn[] cols)
    {
        if (saved.feedColumns == cols)
            return;
        saved.feedColumns = cols;
        if (settingsReadOnly)
            return;
        Settings disk = loadSettings();
        disk.feedColumns = cols;
        saveSettings(disk);
    }

    /// Saved settings, for reading preferences.
    Settings settings()
    {
        return saved;
    }

    /// Applies `edit` to the preferences at once, and writes them after a second without edits so a dragged
    /// slider is not a file write per step. Nothing is written in a mock run.
    void editPrefs(scope void delegate(ref Settings) edit)
    {
        Settings before = saved;
        edit(saved);
        if (saved == before)
            return;
        if (watcher)
            watcher.writeMetadata = saved.insertPictureMetadata;
        tray.set(saved.tray);
        actionLabels.set(saved.actionLabels);
        feedPageSize.set(pageSize(saved));
        prefsDirty = true;
        prefsEdited = MonoTime.currTime;
    }

    /// Sends a test notification through the enabled backends.
    void testNotification()
    {
        sendTestNotification(saved);
    }

    /// Writes edited preferences, if any, over the settings file.
    private void flushPrefs()
    {
        if (prefsDirty == false)
            return;
        prefsDirty = false;
        if (settingsReadOnly)
            return;
        Settings disk = loadSettings();
        disk.notifyMute = saved.notifyMute;
        disk.notifyXSOverlay = saved.notifyXSOverlay;
        disk.notifyOVRToolkit = saved.notifyOVRToolkit;
        disk.notifyDesktop = saved.notifyDesktop;
        disk.notifyVolume = saved.notifyVolume;
        disk.notifyTimeout = saved.notifyTimeout;
        disk.notifyOpacity = saved.notifyOpacity;
        disk.notifySound = saved.notifySound;
        disk.notifyEventFilter = saved.notifyEventFilter;
        disk.insertPictureMetadata = saved.insertPictureMetadata;
        disk.tray = saved.tray;
        disk.fontPath = saved.fontPath;
        disk.fontFace = saved.fontFace;
        disk.fontFamily = saved.fontFamily;
        disk.fontSize = saved.fontSize;
        disk.uiScale = saved.uiScale;
        disk.highContrast = saved.highContrast;
        disk.actionLabels = saved.actionLabels;
        disk.feedPageSize = saved.feedPageSize;
        disk.inboxNewestFirst = saved.inboxNewestFirst;
        disk.pins = saved.pins;
        saveSettings(disk);
    }

    /// Asks vrcd-server for the page of events before the oldest server entry held, or before every event
    /// seen when none is held.
    void fetchOlder()
    {
        if (conn is null || connected.peek == false || fetchingOlder.peek)
            return;
        long before = cursor + 1;
        foreach (ref FeedRow r; rows)
        {
            // Rows are in vrcd-server's order, by time, so the first server entry is the oldest.
            if (r.id > 0)
            {
                before = r.id;
                break;
            }
        }
        if (before <= 0)
            return;
        olderPage = null;
        fetchingOlder.set(true);
        conn.fetchOlder(before, OLDER_PAGE);
    }

    /// Forgets a page of older events still coming, which a new link never sends.
    private void dropOlder()
    {
        olderPage = null;
        fetchingOlder.set(false);
    }

    /// ID for a request about to go out, starting with `what`.
    private string newRequestId(string what)
    {
        return format("%s-%d", what, ++requestCount);
    }

    /// Asks VRChat for status `status` and message `message`, sending only what differs from the current ones.
    void setStatus(string status, string message)
    {
        if (conn is null || connected.peek == false || statusPending.peek)
            return;
        bool newStatus = status != selfStatus.peek;
        bool newMessage = message != selfDescription.peek;
        if (newStatus == false && newMessage == false)
            return;
        statusRequestId = newRequestId("status");
        conn.sendSetStatus(newStatus, status, newMessage, message, statusRequestId);
        batch(() {
            statusPending.set(true);
            statusError.set("");
        });
    }

    /// True if a profile edit can be sent now. Follows the link.
    bool canEditProfile()
    {
        return connected.get && protocol.get >= PROTOCOL_PROFILE_EDIT && selfId.get.length > 0
            && profileSaving.get == false;
    }

    /// Sends `edit` to VRChat, one at a time. True if it went out.
    bool saveProfile(ProfileEdit edit)
    {
        if (conn is null || edit.empty || untracked(() => canEditProfile()) == false)
            return false;
        conn.sendSetProfile(edit.toJSON());
        batch(() {
            profileSaving.set(true);
            profileError.set("");
        });
        return true;
    }

    /// True if a note edit can be sent now. Follows the link.
    bool canEditNote()
    {
        return connected.get && protocol.get >= PROTOCOL_NOTES && noteSaving.get == false;
    }

    /// Sends `note` as your note on `userId`, one at a time. True if it went out.
    bool saveNote(string userId, string note)
    {
        if (conn is null || untracked(() => canEditNote()) == false)
            return false;
        conn.sendSetNote(userId, note);
        batch(() {
            noteSaving.set(true);
            noteError.set("");
        });
        return true;
    }

    /// Answers `info` with `action`: "accept", "hide", or "respond" with one of its own responses,
    /// `responseType` and `responseData`. A hide drops the row at once, the others wait for the result.
    void respond(NotificationInfo info, string action, string responseType = null, string responseData = null)
    {
        send(NotificationAction(info.id, action, info.apiVersion, responseType, responseData), info.id,
            action == "hide");
    }

    /// Number of entries `dismissAll` would dismiss now.
    size_t dismissable()
    {
        size_t n;
        foreach (ref InboxEntry e; inbox.get)
            n += e.pending == false && e.info.canDelete;
        return n;
    }

    /// Dismisses every entry VRChat allows a dismiss for, except those already answered.
    void dismissAll()
    {
        bool live = conn && connected.peek;
        string[] ids;
        foreach (ref InboxEntry e; notes)
        {
            if (e.pending || e.info.canDelete == false)
                continue;
            // A fake never reaches VRChat, and goes the way a success would.
            if (fakes && isDebugNotification(e.info.id))
                ids ~= e.info.id;
            else if (live)
            {
                NotificationAction act = NotificationAction(e.info.id, "hide", e.info.apiVersion);
                conn.sendNotificationAction(act);
                ids ~= e.info.id;
            }
        }
        if (ids.length == 0)
            return;
        foreach (string id; ids)
            removeNote(id);
        publishInbox();
    }

    /// Boops the sender of boop `info` back with emoji `emojiId` at `emojiVersion`, or with inventory emoji
    /// `itemId`. Neither is a plain boop.
    void boopBack(NotificationInfo info, string emojiId, long emojiVersion = 0, string itemId = null)
    {
        NotificationAction act = NotificationAction(info.id, "boop", info.apiVersion);
        act.userId = info.senderUserId;
        act.emojiId = emojiId;
        act.emojiVersion = emojiVersion;
        act.itemId = itemId;
        send(act, info.id, false);
    }

    /// Blocks the sender of `info`, and dismisses it when VRChat allows that.
    void blockSender(NotificationInfo info)
    {
        // A moderation has no fake path, so a fake's sender is never blocked.
        if (isDebugNotification(info.id))
            return;
        if (moderate(info.senderUserId, "block") && info.canDelete)
            respond(info, "hide");
    }

    /// True if mutes, blocks and unfriending can be sent now. Follows the link.
    bool canModerate()
    {
        return connected.get && protocol.get >= PROTOCOL_MODERATION && moderating.get.length == 0;
    }

    /// Sends `action` on `userId`: "mute", "unmute", "block", "unblock", "unfriend", "friend_request" or
    /// "cancel_friend_request", one at a time. True if it went out.
    bool moderate(string userId, string action)
    {
        // A moderation has no fake path, so an invented person never reaches VRChat.
        if (isDebugUser(userId) || conn is null || untracked(() => canModerate()) == false)
            return false;
        bool request = action == "friend_request" || action == "cancel_friend_request";
        if (request && protocol.peek < PROTOCOL_FRIEND_REQUESTS)
            return false;
        if (request)
            conn.sendFriendRequest(userId, action == "cancel_friend_request");
        else if (action == "unfriend")
            conn.sendUnfriend(userId);
        else
            conn.sendModerateUser(userId, action);
        batch(() {
            moderating.set(userId);
            moderationOutcome.set("");
        });
        return true;
    }

    /// True if friends REFRESH can be sent now. Follows the link.
    bool canRefreshFriends()
    {
        return connected.get && friendsRefreshing.get == false;
    }

    /// Asks vrcd-server to re-read the friends list from VRChat, which fixes a roster that drifted while its
    /// pipeline was down. A server too old for that only sends the roster it holds.
    void refreshFriends()
    {
        if (conn is null || untracked(() => canRefreshFriends()) == false)
            return;
        friendsRefreshNote.set("");
        if (protocol.peek < PROTOCOL_REFRESH)
        {
            conn.requestFriends();
            return;
        }
        conn.refreshFriends();
        refreshDeadline = MonoTime.currTime + REFRESH_DEADLINE;
        friendsRefreshing.set(true);
    }

    /// Asks for the mute and block lists again, VRChat telling nobody of a change made in-game.
    void refreshModerations()
    {
        if (conn is null || connected.peek == false || protocol.peek < PROTOCOL_MODERATION
            || moderationsLoading.peek)
            return;
        conn.requestModerations();
        batch(() {
            moderationsLoading.set(true);
            moderationsError.set("");
        });
    }

    /// True if VRChat mutes `userId` for you. Follows `muted`.
    bool isMuted(string userId)
    {
        return holds(muted.get, userId);
    }

    /// True if VRChat blocks `userId` for you. Follows `blocked`.
    bool isBlocked(string userId)
    {
        return holds(blocked.get, userId);
    }

    /// Your entry for group `groupId` into `found`, true if you are listed in it. Follows `groups`.
    bool listedGroup(string groupId, out GroupEntry found)
    {
        foreach (ref GroupEntry g; groups.get)
            if (g.id == groupId)
            {
                found = g;
                return true;
            }
        return false;
    }

    /// Asks for the group list again, for one that failed or looks wrong.
    void refreshGroups()
    {
        if (conn is null || connected.peek == false || protocol.peek < PROTOCOL_GROUPS || groupsLoading.peek)
            return;
        conn.requestGroups();
        batch(() {
            groupsLoading.set(true);
            groupsError.set("");
        });
    }

    /// Fetched page of group `groupId`, asking vrcd-server for it when nothing usable is held. Follows
    /// `groupsLanded`, and the link while it cannot ask.
    GroupLookup lookupGroup(string groupId)
    {
        return fetchInto(groupCache, groupId, PROTOCOL_GROUPS, (string id) { conn.requestGroup(id); }, "groups",
            groupsLanded);
    }

    /// Current announcement of group `groupId`, an empty one when it has none, asked for like `lookupGroup`.
    AnnouncementLookup lookupAnnouncement(string groupId)
    {
        return fetchInto(postCache, groupId, PROTOCOL_ANNOUNCEMENTS,
            (string id) { conn.requestGroupAnnouncement(id); }, "announcements", groupsLanded);
    }

    /// Entry `id` of `cache`, asked for with `ask` when nothing usable is held and the link speaks `minimum`,
    /// `what` naming the feature in the error when it is too old. Follows `landed`, and the link while it cannot ask.
    private LookupOf!T fetchInto(T, long ttl)(ref CacheOf!(T, ttl) cache, string id, long minimum,
        void delegate(string) ask, string what, Signal!uint landed)
    {
        landed.get;
        bool fetch;
        LookupOf!T found = cache.lookup(id, fetch);
        if (fetch == false)
            return found;
        // Read first, so a lookup that cannot ask runs again once the link is up.
        bool canAsk = connected.get && protocol.get >= minimum;
        if (conn && canAsk)
        {
            ask(id);
            return found;
        }
        // Nothing is on its way, so the pending mark would only hold a spinner up.
        if (found.state == ProfileState.pending)
        {
            cache.forget(id);
            found.state = ProfileState.failed;
            found.error = connected.peek ? "vrcd-server is too old for " ~ what : "Not connected";
        }
        return found;
    }

    /// Forgets the failed fetch of group `groupId`'s page and announcement, so the next lookup asks again.
    void retryGroup(string groupId)
    {
        groupCache.forget(groupId);
        postCache.forget(groupId);
        groupsLanded.set(groupsLanded.peek + 1);
    }

    /// True if a group action can be sent now. Follows the link.
    bool canActOnGroup()
    {
        return connected.get && protocol.get >= PROTOCOL_GROUPS && groupActing.get.length == 0;
    }

    /// Sends member action `action` on group `groupId`, `value` the setting for "visibility", one at a time.
    /// True if it went out.
    bool groupAction(string groupId, string action, string value = null)
    {
        if (conn is null || untracked(() => canActOnGroup()) == false)
            return false;
        conn.sendGroupAction(groupId, action, value);
        batch(() {
            groupActing.set(groupId);
            groupOutcome.set("");
        });
        return true;
    }

    /// Page of admin list `list` of group `groupId` from `offset`, `query` searching members, asked for like
    /// `lookupGroup`.
    GroupAdminLookup lookupGroupAdmin(string groupId, string list, long offset, string query)
    {
        return fetchInto(adminCache, groupAdminKey(groupId, list, offset, query), PROTOCOL_GROUP_ADMIN,
            (string key) { conn.requestGroupAdmin(groupId, list, offset, query); }, "group admin", groupsLanded);
    }

    /// Forgets every held admin page, so the next lookups ask again.
    void refreshGroupAdmin()
    {
        adminCache = GroupAdminCache.init;
        groupsLanded.set(groupsLanded.peek + 1);
    }

    /// True if a group admin action can be sent now. Follows the link.
    bool canAdminGroup()
    {
        return connected.get && protocol.get >= PROTOCOL_GROUP_ADMIN && adminActing.get.length == 0;
    }

    /// Sends admin action `action` on `userId` in group `groupId`, `roleId` for the role actions, one at a
    /// time. True if it went out.
    bool groupAdmin(string groupId, string action, string userId, string roleId = null)
    {
        if (conn is null || untracked(() => canAdminGroup()) == false)
            return false;
        conn.sendGroupAdmin(groupId, action, userId, roleId);
        batch(() {
            adminActing.set(groupId ~ "/" ~ userId);
            adminOutcome.set("");
        });
        return true;
    }

    /// True if a rule set can be sent now. Follows the link and the rules.
    bool canSaveRules()
    {
        return connected.get && protocol.get >= PROTOCOL_PROMOTIONS && rulesLoaded.get && rulesSaving.get == false;
    }

    /// Sends `set` in place of every rule, one save at a time. Build it from `rules` as it stands, so an edit
    /// made elsewhere to another rule is kept. True if it went out.
    bool saveRules(PromotionRule[] set)
    {
        if (conn is null || untracked(() => canSaveRules()) == false)
            return false;
        rulesRequestId = newRequestId("save");
        conn.sendSetPromotions(buildRulesJSON(set), rulesRequestId);
        batch(() {
            rulesSaving.set(true);
            rulesError.set("");
        });
        return true;
    }

    /// True if the shared watch rule is on and holds `userId`. Follows `rules`.
    bool isWatched(string userId)
    {
        return watching(rules.get, userId);
    }

    /// Adds `userId` to the shared watch rule, or takes them out. True if it went out.
    bool toggleWatched(string userId)
    {
        return saveRules(watchToggled(rules.peek, userId));
    }

    /// Fetched profile of `userId`, asking vrcd-server for it when nothing usable is held. Follows
    /// `profilesLanded`, and the link while it cannot ask.
    ProfileLookup lookupProfile(string userId)
    {
        profilesLanded.get;
        bool fetch;
        ProfileLookup found = profileCache.lookup(userId, fetch);
        if (fetch == false)
            return found;
        // An invented sender, answered here like the web front-end's link does.
        if (fakes && isDebugUser(userId))
        {
            JSONValue fake = buildFakeProfile(userId);
            profileCache.store(userId, parseUserProfile(fake));
            return profileCache.lookup(userId, fetch);
        }
        // Read first, so a lookup that cannot ask runs again once the link is up.
        bool canAsk = connected.get && protocol.get >= PROTOCOL_PROFILES;
        if (conn && canAsk)
        {
            conn.requestUser(userId);
            return found;
        }
        // Nothing is on its way, so the pending mark would only hold a spinner up.
        if (found.state == ProfileState.pending)
        {
            profileCache.forget(userId);
            found.state = ProfileState.failed;
            found.error = connected.peek ? "vrcd-server is too old for profiles" : "Not connected";
        }
        return found;
    }

    /// History of `userId` out of vrcd-server's event log, asked for like `lookupGroup`. Follows `historiesLanded`.
    HistoryLookup lookupHistory(string userId)
    {
        return fetchInto(historyCache, userId, PROTOCOL_HISTORY, (string id) { conn.requestUserHistory(id); },
            "history", historiesLanded);
    }

    /// Forgets the failed history of `userId`, so the next lookup asks again.
    void retryHistory(string userId)
    {
        historyCache.forget(userId);
        historiesLanded.set(historiesLanded.peek + 1);
    }

    /// Forgets the failed fetch of `userId`, so the next lookup asks again.
    void retryProfile(string userId)
    {
        profileCache.forget(userId);
        profilesLanded.set(profilesLanded.peek + 1);
    }

    /// Picture of `fileId` at `fileVersion`, asked for as a `size` thumbnail and cut to a circle `px` pixels
    /// across or kept whole at 0, or null until it lands or when there is none. Follows `facesLanded`, and the
    /// link while it cannot ask.
    Image face(string fileId, long fileVersion, int size, int px)
    {
        facesLanded.get;
        if (fileId.length == 0)
            return null;
        // Read first, so a lookup that cannot ask runs again once the link is up.
        bool canAsk = connected.get;
        string key = faceKey(fileId, fileVersion, size);
        bool fetch;
        Image found = faceCache.lookup(key, px, fetch);
        if (fetch == false)
            return found;
        if (Image kept = fromDisk(key))
            return kept;
        if (conn && canAsk)
            conn.requestImage(fileId, fileVersion, size);
        else
            faceCache.forget(key);
        return found;
    }

    /// Picture under `key` from the disk cache, cut as `faceCache` waits on it, or null when it is not there
    /// or does not decode.
    private Image fromDisk(string key)
    {
        ubyte[] bytes = imageDisk.load(key);
        if (bytes is null)
            return null;
        try
        {
            if (faceCache.store(key, decodeImage(bytes)) == false)
                return null;
        }
        catch (Exception ex)
        {
            logWarning("images: cache %s: %s", key, ex.msg);
            return null;
        }
        if (key == originalKey)
            originalBytes = bytes;
        bool fetch;
        return faceCache.lookup(key, 0, fetch);
    }

    /// Full-size picture of `fileId` at `fileVersion`, or null until it lands. Only the last one asked for is
    /// kept, since one can be 16MB decoded. Follows `facesLanded`.
    Image original(string fileId, long fileVersion)
    {
        string key = faceKey(fileId, fileVersion, 0);
        if (fileId.length > 0 && key != originalKey)
        {
            if (originalKey.length > 0)
                faceCache.evict(originalKey);
            originalKey = key;
            originalBytes = null;
        }
        return face(fileId, fileVersion, 0, 0);
    }

    /// True if the full-size picture of `fileId` at `fileVersion` landed and can be saved. Follows `facesLanded`.
    bool canSaveOriginal(string fileId, long fileVersion)
    {
        // Asked for as the pane does, which also takes it off the disk.
        original(fileId, fileVersion);
        return originalBytes.length > 0 && originalKey == faceKey(fileId, fileVersion, 0);
    }

    /// Writes the full-size picture of `fileId` at `fileVersion` into the Downloads folder named after `name`,
    /// saying where into `stuffOutcome`.
    void saveOriginal(string fileId, long fileVersion, string name)
    {
        string said;
        bool failed = true;
        if (canSaveOriginal(fileId, fileVersion) == false)
            said = "The picture is still loading";
        else
        {
            try
            {
                string path = saveImageAs(originalBytes, name, fileId, userDownloadsDir());
                said = "Saved to your Downloads as " ~ baseName(path);
                failed = false;
            }
            catch (Exception ex)
                said = "Cannot save: " ~ ex.msg;
        }
        batch(() {
            stuffOutcome.set(said);
            stuffFailed.set(failed);
        });
    }

    /// Lists section `s` unless it was listed since the link came up and has not changed since, or is being.
    void listShelf(InvSection s)
    {
        Shelf sh = shelves[s].peek;
        if (sh.loading || (sh.loaded && sh.stale == false))
            return;
        askShelf(s);
    }

    /// Lists section `s` again, unless it is being.
    void refreshShelf(InvSection s)
    {
        if (shelves[s].peek.loading == false)
            askShelf(s);
    }

    /// Asks for section `s`, and for the stickers or emoji VRChat gave you in a section that has them.
    private void askShelf(InvSection s)
    {
        if (conn is null || connected.peek == false)
            return;
        Shelf sh = shelves[s].peek;
        string tag = invSectionTag(s);
        if (tag)
            conn.requestFiles(tag, FILES_PAGE, 0);
        else if (s == InvSection.prints)
            conn.requestPrints();
        else
            conn.requestInventory();
        string given = invSectionExclusiveType(s);
        if (given && protocol.peek >= PROTOCOL_INVENTORY_FILTER)
        {
            conn.requestInventory(given, "ugc");
            sh.exclusiveLoading = true;
            sh.exclusiveError = null;
        }
        sh.loading = true;
        sh.stale = false;
        sh.error = null;
        shelves[s].set(sh);
    }

    /// Asks for the next page of files in section `s`, when the last was full.
    void moreFiles(InvSection s)
    {
        Shelf sh = shelves[s].peek;
        string tag = invSectionTag(s);
        if (tag is null || sh.loading || sh.more == false || conn is null || connected.peek == false)
            return;
        conn.requestFiles(tag, FILES_PAGE, sh.files.length);
        sh.loading = true;
        shelves[s].set(sh);
    }

    /// True if a STUFF action or upload can be sent now.
    bool canActOnStuff()
    {
        return connected.get && stuffActing.get.length == 0 && uploading.get == false;
    }

    /// Sends `kind` on file, print or item `id`: "delete_file", "delete_print", "set_icon" (an empty `id`
    /// clears the icon), or "equip", "unequip" and "consume" in slot `slot`. False when it cannot go now.
    bool stuffAction(string kind, string id, string slot = null)
    {
        if (conn is null || canActOnStuff() == false)
            return false;
        switch (kind)
        {
        case "delete_file":  conn.sendDeleteFile(id); break;
        case "delete_print": conn.sendDeletePrint(id); break;
        case "set_icon":     conn.sendSetUserIcon(id); break;
        case "equip", "unequip", "consume":
            conn.sendInventoryAction(kind, id, slot);
            break;
        default:
            return false;
        }
        batch(() {
            // An icon cleared names no file, and the wait needs something to show on.
            stuffActing.set(id.length > 0 ? id : kind);
            stuffOutcome.set("");
            stuffFailed.set(false);
        });
        return true;
    }

    /// Uploads PNG `path` to section `s`, a print with `note` and the world you are in. False with
    /// `stuffOutcome` saying why when it cannot go.
    bool upload(InvSection s, string path, string note)
    {
        import std.file : read;

        if (conn is null || canActOnStuff() == false || s == InvSection.items)
            return false;
        string why;
        ubyte[] data;
        try
            data = cast(ubyte[]) read(path);
        catch (Exception ex)
            why = "Cannot read the file: " ~ ex.msg;
        if (why.length == 0)
            why = uploadProblem(data, s);
        if (why.length > 0)
        {
            batch(() {
                stuffOutcome.set(why);
                stuffFailed.set(true);
            });
            return false;
        }
        string b64 = cast(string) Base64.encode(data);
        if (s == InvSection.prints)
        {
            string here = location.peek;
            ptrdiff_t colon = indexOf(here, ':');
            conn.sendUploadPrint(b64, note, colon > 0 ? here[0 .. colon] : null, null);
        }
        else
            conn.sendUploadImage(invSectionTag(s), b64);
        uploadSection = s;
        batch(() {
            uploading.set(true);
            stuffOutcome.set("");
            stuffFailed.set(false);
        });
        return true;
    }

    /// Edits section `s` in place through `edit`.
    private void editShelf(InvSection s, scope void delegate(ref Shelf) edit)
    {
        Shelf sh = shelves[s].peek;
        edit(sh);
        shelves[s].set(sh);
    }

    /// Applies a STUFF listing, action result or upload result `msg` of type `type`.
    private void applyStuff(string type, ref JSONValue msg)
    {
        switch (type)
        {
        case "files":
            FilesPage page;
            if (parseFilesReply(msg, page) == false)
                return;
            editShelf(page.section, (ref Shelf sh) {
                sh.loading = false;
                sh.loaded = true;
                sh.error = page.error;
                if (page.error.length > 0)
                    return;
                sh.files = page.offset == 0 ? page.files : sh.files ~ page.files;
                sh.more = page.more;
            });
            return;
        case "prints":
            string err;
            PrintEntry[] list = parsePrintsReply(msg, err);
            editShelf(InvSection.prints, (ref Shelf sh) {
                sh.loading = false;
                sh.loaded = true;
                sh.error = err;
                if (err.length == 0)
                    sh.prints = list;
            });
            return;
        case "inventory":
            InventoryPage page = parseInventoryReply(msg);
            editShelf(page.section, (ref Shelf sh) {
                if (page.exclusive)
                {
                    sh.exclusiveLoading = false;
                    sh.exclusiveError = page.error;
                    if (page.error.length == 0)
                        sh.exclusive = page.items;
                    return;
                }
                sh.loading = false;
                sh.loaded = true;
                sh.error = page.error;
                if (page.error.length > 0)
                    return;
                sh.items = page.items;
                sh.total = page.total;
            });
            return;
        case "upload_image_result", "upload_print_result":
            if (uploading.peek == false)
                return;
            const(JSONValue)* ok = "success" in msg;
            bool done = ok && ok.type == JSONType.true_;
            string err;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            batch(() {
                uploading.set(false);
                stuffOutcome.set(done ? "Uploaded" : "Upload failed: " ~ (err.length > 0 ? err : "refused"));
                stuffFailed.set(done == false);
                if (done)
                    editShelf(uploadSection, (ref Shelf sh) { sh.stale = true; });
            });
            return;
        default:
            break;
        }

        // An action result.
        if (stuffActing.peek.length == 0)
            return;
        const(JSONValue)* ok = "success" in msg;
        string err, said;
        if (const(JSONValue)* v = "error" in msg)
            err = v.str;
        if (ok is null || ok.type != JSONType.true_)
        {
            batch(() {
                stuffActing.set("");
                stuffOutcome.set("Failed: " ~ (err.length > 0 ? err : "refused"));
                stuffFailed.set(true);
            });
            return;
        }
        switch (type)
        {
        case "delete_file_result":
            string fileId;
            if (const(JSONValue)* v = "file_id" in msg)
                fileId = v.str;
            foreach (InvSection s; [InvSection.gallery, InvSection.icons, InvSection.stickers, InvSection.emoji])
                editShelf(s, (ref Shelf sh) {
                    ContentFile[] kept;
                    foreach (ref ContentFile f; sh.files)
                        if (f.fileId != fileId)
                            kept ~= f;
                    sh.files = kept;
                });
            said = "Deleted";
            break;
        case "delete_print_result":
            string printId;
            if (const(JSONValue)* v = "print_id" in msg)
                printId = v.str;
            editShelf(InvSection.prints, (ref Shelf sh) {
                PrintEntry[] kept;
                foreach (ref PrintEntry p; sh.prints)
                    if (p.printId != printId)
                        kept ~= p;
                sh.prints = kept;
            });
            said = "Deleted";
            break;
        case "set_user_icon_result":
            string fileId;
            if (const(JSONValue)* v = "file_id" in msg)
                fileId = v.str;
            said = fileId.length > 0 ? "Profile icon set" : "Profile icon cleared";
            break;
        default: // inventory_action_result
            string action;
            if (const(JSONValue)* v = "action" in msg)
                action = v.str;
            said = action == "equip" ? "Equipped" : action == "unequip" ? "Unequipped"
                : action == "consume" ? "Used" : "Done";
            // Where it is worn, or whether it is left, changed on VRChat's side.
            foreach (InvSection s; [InvSection.stickers, InvSection.emoji, InvSection.items])
                editShelf(s, (ref Shelf sh) { sh.stale = sh.loaded; });
            break;
        }
        batch(() {
            stuffActing.set("");
            stuffOutcome.set(said);
            stuffFailed.set(false);
        });
    }

    /// Joins instance `location` over VRChat's launch pipe, starts VRChat into it when it is not running, or
    /// falls back to a self-invite when there is no pipe to reach.
    void join(string location)
    {
        if (joining.peek)
            return;
        version (linux)
        {
            // No pipe to find that out with.
            if (isVRChatRunning() == false)
            {
                openVRChatInstance(location);
                joined("Launching VRChat into the instance");
                return;
            }
        }
        final switch (startVRChatIPCJoin(location))
        {
        case IPCJoinStart.started:
            batch(() {
                joining.set(true);
                joinOutcome.set("");
            });
            break;
        case IPCJoinStart.busy:
            break;
        case IPCJoinStart.unavailable:
            joined("VRChat cannot be reached, self-inviting instead");
            selfInvite(location);
            break;
        }
    }

    /// Asks vrcd-server for an invite to instance `location`.
    void selfInvite(string location)
    {
        if (conn is null || connected.peek == false)
        {
            joined("Not connected");
            return;
        }
        inviteRequestId = newRequestId("invite");
        conn.sendJoinInstance(location, inviteRequestId);
        invitePending = true;
        joinOutcome.set("Sending invite");
    }

    /// Follows the OPEN waiting on VRChat, self-inviting when VRChat refuses it.
    private void pollJoin()
    {
        if (joining.peek == false)
            return;
        string location;
        final switch (pollVRChatIPCJoin(location))
        {
        case IPCJoinPoll.running:
            return;
        case IPCJoinPoll.idle:
            break;
        case IPCJoinPoll.success:
            joined("Opened in VRChat");
            break;
        case IPCJoinPoll.launched:
            joined("Launching VRChat into the instance");
            break;
        case IPCJoinPoll.failed:
            joined("VRChat refused the join, self-inviting instead");
            selfInvite(location);
            break;
        }
        joining.set(false);
    }

    /// Reports OPEN outcome `what` beside the button and in the feed.
    private void joined(string what)
    {
        joinOutcome.set(what);
        addRow(0, "info", "", what, nowTime(), EventSource.system);
    }

    /// Asks vrcd-server to pair with Drop a Portal. The code to approve comes back in `dapNote`.
    void pairDap()
    {
        if (conn is null || connected.peek == false || dap.peek != DapState.unpaired)
            return;
        dapRequestId = newRequestId("pair");
        conn.sendDapPairStart(dapRequestId);
        batch(() {
            dap.set(DapState.pairing);
            dapNote.set("");
        });
    }

    /// Cancels the pairing under way.
    void cancelDap()
    {
        if (conn is null || connected.peek == false || dap.peek != DapState.pairing)
            return;
        conn.sendDapPairCancel();
        // Before the code arrives vrcd-server may have no pairing to cancel, and then nothing answers.
        if (dapNote.peek.length == 0)
            dap.set(DapState.unpaired);
    }

    /// Puts fake notification `action` from the debug catalogue at the end of the inbox, as an arrival lands.
    void addFake(string action)
    {
        if (fakes == false)
            return;
        NotificationInfo info = buildFakeNotification(action, ++fakeSequence);
        if (info.id.length == 0)
            return;
        notes ~= InboxEntry(info);
        publishInbox();
    }

    /// Takes every fake out of the inbox, leaving the real notifications.
    void clearFakes()
    {
        InboxEntry[] kept;
        foreach (ref InboxEntry e; notes)
            if (isDebugNotification(e.info.id) == false)
                kept ~= e;
        if (kept.length == notes.length)
            return;
        notes = kept;
        publishInbox();
    }

    /// Marks every inbox entry seen.
    void markInboxSeen()
    {
        bool any;
        foreach (ref InboxEntry e; notes)
        {
            any |= e.seen == false;
            e.seen = true;
        }
        if (any)
            publishInbox();
    }

    /// Sends `act` for notification `id`, then drops the row when `drop` or marks it pending.
    private void send(NotificationAction act, string id, bool drop)
    {
        // A fake never reaches VRChat and is answered here, as a success would be.
        if (fakes && isDebugNotification(id))
        {
            removeNote(id);
            publishInbox();
            return;
        }
        if (conn is null || connected.peek == false)
            return;
        conn.sendNotificationAction(act);
        if (drop)
            removeNote(id);
        else
            foreach (ref InboxEntry e; notes)
                if (e.info.id == id)
                    e.pending = true;
        publishInbox();
    }

    /// Publishes `notes` into `inbox`.
    private void publishInbox()
    {
        inbox.set(notes.dup);
        inboxDirty = false;
    }

    /// Index of notification `id` in `notes`, or -1.
    private ptrdiff_t noteIndex(string id)
    {
        foreach (size_t i, ref InboxEntry e; notes)
            if (e.info.id == id)
                return i;
        return -1;
    }

    /// Drops notification `id` from `notes`.
    private void removeNote(string id)
    {
        ptrdiff_t i = noteIndex(id);
        if (i < 0)
            return;
        notes = notes[0 .. i] ~ notes[i + 1 .. $];
        inboxDirty = true;
    }

    /// Replaces `notes` with `list`, keeping what is known about entries still in it.
    private void replaceNotes(NotificationInfo[] list)
    {
        InboxEntry[] fresh;
        foreach (ref NotificationInfo info; list)
        {
            InboxEntry e = InboxEntry(info);
            ptrdiff_t i = noteIndex(info.id);
            if (i >= 0)
            {
                e.revision = notes[i].revision + (notes[i].info != info);
                e.pending = notes[i].pending;
                e.seen = notes[i].seen;
            }
            fresh ~= e;
        }
        if (fakes)
            foreach (ref InboxEntry e; notes)
                if (isDebugNotification(e.info.id))
                    fresh ~= e;
        notes = fresh;
        inboxDirty = true;
    }

    /// Folds live event `eventType` into the inbox, `user` naming a sender the payload leaves out.
    private void applyNotification(string eventType, JSONValue msg, string user, string receivedAt)
    {
        NotificationInfo info;
        string[] removed;
        final switch (applyNotificationEvent(eventType, msg, user, receivedAt, info, removed))
        {
        case NotificationChange.none:
            return;
        case NotificationChange.added:
            if (noteIndex(info.id) < 0)
                notes ~= InboxEntry(info);
            // A new announcement replaces the one held for its group.
            if (info.notificationType == "group.announcement")
            {
                postCache.forget(info.senderUserId);
                groupsLanded.set(groupsLanded.peek + 1);
            }
            break;
        case NotificationChange.updated:
            ptrdiff_t i = noteIndex(info.id);
            if (i < 0)
                return;
            mergeNotificationUpdate(notes[i].info, info);
            notes[i].revision++;
            break;
        case NotificationChange.removed:
            foreach (string id; removed)
                removeNote(id);
            break;
        }
        inboxDirty = true;
    }

    /// Applies what the threads posted since the last frame.
    void pump()
    {
        string[] lines = queue.drain();
        batch(() {
            reconcile();
            pollJoin();
            foreach (string line; lines)
            {
                try
                    apply(parseJSON(line));
                catch (Exception ex)
                    logWarning("link: bad message: %s", ex.msg);
            }
            if (feedDirty)
            {
                feed.set(newestFirst());
                feedDirty = false;
            }
            if (inboxDirty)
                publishInbox();
            // A pass that throws broadcasts nothing, and a button stuck busy is worse than another press.
            if (friendsRefreshing.peek && MonoTime.currTime >= refreshDeadline)
            {
                logWarning("link: friends refresh: no roster within %s", REFRESH_DEADLINE);
                friendsRefreshing.set(false);
            }
            LogLine[] fresh;
            if (logs && logs.takeIfNewer(logSeen, fresh))
                log.set(fresh);
        });
        if (prefsDirty && MonoTime.currTime - prefsEdited >= PREFS_DELAY)
            flushPrefs();
    }

    /// Follows the network thread's connection state.
    private void reconcile()
    {
        final switch (queue.getConnectionState())
        {
        case ConnectionState.connecting:
            break;
        case ConnectionState.connected:
            if (connected.peek == false)
            {
                connected.set(true);
                serverStatus.set("Connected");
                protocol.set(conn ? conn.serverVersion : 0);
                // The connection asks for the lists on its own.
                if (protocol.peek >= PROTOCOL_MODERATION)
                    moderationsLoading.set(true);
                if (protocol.peek >= PROTOCOL_GROUPS)
                    groupsLoading.set(true);
                // Anything may have changed while the link was down.
                foreach (size_t i; 0 .. INV_SECTIONS)
                    editShelf(cast(InvSection) i, (ref Shelf sh) { sh.stale = sh.loaded; });
            }
            break;
        case ConnectionState.failed:
            string err = queue.getConnectError();
            dropOlder();
            if (connected.peek)
                dropRequests();
            connected.set(false);
            serverStatus.set(err.length > 0 ? "Failed to connect: " ~ err : "Failed to connect");
            break;
        case ConnectionState.disconnected:
            if (connected.peek)
            {
                dropRequests();
                connected.set(false);
                serverStatus.set("Disconnected");
            }
            dropOlder();
            break;
        }
    }

    /// Forgets requests whose replies went with the link, keeping the profiles that landed.
    private void dropRequests()
    {
        friendsRefreshing.set(false);
        moderationsLoading.set(false);
        moderating.set("");
        groupsLoading.set(false);
        rulesSaving.set(false);
        profileSaving.set(false);
        noteSaving.set(false);
        groupActing.set("");
        adminActing.set("");
        groupCache.dropUnresolved();
        postCache.dropUnresolved();
        adminCache.dropUnresolved();
        groupsLanded.set(groupsLanded.peek + 1);
        if (invitePending)
        {
            invitePending = false;
            joinOutcome.set("");
        }
        profileCache.dropUnresolved();
        profilesLanded.set(profilesLanded.peek + 1);
        historyCache.dropUnresolved();
        historiesLanded.set(historiesLanded.peek + 1);
        faceCache.dropUnresolved();
        facesLanded.set(facesLanded.peek + 1);
        foreach (size_t i; 0 .. INV_SECTIONS)
            editShelf(cast(InvSection) i, (ref Shelf sh) {
                sh.loading = false;
                sh.exclusiveLoading = false;
            });
        stuffActing.set("");
        uploading.set(false);
        // Only a fresh `dap_status` says where pairing stands now.
        dap.set(DapState.unknown);
        dapNote.set("");
    }

    /// Applies one server or log watcher message.
    private void apply(JSONValue msg)
    {
        string type;
        if (const(JSONValue)* v = "type" in msg)
            type = v.str;

        switch (type)
        {
        case "event":
            long id;
            if (const(JSONValue)* v = "id" in msg)
                id = v.integer;
            if (id > cursor)
                cursor = id;
            string eventType, receivedAt, user, detail;
            if (const(JSONValue)* v = "event_type" in msg)
                eventType = v.str;
            if (const(JSONValue)* v = "received_at" in msg)
                receivedAt = v.str;
            extractEventFields(eventType, msg, user, detail);
            addRow(id, eventType, user, detail, shortTime(receivedAt), EventSource.server, isSelfEvent(eventType, msg),
                eventContentText(msg));
            InvSection changed;
            if (eventType == "content-refresh" && refreshedSection(msg, changed))
                editShelf(changed, (ref Shelf sh) { sh.stale = sh.loaded; });
            if (caughtUp.peek)
            {
                dispatchNotification(eventType, user, detail, saved);
                // Live only: the backlog would bring back notifications answered long ago.
                applyNotification(eventType, msg, user, receivedAt);
                noteJoining(eventType, msg, user);
            }
            break;

        case "event_older":
            // Comes newest first, held until the page ends so the rows land in one go.
            if (fetchingOlder.peek == false)
                break;
            long id;
            if (const(JSONValue)* v = "id" in msg)
                id = v.integer;
            string eventType, receivedAt, user, detail;
            if (const(JSONValue)* v = "event_type" in msg)
                eventType = v.str;
            if (const(JSONValue)* v = "received_at" in msg)
                receivedAt = v.str;
            extractEventFields(eventType, msg, user, detail);
            olderPage ~= makeRow(id, eventType, user, detail, shortTime(receivedAt), EventSource.server,
                isSelfEvent(eventType, msg), eventContentText(msg));
            break;

        case "older_fetched":
            if (fetchingOlder.peek == false)
                break;
            FeedRow[] page;
            foreach_reverse (ref FeedRow r; olderPage)
            {
                if (r.id in seen)
                    continue;
                seen[r.id] = true;
                page ~= r;
            }
            if (page.length > 0)
            {
                foreach_reverse (ref FeedRow r; page)
                    r.seq = olderSeq--;
                rows = page ~ rows;
                feedDirty = true;
            }
            noOlder.set(olderPage.length == 0);
            dropOlder();
            break;

        case "notifications":
            if (const(JSONValue)* v = "error" in msg)
            {
                addRow(0, "error", "", "Inbox: " ~ v.str, nowTime(), EventSource.system);
                break;
            }
            replaceNotes(parseNotificationsMessage(msg));
            break;

        case "notification_action_result":
            string id, err;
            if (const(JSONValue)* v = "notification_id" in msg)
                id = v.str;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            const(JSONValue)* ok = "success" in msg;
            if (ok && ok.type == JSONType.true_)
                removeNote(id);
            else if (noteIndex(id) >= 0)
            {
                // A hide already dropped its row, so only an answer the row waits for is reported.
                notes[noteIndex(id)].pending = false;
                inboxDirty = true;
                addRow(0, "error", "", "Notification action failed: " ~ err, nowTime(), EventSource.system);
            }
            break;

        case "files", "prints", "inventory", "upload_image_result", "upload_print_result", "delete_file_result",
            "delete_print_result", "set_user_icon_result", "inventory_action_result":
            applyStuff(type, msg);
            break;

        case "moderations":
            moderationsLoading.set(false);
            if (const(JSONValue)* v = "error" in msg)
            {
                moderationsError.set(v.str);
                break;
            }
            muted.set(moderationList(msg, "muted"));
            blocked.set(moderationList(msg, "blocked"));
            moderationsLoaded.set(true);
            moderationsError.set("");
            break;

        case "moderate_result":
        case "unfriend_result":
        case "friend_request_result":
            string action = type == "unfriend_result" ? "unfriend" : "";
            string userId, name, err;
            if (const(JSONValue)* v = "action" in msg)
                action = v.str;
            if (type == "friend_request_result")
                action = action == "cancel" ? "cancel_friend_request" : "friend_request";
            if (const(JSONValue)* v = "user_id" in msg)
                userId = v.str;
            if (const(JSONValue)* v = "display_name" in msg)
                name = v.str;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            if (name.length == 0)
                name = userId;
            const(JSONValue)* ok = "success" in msg;
            moderating.set("");
            // The pane draws its button from the profile's request status, which is now in doubt either way.
            if (type == "friend_request_result" && userId.length > 0)
            {
                profileCache.forget(userId);
                profilesLanded.set(profilesLanded.peek + 1);
            }
            if (ok && ok.type == JSONType.true_)
            {
                moderationOutcome.set(moderationDone(action, name));
                addRow(0, "system", name, moderationWord(action, true), nowTime(), EventSource.system);
            }
            else
            {
                string why = moderationWord(action, false) ~ " failed: " ~ (err.length > 0 ? err : "refused");
                moderationOutcome.set(why);
                addRow(0, "error", name, why, nowTime(), EventSource.system);
            }
            break;

        case "promotions":
            string requestId, err;
            if (const(JSONValue)* v = "request_id" in msg)
                if (v.type == JSONType.string)
                    requestId = v.str;
            if (const(JSONValue)* v = "error" in msg)
                err = v.type == JSONType.string ? v.str : "refused";
            // An older server sends no ID, so any answer during a save counts as ours.
            bool ours = rulesSaving.peek && (protocol.peek < PROTOCOL_PROMOTION_IDS || requestId == rulesRequestId);
            rules.set(parsePromotionsMessage(msg));
            rulesLoaded.set(true);
            // Bumped first, so a pane waiting on the save never reads it as refused.
            if (ours && err.length == 0)
                rulesSaved.set(rulesSaved.peek + 1);
            if (ours || err.length > 0)
            {
                rulesSaving.set(false);
                rulesError.set(err);
            }
            break;

        case "groups":
            groupsLoading.set(false);
            if (const(JSONValue)* v = "error" in msg)
            {
                groupsError.set(v.type == JSONType.string ? v.str : "Unknown error");
                break;
            }
            groups.set(groupList(msg));
            groupsLoaded.set(true);
            groupsError.set("");
            break;

        case "group":
            string groupId, err;
            if (const(JSONValue)* v = "group_id" in msg)
                groupId = v.str;
            if (groupId.length == 0)
                break;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            const(JSONValue)* ok = "success" in msg;
            const(JSONValue)* page = "group" in msg;
            if (ok && ok.type == JSONType.true_ && page)
                groupCache.store(groupId, parseGroupProfile(*page));
            else
                groupCache.storeFailure(groupId, err.length > 0 ? err : "Group unavailable");
            groupsLanded.set(groupsLanded.peek + 1);
            break;

        case "user_history":
            string userId, err;
            if (const(JSONValue)* v = "user_id" in msg)
                userId = v.str;
            if (userId.length == 0)
                break;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            const(JSONValue)* ok = "success" in msg;
            const(JSONValue)* found = "history" in msg;
            if (ok && ok.type == JSONType.true_ && found)
                historyCache.store(userId, parseUserHistory(*found));
            else
                historyCache.storeFailure(userId, err.length > 0 ? err : "History unavailable");
            historiesLanded.set(historiesLanded.peek + 1);
            break;

        case "group_announcement":
            string groupId, err;
            if (const(JSONValue)* v = "group_id" in msg)
                groupId = v.str;
            if (groupId.length == 0)
                break;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            const(JSONValue)* ok = "success" in msg;
            const(JSONValue)* post = "announcement" in msg;
            if (ok && ok.type == JSONType.true_ && post)
                postCache.store(groupId, parseGroupAnnouncement(*post));
            else
                postCache.storeFailure(groupId, err.length > 0 ? err : "Announcement unavailable");
            groupsLanded.set(groupsLanded.peek + 1);
            break;

        case "group_action_result":
            string action, groupId, name, membership, err;
            if (const(JSONValue)* v = "action" in msg)
                action = v.str;
            if (const(JSONValue)* v = "group_id" in msg)
                groupId = v.str;
            if (const(JSONValue)* v = "name" in msg)
                name = v.str;
            if (const(JSONValue)* v = "membership_status" in msg)
                membership = v.str;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            if (name.length == 0)
                name = groupId;
            const(JSONValue)* ok = "success" in msg;
            groupActing.set("");
            if (ok && ok.type == JSONType.true_)
            {
                // The held page describes the membership as it was.
                groupCache.forget(groupId);
                groupsLanded.set(groupsLanded.peek + 1);
                string done = groupActionLabel(action, membership);
                groupOutcome.set(done);
                addRow(0, "system", name, done, nowTime(), EventSource.system);
            }
            else
            {
                string why = "Group " ~ action ~ " failed: " ~ (err.length > 0 ? err : "refused");
                groupOutcome.set(why);
                addRow(0, "error", name, why, nowTime(), EventSource.system);
            }
            break;

        case "group_admin":
            string groupId, list, query, err;
            long offset;
            if (const(JSONValue)* v = "group_id" in msg)
                groupId = v.str;
            if (groupId.length == 0)
                break;
            if (const(JSONValue)* v = "list" in msg)
                list = v.str;
            if (const(JSONValue)* v = "query" in msg)
                query = v.str;
            if (const(JSONValue)* v = "offset" in msg)
                if (v.type == JSONType.integer)
                    offset = v.integer;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            string key = groupAdminKey(groupId, list, offset, query);
            const(JSONValue)* ok = "success" in msg;
            if (ok && ok.type == JSONType.true_)
                adminCache.store(key, parseGroupAdminPage(msg));
            else
                adminCache.storeFailure(key, err.length > 0 ? err : "List unavailable");
            groupsLanded.set(groupsLanded.peek + 1);
            break;

        case "group_admin_result":
            string action, groupId, name, err;
            if (const(JSONValue)* v = "action" in msg)
                action = v.str;
            if (const(JSONValue)* v = "group_id" in msg)
                groupId = v.str;
            if (const(JSONValue)* v = "name" in msg)
                name = v.str;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            if (name.length == 0)
                name = groupId;
            const(JSONValue)* ok = "success" in msg;
            adminActing.set("");
            if (ok && ok.type == JSONType.true_)
            {
                // Every held page may show who just moved.
                adminCache = GroupAdminCache.init;
                groupsLanded.set(groupsLanded.peek + 1);
                string done = groupAdminLabel(action);
                adminOutcome.set(done);
                addRow(0, "system", name, done, nowTime(), EventSource.system);
            }
            else
            {
                string why = "Group " ~ action ~ " failed: " ~ (err.length > 0 ? err : "refused");
                adminOutcome.set(why);
                addRow(0, "error", name, why, nowTime(), EventSource.system);
            }
            break;

        case "user":
            string userId, err;
            if (const(JSONValue)* v = "user_id" in msg)
                userId = v.str;
            if (userId.length == 0)
                break;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            const(JSONValue)* ok = "success" in msg;
            const(JSONValue)* user = "user" in msg;
            if (ok && ok.type == JSONType.true_ && user)
            {
                JSONValue u = *user;
                profileCache.store(userId, parseUserProfile(u));
            }
            else
                // Kept like an answer, or a refused ID is asked for again on every redraw.
                profileCache.storeFailure(userId, err.length > 0 ? err : "Profile unavailable");
            profilesLanded.set(profilesLanded.peek + 1);
            break;

        case "image":
            string fileId;
            long fileVersion = 1;
            int size;
            if (const(JSONValue)* v = "file_id" in msg)
                fileId = v.str;
            if (const(JSONValue)* v = "version" in msg)
                fileVersion = v.integer;
            if (const(JSONValue)* v = "size" in msg)
                size = cast(int) v.integer;
            string key = faceKey(fileId, fileVersion, size);
            if (faceCache.isWaiting(key) == false)
                break;
            const(JSONValue)* ok = "success" in msg;
            const(JSONValue)* data = "data_base64" in msg;
            bool kept;
            if (ok && ok.type == JSONType.true_ && data)
            {
                try
                {
                    ubyte[] bytes = Base64.decode(data.str);
                    Image img = decodeImage(bytes);
                    imageDisk.store(key, bytes);
                    kept = faceCache.store(key, img);
                    if (kept && key == originalKey)
                        originalBytes = bytes;
                }
                catch (Exception ex)
                    logWarning("images: %s: %s", key, ex.msg);
            }
            if (kept == false)
                faceCache.storeFailure(key);
            facesLanded.set(facesLanded.peek + 1);
            break;

        case "join_instance_result":
            invitePending = false;
            string err;
            if (const(JSONValue)* v = "error" in msg)
                err = v.str;
            const(JSONValue)* ok = "success" in msg;
            joined(ok && ok.type == JSONType.true_ ? "Invite sent, check your VRChat invites"
                : "Self-invite failed: " ~ (err.length > 0 ? err : "refused"));
            break;

        case "caught_up":
            long lastId;
            if (const(JSONValue)* v = "last_id" in msg)
                lastId = v.integer;
            if (lastId > cursor)
                cursor = lastId;
            if (const(JSONValue)* v = "epoch" in msg)
                if (v.type == JSONType.integer)
                    epoch = v.integer;
            saveCursor();
            addRow(0, "system", "", "Caught up to event #" ~ lastId.to!string, nowTime(), EventSource.system);
            caughtUp.set(true);
            if (watcher && replayPath.length > 0)
            {
                watcher.start();
                replayPath = null;
            }
            askStats();
            break;

        case "events_reset":
            long reset;
            if (const(JSONValue)* v = "epoch" in msg)
                if (v.type == JSONType.integer)
                    reset = v.integer;
            rows = null;
            seen = null;
            feedDirty = true;
            cursor = 0;
            epoch = reset;
            saveCursor();
            caughtUp.set(false);
            dropOlder();
            noOlder.set(false);
            if (conn)
                conn.catchUp(0, reset);
            break;

        case "status":
            if (const(JSONValue)* up = "vrchat_connected" in msg)
            {
                string err;
                if (const(JSONValue)* v = "vrchat_last_error" in msg)
                    err = v.str;
                vrchatStatus.set(up.boolean ? "Connected"
                    : err.length > 0 ? "Disconnected (" ~ err ~ ")" : "Disconnected");
            }
            long remaining = -1, max = -1;
            if (const(JSONValue)* v = "ratelimit_remaining" in msg)
                remaining = v.integer;
            if (const(JSONValue)* v = "ratelimit_max" in msg)
                max = v.integer;
            if (remaining >= 0 && max > 0)
                rateLimit.set(format("%d of %d calls left", remaining, max));
            break;

        case "stats":
            long events, worlds, size;
            if (const(JSONValue)* v = "event_count" in msg)
                events = v.integer;
            if (const(JSONValue)* v = "world_cache_count" in msg)
                worlds = v.integer;
            if (const(JSONValue)* v = "db_size_bytes" in msg)
                size = v.integer;
            stats.set(format("%d events, %d worlds cached, %.1f MiB", events, worlds, size / 1048576.0));
            break;

        case "friends":
            roster.set(parseFriendsMessage(msg));
            // Only a re-read answers REFRESH, any friend moving sends a roster too. Another front-end's will do.
            if (const(JSONValue)* v = "reseeded" in msg)
                if (v.type == JSONType.true_)
                {
                    friendsRefreshing.set(false);
                    friendsRefreshNote.set("");
                }
            break;

        case "friends_refresh":
            bool started;
            if (const(JSONValue)* v = "started" in msg)
                started = v.type == JSONType.true_;
            if (started)
                break;
            // Turned away by the debounce, with the roster sent alongside.
            friendsRefreshing.set(false);
            friendsRefreshNote.set("vrcd-server re-read the list under a minute ago");
            break;

        case "self":
            if (const(JSONValue)* v = "id" in msg)
                if (v.type == JSONType.string)
                    selfId.set(v.str);
            if (const(JSONValue)* v = "displayName" in msg)
                if (v.type == JSONType.string)
                {
                    selfName.set(v.str);
                    nameFromSelf(v.str);
                }
            if (const(JSONValue)* v = "status" in msg)
                selfStatus.set(v.str);
            if (const(JSONValue)* v = "statusDescription" in msg)
                selfDescription.set(v.str);
            if (const(JSONValue)* v = "pronouns" in msg)
                if (v.type == JSONType.string)
                    selfPronouns.set(v.str);
            if (const(JSONValue)* v = "bio" in msg)
                if (v.type == JSONType.string)
                    selfBio.set(v.str);
            if (const(JSONValue)* v = "bioLinks" in msg)
                if (v.type == JSONType.array)
                {
                    string[] links;
                    foreach (ref const(JSONValue) l; v.array)
                        if (l.type == JSONType.string && l.str.length > 0)
                            links ~= l.str;
                    selfLinks.set(links);
                }
            if (const(JSONValue)* v = "imageFileId" in msg)
                if (v.type == JSONType.string)
                {
                    long version_;
                    if (const(JSONValue)* n = "imageVersion" in msg)
                        if (n.type == JSONType.integer)
                            version_ = n.integer;
                    selfPicture.set(Picture(v.str, version_));
                }
            if (const(JSONValue)* v = "lastLocation" in msg)
                if (v.type == JSONType.string)
                    selfLastPlace.set(v.str);
            if (const(JSONValue)* v = "lastWorldName" in msg)
                if (v.type == JSONType.string)
                    selfLastWorld.set(v.str);
            break;

        case "set_status_result":
            // A success is followed by a self snapshot carrying the change.
            string why;
            if (const(JSONValue)* v = "success" in msg)
                if (v.type != JSONType.true_)
                    why = "Refused";
            if (const(JSONValue)* v = "error" in msg)
                if (v.type == JSONType.string)
                    why = v.str;
            statusPending.set(false);
            statusError.set(why);
            break;

        case "set_profile_result":
            string why;
            if (const(JSONValue)* v = "success" in msg)
                if (v.type != JSONType.true_)
                    why = "Refused";
            if (const(JSONValue)* v = "error" in msg)
                if (v.type == JSONType.string)
                    why = v.str;
            // A cleared field is empty in the self snapshot, so only a fresh fetch says what VRChat has now.
            if (why.length == 0)
            {
                profileCache.forget(selfId.peek);
                profilesLanded.set(profilesLanded.peek + 1);
                profileSaved.set(profileSaved.peek + 1);
            }
            profileSaving.set(false);
            profileError.set(why);
            break;

        case "set_note_result":
            string why;
            if (const(JSONValue)* v = "success" in msg)
                if (v.type != JSONType.true_)
                    why = "Refused";
            if (const(JSONValue)* v = "error" in msg)
                if (v.type == JSONType.string)
                    why = v.str;
            if (why.length == 0)
                noteSaved.set(noteSaved.peek + 1);
            noteSaving.set(false);
            noteError.set(why);
            break;

        case "user_note":
            string userId, note;
            if (const(JSONValue)* v = "user_id" in msg)
                if (v.type == JSONType.string)
                    userId = v.str;
            if (const(JSONValue)* v = "note" in msg)
                if (v.type == JSONType.string)
                    note = v.str;
            if (UserProfile* p = profileCache.held(userId))
            {
                p.note = note;
                profilesLanded.set(profilesLanded.peek + 1);
            }
            break;

        case "error":
            string err;
            if (const(JSONValue)* v = "message" in msg)
                err = v.str;
            string failedId;
            if (const(JSONValue)* v = "request_id" in msg)
                if (v.type == JSONType.string)
                    failedId = v.str;
            // An older server does not say which request failed, so every pending one is taken to have.
            bool failed(string id)
            {
                return protocol.peek < PROTOCOL_REQUEST_IDS || failedId == id;
            }
            // Refusals made before VRChat is asked come back as plain errors.
            if (statusPending.peek && failed(statusRequestId))
            {
                statusPending.set(false);
                statusError.set(err.length > 0 ? err : "Refused");
            }
            // The error row below already reports it.
            if (invitePending && failed(inviteRequestId))
            {
                invitePending = false;
                joinOutcome.set("Self-invite failed: " ~ (err.length > 0 ? err : "refused"));
            }
            // vrcd-server may have no Drop a Portal set up.
            if (dap.peek == DapState.pairing && dapNote.peek.length == 0 && failed(dapRequestId))
                dap.set(DapState.unpaired);
            addRow(0, "error", "", err, nowTime(), EventSource.system);
            break;

        case "auth_request":
            AuthPrompt p;
            p.kind = AuthKind.credentials;
            p.serial = ++prompts;
            if (const(JSONValue)* v = "kind" in msg)
                if (v.str == "two_factor")
                    p.kind = AuthKind.twoFactor;
            if (const(JSONValue)* v = "method" in msg)
                p.method = v.str;
            if (const(JSONValue)* v = "error" in msg)
                p.error = v.str;
            auth.set(p);
            break;

        case "auth_cancelled":
            // The server gave up waiting and asks again, so an answer typed now would go nowhere.
            auth.set(AuthPrompt.init);
            addRow(0, "info", "", "VRChat sign-in timed out, vrcd-server is asking again", nowTime(),
                EventSource.system);
            break;

        case "dap_status":
            // State on connect, not news, so no feed row.
            string name;
            if (const(JSONValue)* v = "username" in msg)
                name = v.str;
            const(JSONValue)* paired = "paired" in msg;
            bool on = paired && paired.type == JSONType.true_;
            dap.set(on ? DapState.paired : DapState.unpaired);
            dapNote.set(on ? name : "");
            break;

        case "dap_pair_request":
            string code, url;
            if (const(JSONValue)* v = "user_code" in msg)
                code = v.str;
            if (const(JSONValue)* v = "verification_uri" in msg)
                url = v.str;
            if (url.length > 0)
                openBrowser(url);
            dap.set(DapState.pairing);
            dapNote.set(code.length > 0 ? code : "?");
            addRow(0, "dap-pair-code", "", "Code: " ~ code ~ " (approve in browser)", nowTime(),
                EventSource.dropaportal);
            break;

        case "dap_pair_complete":
            string name;
            if (const(JSONValue)* v = "username" in msg)
                name = v.str;
            dap.set(DapState.paired);
            dapNote.set(name);
            addRow(0, "dap-login-ok", "", name.length > 0 ? "Paired as " ~ name : "Paired", nowTime(),
                EventSource.dropaportal);
            break;

        case "dap_pair_error":
        case "dap_login_error":
            string detail;
            if (const(JSONValue)* v = "detail" in msg)
                detail = v.str;
            if (detail.length == 0)
                detail = type == "dap_pair_error" ? "Pairing failed" : "Drop a Portal session expired";
            dap.set(DapState.unpaired);
            dapNote.set("");
            addRow(0, type == "dap_pair_error" ? "dap-error" : "dap-login-error", "", detail, nowTime(),
                EventSource.dropaportal);
            break;

        case "log-event":
            applyLogEvent(msg);
            break;

        default:
            logTrace("link: unhandled %s", type);
        }
    }

    /// Applies a local log watcher event.
    private void applyLogEvent(JSONValue msg)
    {
        string type, user, detail;
        if (const(JSONValue)* v = "event_type" in msg)
            type = v.str;
        if (const(JSONValue)* v = "display_name" in msg)
            user = v.str;
        switch (type)
        {
        case "location-change":
            if (const(JSONValue)* v = "location" in msg)
                location.set(v.str);
            return;
        case "photo-taken":
            if (const(JSONValue)* v = "path" in msg)
                detail = v.str;
            break;
        case "url-video", "url-string", "url-image":
            if (const(JSONValue)* v = "url" in msg)
                detail = v.str;
            break;
        default:
        }
        addRow(0, type, user, detail, nowTime(), EventSource.local);
        if (user != selfName.peek)
            dispatchNotification(type, user, detail, saved);
    }

    /// Adds a player-joining row and alert when event `msg` of `eventType` has `user` travelling to your instance.
    /// vrcd-server sends friend-traveling for that, older ones a friend-location of "traveling".
    private void noteJoining(string eventType, JSONValue msg, string user)
    {
        string here = location.peek;
        if (here.length == 0 || (eventType != "friend-traveling" && eventType != "friend-location"))
            return;
        JSONValue c = eventContent(eventContentText(msg));
        if (c.type != JSONType.object)
            return;
        string at, to;
        if (const(JSONValue)* v = "location" in c)
            if (v.type == JSONType.string)
                at = v.str;
        if (const(JSONValue)* v = "travelingToLocation" in c)
            if (v.type == JSONType.string)
                to = v.str;
        if ((eventType == "friend-location" && at != "traveling") || to != here)
            return;
        addRow(0, "player-joining", user, "", nowTime(), EventSource.local);
        dispatchNotification("player-joining", user, "", saved);
    }

    /// Appends a feed row, skipping server events already held and dropping the oldest past the cap.
    private void addRow(long id, string eventType, string user, string detail, string time, EventSource source,
        bool self = false, string content = null)
    {
        if (id > 0)
        {
            if (id in seen)
                return;
            seen[id] = true;
        }
        if (rows.length >= FEED_CAPACITY)
        {
            if (rows[0].id > 0)
                seen.remove(rows[0].id);
            rows = rows[1 .. $];
        }
        rows ~= makeRow(id, eventType, user, detail, time, source, self, content);
        feedDirty = true;
    }

    /// Feed row for an event of `eventType`, with the next key. `self` when it is about the signed-in account.
    private FeedRow makeRow(long id, string eventType, string user, string detail, string time, EventSource source,
        bool self, string content)
    {
        size_t index = feedEventIndex(eventType);
        string label = index < feedEventLabels.length ? feedEventLabels[index] : eventType;
        string status;
        JSONValue c = eventType == "status-change" ? eventContent(content) : JSONValue.init;
        if (c.type == JSONType.object)
            if (const(JSONValue)* v = "currentStatus" in c)
                if (v.type == JSONType.string)
                    status = v.str;
        return FeedRow(nextSeq++, id, index, self, label, user, detail, time, source, content, status);
    }

    /// Feed rows, newest first, as a new array.
    private FeedRow[] newestFirst()
    {
        FeedRow[] r = new FeedRow[rows.length];
        foreach (size_t i, ref FeedRow row; rows)
            r[$ - 1 - i] = row;
        return r;
    }

    /// Starts a log watcher on `queue`. A replay waits for the first catch-up, the feed is in arrival order.
    private void startWatcher()
    {
        watcher = new LogWatcher(queue, wakeType);
        watcher.writeMetadata = saved.insertPictureMetadata;
        if (replayPath.length == 0)
            watcher.start();
        else
            watcher.setReplay(replayPath);
    }

    /// Stops the log watcher, if any.
    private void stopWatcher()
    {
        if (watcher is null)
            return;
        watcher.stop();
        watcher.join();
        watcher = null;
    }

    /// Starts the network thread, and the embedded server when the profile has one.
    private bool startLink(long sinceId)
    {
        Profile prof = saved.active();
        Stream embeddedStream;
        if (prof.embeddedServer)
        {
            embedded = new EmbeddedServer();
            string[] extra;
            if (mockScenario.length > 0)
                extra = ["--mock", mockScenario];
            embeddedStream = embedded.start(prof.serverPath, false, prof.serverListen, prof.baseDir, extra);
            if (embeddedStream is null)
            {
                serverStatus.set(embedded.lastError());
                embedded = null;
                return false;
            }
        }
        serverStatus.set(prof.embeddedServer ? "Starting server..." : "Connecting...");

        conn = new ServerConnection(prof.host, prof.port, prof.secret, prof.useTls, prof.tlsSkipVerify,
            prof.tlsClientCert, prof.tlsClientKey, prof.tlsCaCert);
        if (embeddedStream)
            conn.setEmbeddedStream(embeddedStream);

        ServerConnection c = conn;
        MessageQueue q = queue;
        uint wake = wakeType;
        long fromEpoch = epoch;
        netThread = new Thread({ c.connectAndRun(q, wake, sinceId, fromEpoch); });
        netThread.isDaemon = true;
        netThread.start();
        return true;
    }

    /// Tears the link down, including a server this link started.
    private void stopLink()
    {
        // Shut the stream first so the blocked receive returns, then join
        // before freeing, since with TLS the thread is inside OpenSSL.
        if (conn)
            conn.close();
        if (netThread)
        {
            netThread.join();
            netThread = null;
        }
        if (conn)
            conn.dispose();
        conn = null;
        // After the reader: stop() lets the server flush its VRChat session.
        if (embedded)
        {
            embedded.stop();
            embedded = null;
        }
        connected.set(false);
        serverStatus.set("Disconnected");
        auth.set(AuthPrompt.init);
        protocol.set(0);
        dap.set(DapState.unknown);
        dapNote.set("");
    }
}

/// Name of profile `p`: its own, or where its server runs.
private string nameOf(ref const(Profile) p)
{
    import std.path : baseName;

    if (p.name.length > 0)
        return p.name;
    if (p.embeddedServer)
        return p.baseDir.length > 0 ? "This computer, " ~ baseName(p.baseDir) : "This computer";
    return format("%s:%d", p.host, p.port);
}

/// ISO 8601 `iso` as local "MM-DD HH:MM:SS", or as given when it does not parse.
private string shortTime(string iso)
{
    import std.datetime : SysTime;

    if (iso.length == 0)
        return "";
    try
        return stamp(SysTime.fromISOExtString(iso).toLocalTime());
    catch (Exception)
        return iso.length >= 19 ? iso[0 .. 19] : iso;
}

/// Current local time as "MM-DD HH:MM:SS".
private string nowTime()
{
    try
        return stamp(clockNow());
    catch (Exception)
        return "";
}

/// `t` as "MM-DD HH:MM:SS".
private string stamp(T)(T t)
{
    return format("%02d-%02d %02d:%02d:%02d", t.month, t.day, t.hour, t.minute, t.second);
}

/// True if `list` holds `userId`.
private bool holds(const(ModerationEntry)[] list, string userId)
{
    foreach (ref const(ModerationEntry) e; list)
        if (e.userId == userId)
            return true;
    return false;
}

/// Entries of list `key` in `moderations` message `msg`, sorted by name ignoring case.
private ModerationEntry[] moderationList(ref const(JSONValue) msg, string key)
{
    import std.algorithm.sorting : sort;
    import std.uni : icmp;

    ModerationEntry[] list;
    if (const(JSONValue)* arr = key in msg)
        if (arr.type == JSONType.array)
            foreach (ref const(JSONValue) e; arr.array)
            {
                ModerationEntry m;
                if (const(JSONValue)* v = "user_id" in e)
                    m.userId = v.str;
                if (const(JSONValue)* v = "display_name" in e)
                    if (v.type == JSONType.string)
                        m.displayName = v.str;
                if (m.userId.length > 0)
                    list ~= m;
            }
    sort!((a, b) => icmp(a.displayName, b.displayName) < 0)(list);
    return list;
}

// Entries without an ID are dropped, the rest sorted by name.
unittest
{
    JSONValue msg = parseJSON(`{"muted": [{"user_id": "usr_b", "display_name": "bee"},
        {"user_id": "usr_a", "display_name": "Ant"}, {"display_name": "nobody"}], "blocked": 3}`);
    ModerationEntry[] m = moderationList(msg, "muted");
    assert(m.length == 2 && m[0].userId == "usr_a" && m[1].displayName == "bee");
    assert(holds(m, "usr_b") && holds(m, "usr_c") == false);
    assert(moderationList(msg, "blocked") is null);
}

/// Feed word for moderation `action`, done or as asked.
private string moderationWord(string action, bool done)
{
    switch (action)
    {
    case "mute":                  return done ? "Muted" : "Mute";
    case "unmute":                return done ? "Unmuted" : "Unmute";
    case "block":                 return done ? "Blocked" : "Block";
    case "unblock":               return done ? "Unblocked" : "Unblock";
    case "unfriend":              return done ? "Unfriended" : "Unfriend";
    case "friend_request":        return done ? "Friend request sent" : "Friend request";
    case "cancel_friend_request": return done ? "Friend request cancelled" : "Cancel friend request";
    default:                      return done ? "Moderated" : "Moderation";
    }
}

/// What moderation `action` on `name` came to, as a sentence.
private string moderationDone(string action, string name)
{
    switch (action)
    {
    case "friend_request":        return "Friend request sent to " ~ name;
    case "cancel_friend_request": return "Friend request to " ~ name ~ " cancelled";
    default:                      return moderationWord(action, true) ~ " " ~ name;
    }
}

/// Groups in `groups` message `msg`, sorted by name ignoring case.
private GroupEntry[] groupList(ref const(JSONValue) msg)
{
    import std.algorithm.sorting : sort;
    import std.uni : icmp;

    GroupEntry[] list;
    if (const(JSONValue)* arr = "groups" in msg)
        if (arr.type == JSONType.array)
            foreach (ref const(JSONValue) g; arr.array)
            {
                GroupEntry e = parseGroupEntry(g);
                if (e.id.length > 0)
                    list ~= e;
            }
    sort!((a, b) => icmp(a.name, b.name) < 0)(list);
    return list;
}

// Entries without an ID are dropped, the rest sorted by name.
unittest
{
    JSONValue msg = parseJSON(`{"groups": [{"id": "grp_b", "name": "bay"}, {"name": "nowhere"},
        {"id": "grp_a", "name": "Anchor"}]}`);
    GroupEntry[] g = groupList(msg);
    assert(g.length == 2 && g[0].id == "grp_a" && g[1].name == "bay");
}

/// `set` with `rule` in place of the one sharing its ID, or added at the end.
PromotionRule[] withRule(PromotionRule[] set, PromotionRule rule)
{
    PromotionRule[] out_;
    bool found;
    foreach (ref PromotionRule r; set)
    {
        found = found || r.id == rule.id;
        out_ ~= r.id == rule.id ? rule : r;
    }
    return found ? out_ : out_ ~ rule;
}

/// `set` without rule `id`.
PromotionRule[] withoutRule(PromotionRule[] set, string id)
{
    PromotionRule[] out_;
    foreach (ref PromotionRule r; set)
        if (r.id != id)
            out_ ~= r;
    return out_;
}

/// True if the shared watch rule in `set` is on and holds `userId`.
private bool watching(PromotionRule[] set, string userId)
{
    import std.algorithm.searching : canFind;

    foreach (ref PromotionRule r; set)
        if (r.id == WATCH_RULE_ID)
            return r.enabled && canFind(r.users, userId);
    return false;
}

/// `set` with `userId` added to the shared watch rule and the rule turned on, or taken out when watched. The
/// rule goes with the last of them, since one with nobody in it matches anyone.
private PromotionRule[] watchToggled(PromotionRule[] set, string userId)
{
    import std.algorithm.searching : canFind;

    PromotionRule rule = PromotionRule(WATCH_RULE_ID, WATCH_RULE_NAME, true, [WATCH_RULE_EVENT], null, null,
        WATCH_RULE_COOLDOWN);
    foreach (ref PromotionRule r; set)
        if (r.id == WATCH_RULE_ID)
            rule = r;
    if (watching(set, userId))
    {
        string[] kept;
        foreach (string u; rule.users)
            if (u != userId)
                kept ~= u;
        if (kept.length == 0)
            return withoutRule(set, WATCH_RULE_ID);
        rule.users = kept;
        return withRule(set, rule);
    }
    if (canFind(rule.users, userId) == false)
        rule.users = rule.users ~ userId;
    rule.enabled = true;
    return withRule(set, rule);
}

// A rule replaces its namesake in place, and the watch rule comes and goes with the people in it.
unittest
{
    PromotionRule a = PromotionRule("a", "A", true, ["friend-add"]);
    PromotionRule b = PromotionRule("b", "B", true, ["friend-delete"]);
    PromotionRule a2 = PromotionRule("a", "A2", false, ["friend-add"]);
    assert(withRule([a, b], a2) == [a2, b]);
    assert(withRule([a], b) == [a, b]);
    assert(withoutRule([a, b], "a") == [b]);

    PromotionRule[] set = watchToggled([a], "usr_x");
    assert(set.length == 2 && set[1].id == WATCH_RULE_ID && set[1].users == ["usr_x"]);
    assert(watching(set, "usr_x") && watching(set, "usr_y") == false);
    set = watchToggled(set, "usr_y");
    assert(set[1].users == ["usr_x", "usr_y"]);
    set = watchToggled(watchToggled(set, "usr_x"), "usr_y");
    assert(set == [a], "gone with the last");

    // An off rule is turned back on rather than emptied.
    PromotionRule off = PromotionRule(WATCH_RULE_ID, WATCH_RULE_NAME, false, [WATCH_RULE_EVENT], ["usr_x"]);
    set = watchToggled([off], "usr_x");
    assert(set[0].enabled && set[0].users == ["usr_x"]);
}
