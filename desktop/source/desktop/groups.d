/// VRChat groups as vrcd-server hands them out: the user's list and one
/// group's page. Shapes follow `server.groups`.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.groups;

import std.json;

import desktop.profiles : CacheOf, LookupOf;

/// One group in the user's list (`groups` message).
struct GroupEntry
{
    string id;            /// grp_...
    string name;          /// Display name
    string shortCode;     /// Code shown before the discriminator
    string discriminator; /// Digits after the short code
    string iconFileId;    /// Icon file for the image proxy, or empty
    long iconVersion;     /// Icon file version
    long memberCount;     /// Members at last fetch
    bool isRepresenting;  /// Worn on the user's nameplate
    string visibility;    /// visible, friends or hidden
    string ownerId;       /// usr_... of the owner
}

/// One role of a group.
struct GroupRole
{
    string id;             /// grol_...
    string name;
    bool isManagementRole; /// Comes with admin permissions
}

/// One group's page (`group` message).
struct GroupProfile
{
    string id;
    string name;
    string shortCode;
    string discriminator;
    string description;
    string rules;
    string[] links;
    string[] languages;
    string iconFileId;
    long iconVersion;
    long memberCount;
    long onlineMemberCount;
    string privacy;          /// default or private
    string joinState;        /// open, request, invite or closed
    bool isVerified;
    string ownerId;
    string createdAt;
    string membershipStatus; /// member, requested, invited, inactive, ...
    /// Set when VRChat sent a membership, which carries the fields below.
    bool hasMember;
    bool isRepresenting;
    bool isSubscribedToAnnouncements;
    string visibility;
    string joinedAt;
    string[] roles;          /// Role names
    string[] permissions;    /// What your roles let you do, `*` for everything
    GroupRole[] roleList;    /// Every role of the group, in VRChat's order
}

/// A group's current announcement (`group_announcement` message). All empty
/// when the group has none.
struct GroupAnnouncement
{
    string id;           /// gpos_..., empty when there is no announcement
    string title;
    string text;
    string authorId;     /// usr_... of whoever posted it
    string createdAt;
    string updatedAt;
    long createdAtUnix;  /// 0 when VRChat gave none or it did not parse
    long updatedAtUnix;  /// ditto
    string imageFileId;  /// Picture for the image proxy, or empty
    long imageVersion;
}

/// Cache of fetched announcements, keyed by group ID.
alias AnnouncementCache = CacheOf!GroupAnnouncement;
/// ditto
alias AnnouncementLookup = LookupOf!GroupAnnouncement;

/// Cache of fetched group pages, keyed by group ID.
alias GroupCache = CacheOf!GroupProfile;
/// ditto
alias GroupLookup = LookupOf!GroupProfile;

/// "CODE.1234", or empty when VRChat gave no short code.
string groupCode(string shortCode, string discriminator)
{
    if (shortCode.length == 0)
        return null;
    return discriminator.length > 0 ? shortCode ~ "." ~ discriminator : shortCode;
}

/// String field of an object, or null.
private string text(ref const(JSONValue) obj, string field)
{
    if (obj.type != JSONType.object)
        return null;
    if (const(JSONValue)* v = field in obj)
        if (v.type == JSONType.string)
            return v.str;
    return null;
}

/// Integer field of an object, or 0.
private long number(ref const(JSONValue) obj, string field)
{
    if (obj.type != JSONType.object)
        return 0;
    if (const(JSONValue)* v = field in obj)
    {
        if (v.type == JSONType.integer)
            return v.integer;
        if (v.type == JSONType.uinteger)
            return cast(long)v.uinteger;
    }
    return 0;
}

/// Boolean field of an object, or false.
private bool flag(ref const(JSONValue) obj, string field)
{
    if (obj.type != JSONType.object)
        return false;
    if (const(JSONValue)* v = field in obj)
        return v.type == JSONType.true_;
    return false;
}

