/// Types the connection, the link and the views share: the message queue, event
/// sources, moderations, notification actions and STUFF entries.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.state;

import core.sync.mutex;

/// Network connection state for the server connection.
enum ConnectionState { disconnected, connecting, connected, failed }

/// Thread-safe message queue from network thread to UI thread.
class MessageQueue
{
    private string[] pending;
    private Mutex mtx;
    private ConnectionState connState = ConnectionState.connecting;
    private string connError;

    this()
    {
        mtx = new Mutex();
    }

    void pushMessage(string jsonLine)
    {
        mtx.lock();
        pending ~= jsonLine;
        mtx.unlock();
    }

    void pushDisconnect()
    {
        mtx.lock();
        if (connState == ConnectionState.connected)
            connState = ConnectionState.disconnected;
        mtx.unlock();
    }

    void setConnected()
    {
        mtx.lock();
        connState = ConnectionState.connected;
        connError = null;
        mtx.unlock();
    }

    void setConnectFailed(string error)
    {
        mtx.lock();
        connState = ConnectionState.failed;
        connError = error;
        mtx.unlock();
    }

    ConnectionState getConnectionState()
    {
        mtx.lock();
        ConnectionState s = connState;
        mtx.unlock();
        return s;
    }

    string getConnectError()
    {
        mtx.lock();
        string e = connError;
        mtx.unlock();
        return e;
    }

    string[] drain()
    {
        mtx.lock();
        string[] result = pending;
        pending = null;
        mtx.unlock();
        return result;
    }

    bool isDisconnected()
    {
        mtx.lock();
        ConnectionState s = connState;
        mtx.unlock();
        return s == ConnectionState.disconnected || s == ConnectionState.failed;
    }
}

/// Origin of a feed entry, used to colour the accent strip.
enum EventSource { server, local, dropaportal, system }

/// How many live feed entries to keep. Back-fill from `fetch_older` may push
/// past it; the next live event trims back down from the oldest end.
enum size_t FEED_CAPACITY = 2000;

/// Friend info and instance grouping are shared with the web front-end so the
/// two rosters bucket and sort identically.
public import vrcd.friends : FriendInfo, InstanceGroup;

/// Profiles are held by the state and read by the UI while it draws.
public import desktop.profiles : BadgeInfo, ProfileCache, ProfileLookup,
    ProfileState, ProfileView, UserProfile;

/// Groups: the list and the cache of group pages.
public import desktop.groups : AnnouncementCache, AnnouncementLookup,
    GroupAnnouncement, GroupCache, GroupEntry, GroupLookup,
    GroupProfile, groupCode;

/// Rules live on the server; the state holds the last set it broadcast.
public import vrcd.promotions : PromotionRule;

/// A muted or blocked user from the server `moderations` snapshot.
/// Player moderations are not limited to friends, so entries carry their
/// own display names instead of referencing FriendInfo.
struct ModerationEntry
{
    string userId;
    string displayName;
}

/// A pending notification action to send to the server.
struct NotificationAction
{
    string notificationId; // VRChat notification ID (not_...)
    string action;         // "accept", "hide", "respond", or "boop"
    int apiVersion = 1;    // Which notification system answers it, 1 or 2
    string responseType;   // Which response was pressed ("respond" only)
    string responseData;   // That response's opaque payload
    string userId;         // Who to boop back ("boop" only)
    string emojiId;        // default_<name> or file_..., empty for a plain boop
    long emojiVersion;
    string itemId;         // inv_..., an inventory emoji sent in place of emojiId
}

/// A file entry from the VRChat files API (gallery, icon, sticker, emoji).
struct ContentFile
{
    string fileId;      // file_...
    string name;
    long fileVersion;   // latest usable version
    string mimeType;
}

/// A print entry from the VRChat prints API.
struct PrintEntry
{
    string printId;     // prnt_...
    string fileId;      // extracted from files.image URL
    long fileVersion;
    string note;
    string worldName;
    string timestamp;
}

/// An inventory item (props: drone skins, emoji drops, etc.).
struct InventoryEntry
{
    string id;          // inv_...
    string name;
    string description;
    string itemType;
    string itemTypeLabel;
    string equipSlot;   // non-empty when currently equipped
    string[] flags;     // "equippable", "consumable", "archivable", ...
    string imageFileId;
    long imageVersion;
    bool archived;
}

/// Sections of the inventory ("STUFF") tab. The first four map to files
/// API tags and index AppState.invFiles.
enum InvSection { gallery, icons, stickers, emoji, prints, items }

/// Number of InvSection members.
enum INV_SECTIONS = 6;

/// Files-API tag for a section, or null for prints/items.
string invSectionTag(InvSection section)
{
    final switch (section) with (InvSection)
    {
    case gallery:  return "gallery";
    case icons:    return "icon";
    case stickers: return "sticker";
    case emoji:    return "emoji";
    case prints, items: return null;
    }
}

/// Inventory item type for a section's second group, or null when it has none.
///
/// Stickers and emoji are the two an account can both upload and be given: an
/// upload is a file, a gift is an inventory entry, and only a filtered
/// inventory listing separates the second from the props.
string invSectionExclusiveType(InvSection section)
{
    final switch (section) with (InvSection) {
    case stickers: return "sticker";
    case emoji:    return "emoji";
    case gallery, icons, prints, items: return null;
    }
}