/// String array field of an object.
private string[] strings(ref const(JSONValue) obj, string field)
{
    string[] list;
    if (obj.type != JSONType.object)
        return list;
    if (const(JSONValue)* v = field in obj)
    {
        if (v.type == JSONType.array)
            foreach (const(JSONValue) item; v.array)
            {
                if (item.type == JSONType.string && item.str.length > 0)
                    list ~= item.str;
            }
    }
    return list;
}

/// Parse one `groups` list element.
GroupEntry parseGroupEntry(ref const(JSONValue) j)
{
    GroupEntry e;
    e.id             = text(j, "id");
    e.name           = text(j, "name");
    e.shortCode      = text(j, "shortCode");
    e.discriminator  = text(j, "discriminator");
    e.iconFileId     = text(j, "iconFileId");
    e.iconVersion    = number(j, "iconVersion");
    e.memberCount    = number(j, "memberCount");
    e.isRepresenting = flag(j, "isRepresenting");
    e.visibility     = text(j, "visibility");
    e.ownerId        = text(j, "ownerId");
    return e;
}

/// Parse a `group` payload.
GroupProfile parseGroupProfile(ref const(JSONValue) j)
{
    GroupProfile p;
    p.id                = text(j, "id");
    p.name              = text(j, "name");
    p.shortCode         = text(j, "shortCode");
    p.discriminator     = text(j, "discriminator");
    p.description       = text(j, "description");
    p.rules             = text(j, "rules");
    p.links             = strings(j, "links");
    p.languages         = strings(j, "languages");
    p.iconFileId        = text(j, "iconFileId");
    p.iconVersion       = number(j, "iconVersion");
    p.memberCount       = number(j, "memberCount");
    p.onlineMemberCount = number(j, "onlineMemberCount");
    p.privacy           = text(j, "privacy");
    p.joinState         = text(j, "joinState");
    p.isVerified        = flag(j, "isVerified");
    p.ownerId           = text(j, "ownerId");
    p.createdAt         = text(j, "createdAt");
    p.membershipStatus  = text(j, "membershipStatus");

    if (j.type == JSONType.object)
    {
        if (const(JSONValue)* r = "roles" in j)
            if (r.type == JSONType.array)
                foreach (ref const(JSONValue) role; r.array)
                    p.roleList ~= GroupRole(text(role, "id"), text(role, "name"), flag(role, "isManagementRole"));
        if (const(JSONValue)* m = "myMember" in j)
        {
            if (m.type == JSONType.object)
            {
                p.hasMember = true;
                p.isRepresenting = flag(*m, "isRepresenting");
                p.isSubscribedToAnnouncements = flag(*m, "isSubscribedToAnnouncements");
                p.visibility = text(*m, "visibility");
                p.joinedAt = text(*m, "joinedAt");
                p.roles = strings(*m, "roles");
                p.permissions = strings(*m, "permissions");
            }
        }
    }
    return p;
}

unittest
{
    JSONValue list = parseJSON(`{"id":"grp_a","name":"A","shortCode":"AA",
        "discriminator":"0001","iconFileId":"file_x","iconVersion":2,
        "memberCount":5,"isRepresenting":true,"visibility":"friends"}`);
    GroupEntry e = parseGroupEntry(list);
    assert(e.id == "grp_a" && e.iconVersion == 2 && e.isRepresenting);
    assert(groupCode(e.shortCode, e.discriminator) == "AA.0001");
    assert(groupCode("", "0001").length == 0);

    JSONValue pane = parseJSON(`{"id":"grp_a","name":"A","joinState":"request",
        "links":["https://x",""],"membershipStatus":"member",
        "myMember":{"isRepresenting":false,"isSubscribedToAnnouncements":true,
                    "visibility":"visible","roles":["Mod"]}}`);
    GroupProfile p = parseGroupProfile(pane);
    assert(p.hasMember && p.isSubscribedToAnnouncements);
    assert(p.links.length == 1 && p.roles == ["Mod"]);

    JSONValue stranger = parseJSON(`{"id":"grp_b","name":"B"}`);
    assert(parseGroupProfile(stranger).hasMember == false);
}

/// UNIX time of an ISO 8601 timestamp, or 0 when it does not parse.
package long unixTime(string iso)
{
    import std.datetime.systime : SysTime;

    if (iso.length == 0)
        return 0;
    try
        return SysTime.fromISOExtString(iso).toUnixTime!long();
    catch (Exception)
        return 0;
}

/// Parse a `group_announcement` payload.
GroupAnnouncement parseGroupAnnouncement(ref const(JSONValue) j)
{
    GroupAnnouncement a;
    a.id           = text(j, "id");
    a.title        = text(j, "title");
    a.text         = text(j, "text");
    a.authorId     = text(j, "authorId");
    a.createdAt    = text(j, "createdAt");
    a.updatedAt    = text(j, "updatedAt");
    a.createdAtUnix = unixTime(a.createdAt);
    a.updatedAtUnix = unixTime(a.updatedAt);
    a.imageFileId  = text(j, "imageFileId");
    a.imageVersion = number(j, "imageVersion");
    return a;
}

unittest
{
    JSONValue j = parseJSON(`{"id":"gpos_1","title":"T","text":"Body",
        "imageFileId":"file_x","imageVersion":3}`);
    GroupAnnouncement a = parseGroupAnnouncement(j);
    assert(a.id == "gpos_1" && a.text == "Body" && a.imageVersion == 3);

    JSONValue dated = parseJSON(`{"createdAt":"2026-11-06T09:15:00.000Z","updatedAt":"bad"}`);
    GroupAnnouncement d = parseGroupAnnouncement(dated);
    assert(d.createdAtUnix == 1_793_956_500);
    assert(d.updatedAtUnix == 0);

    JSONValue none = parseJSON(`{}`);
    assert(parseGroupAnnouncement(none).id.length == 0);
}

/// Feed wording for a group action that went through, `membership` the status it left.
string groupActionLabel(string action, string membership)
{
    switch (action)
    {
        case "represent":      return "Representing";
        case "unrepresent":    return "Stopped representing";
        case "subscribe":      return "Announcements on";
        case "unsubscribe":    return "Announcements off";
        case "visibility":     return "Group visibility changed";
        case "join":           return membership == "requested" ? "Requested to join" : "Joined group";
        case "cancel_request": return "Join request cancelled";
        case "leave":          return "Left group";
        default:               return "Group action";
    }
}

/// Admin lists of a group, in strip order, as `get_group_admin` names them.
immutable string[4] groupAdminLists = ["requests", "members", "bans", "audit"];

/// Entries per admin list page, as vrcd-server asks VRChat for them.
enum long GROUP_ADMIN_PAGE = 50;

/// Captions of `groupAdminLists`, in order.
immutable string[4] groupAdminCaptions = ["REQUESTS", "MEMBERS", "BANS", "AUDIT LOG"];

/// Whether `permissions` hold any of `needs`, `*` holding them all.
bool groupPermits(const(string)[] permissions, const(string)[] needs)
{
    foreach (string have; permissions)
    {
        if (have == "*")
            return true;
        foreach (string want; needs)
            if (have == want)
                return true;
    }
    return false;
}

/// Permissions that open admin list `list`. VRChat refuses what they do not
/// cover, so these only decide what is offered.
const(string)[] groupAdminNeeds(string list)
{
    switch (list)
    {
    case "requests": return ["group-members-manage"];
    case "members":  return ["group-members-manage", "group-members-remove", "group-bans-manage",
        "group-roles-assign"];
    case "bans":     return ["group-bans-manage"];
    case "audit":    return ["group-audit-view"];
    default:         return null;
    }
}

/// Admin lists `permissions` open, in strip order.
string[] groupAdminListsFor(const(string)[] permissions)
{
    string[] open;
    foreach (string list; groupAdminLists)
        if (groupPermits(permissions, groupAdminNeeds(list)))
            open ~= list;
    return open;
}

/// One entry of an admin list: a member, requester or ban, or an audit log
/// line. Fields the list does not use are empty.
struct GroupAdminEntry
{
    string userId;       /// usr_..., or empty for an audit line
    string displayName;
    string imageFileId;  /// picture for the image proxy, or empty
    long imageVersion;
    string[] roleIds;    /// members only
    string joinedAt;     /// members
    string bannedAt;     /// bans
    string createdAt;    /// when asked to join, or when an audit line happened
    string eventType;    /// audit, VRChat's name for what happened
    string actorName;    /// audit, who did it
    string description;  /// audit, VRChat's own sentence for it
}

/// One page of an admin list (`group_admin` message).
struct GroupAdminPage
{
    GroupAdminEntry[] entries;
    bool more; /// a next page exists
}

/// Cache of fetched admin pages, keyed by `groupAdminKey`.
alias GroupAdminCache = CacheOf!GroupAdminPage;
/// ditto
alias GroupAdminLookup = LookupOf!GroupAdminPage;

/// Cache key of a page of list `list` of group `groupId` from `offset`, `query` the member search.
string groupAdminKey(string groupId, string list, long offset, string query)
{
    import std.conv : to;

    return groupId ~ "/" ~ list ~ "/" ~ offset.to!string ~ "/" ~ query;
}

/// Parse the entries and `more` of a `group_admin` message.
GroupAdminPage parseGroupAdminPage(ref const(JSONValue) j)
{
    GroupAdminPage page;
    page.more = flag(j, "more");
    if (j.type != JSONType.object)
        return page;
    if (const(JSONValue)* list = "entries" in j)
    {
        if (list.type != JSONType.array)
            return page;
        foreach (ref const(JSONValue) e; list.array)
        {
            GroupAdminEntry a;
            a.userId       = text(e, "userId");
            a.displayName  = text(e, "displayName");
            a.imageFileId  = text(e, "imageFileId");
            a.imageVersion = number(e, "imageVersion");
            a.roleIds      = strings(e, "roleIds");
            a.joinedAt     = text(e, "joinedAt");
            a.bannedAt     = text(e, "bannedAt");
            a.createdAt    = text(e, "createdAt");
            a.eventType    = text(e, "eventType");
            a.actorName    = text(e, "actorDisplayName");
            a.description  = text(e, "description");
            page.entries ~= a;
        }
    }
    return page;
}

/// Feed wording for an admin action that went through.
string groupAdminLabel(string action)
{
    switch (action)
    {
        case "accept":      return "Join request accepted";
        case "reject":      return "Join request rejected";
        case "block":       return "Join requests blocked";
        case "kick":        return "Kicked from group";
        case "ban":         return "Banned from group";
        case "unban":       return "Unbanned from group";
        case "add_role":    return "Role given";
        case "remove_role": return "Role taken";
        default:            return "Group admin action";
    }
}

unittest
{
    assert(groupPermits(["*"], ["group-audit-view"]));
    assert(groupPermits(["group-bans-manage"], ["group-audit-view"]) == false);
    assert(groupAdminListsFor(["group-bans-manage"]) == ["members", "bans"]);
    assert(groupAdminListsFor(null).length == 0);

    JSONValue msg = parseJSON(`{"type":"group_admin","more":true,"entries":[
        {"userId":"usr_a","displayName":"A","roleIds":["grol_1"]},
        {"description":"B banned C","actorDisplayName":"B"}]}`);
    GroupAdminPage page = parseGroupAdminPage(msg);
    assert(page.more && page.entries.length == 2);
    assert(page.entries[0].roleIds == ["grol_1"] && page.entries[1].actorName == "B");

    JSONValue pane = parseJSON(`{"id":"grp_a","roles":[{"id":"grol_1","name":"Mod","isManagementRole":true}],
        "myMember":{"permissions":["group-roles-assign"]}}`);
    GroupProfile p = parseGroupProfile(pane);
    assert(p.roleList.length == 1 && p.roleList[0].isManagementRole);
    assert(p.permissions == ["group-roles-assign"]);
}
