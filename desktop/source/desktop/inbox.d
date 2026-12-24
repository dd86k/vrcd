/// Notification inbox rules the views draw from: which picture a
/// response gets, which responses dismiss, what a boop can be answered with,
/// and the family a spine is coloured by.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.inbox;

import std.string : startsWith;

import vrcd.events : prettyNotifType;
import vrcd.notifications : NotificationInfo, NotificationResponse;

/// The pictures drawn on icon-only action buttons.
enum ActionIcon
{
    check,      /// accept, confirm, yes
    cross,      /// decline, reject, deny, no, cancel
    trash,      /// dismiss (delete/hide)
    ban,        /// block
    bellSlash,  /// unsubscribe
    join,       /// join, enter
    reply,      /// reply
    dots,       /// a response type this build has never heard of
}

/// What kind of notification an entry is, which picks the colour of its spine.
///
/// Grouped by family rather than by exact type, since the list of types grows
/// faster than a palette usefully can: an unlisted `group.somethingNew` still
/// lands on the group colour by prefix.
enum NotifFamily
{
    friend,  /// someone new
    invite,  /// somewhere to be
    ending,  /// something ending
    talk,    /// someone talking
    rule,    /// asked for by a rule
    group,   /// groups
    other,   /// unlisted
}

/// Family of notification type `notifType`.
NotifFamily notifFamily(string notifType)
{
    switch (notifType)
    {
        case "friendRequest":
            return NotifFamily.friend;
        case "invite", "requestInvite",
             "requestInviteResponse", "inviteResponse":
            return NotifFamily.invite;
        case "votetokick", "instance.closed":
            return NotifFamily.ending;
        case "boop", "message":
            return NotifFamily.talk;
        case "vrcd.promoted":
            return NotifFamily.rule;
        default:
            break;
    }
    return notifType.startsWith("group") ? NotifFamily.group : NotifFamily.other;
}

unittest
{
    assert(notifFamily("friendRequest") == NotifFamily.friend);
    assert(notifFamily("group.somethingNew") == NotifFamily.group);
    assert(notifFamily("somethingNew") == NotifFamily.other);
}

/// What a screen reader says when `n` arrives: its type, and who or what it is about.
string arrivalText(ref const(NotificationInfo) n)
{
    string kind = prettyNotifType(n.notificationType);
    if (n.notificationType == "vrcd.promoted" && n.title.length > 0)
        kind = n.title;
    string about = n.senderName.length > 0 ? n.senderName : n.title.length > 0 ? n.title : n.message;
    return about.length > 0 && about != kind ? kind ~ ", " ~ about : kind;
}

unittest
{
    NotificationInfo n;
    n.notificationType = "friendRequest";
    string kind = arrivalText(n);
    n.senderName = "Aster";
    assert(arrivalText(n) == kind ~ ", Aster");
    n.notificationType = "vrcd.promoted";
    n.title = "Aster is online";
    n.senderName = null;
    assert(arrivalText(n) == "Aster is online");
}

/// The picture for a v2 notification response.
///
/// The `type` is the action -- it is what gets posted back -- so it picks the
/// icon, the same way prettyResponseLabel words the caption from it. VRChat's
/// own `icon` hint is the fallback rather than the source: it is advisory,
/// often absent, and names art this build does not have. A response neither
/// names draws as dots, which at least says "there is something here to
/// press" -- the button still works, since the type travels with it.
ActionIcon responseIcon(ref const(NotificationResponse) response)
{
    switch (response.type)
    {
        case "accept", "confirm", "yes":     return ActionIcon.check;
        case "decline", "reject", "deny",
             "no", "cancel":                 return ActionIcon.cross;
        case "delete", "acknowledge":        return ActionIcon.trash;
        case "block":                        return ActionIcon.ban;
        case "unsubscribe":                  return ActionIcon.bellSlash;
        case "join":                         return ActionIcon.join;
        case "reply":                        return ActionIcon.reply;
        default:                             break;
    }

    switch (response.icon)
    {
        case "check":       return ActionIcon.check;
        case "cancel":      return ActionIcon.cross;
        case "ban":         return ActionIcon.ban;
        case "bell-slash":  return ActionIcon.bellSlash;
        case "reply":       return ActionIcon.reply;
        default:            return ActionIcon.dots;
    }
}

/// Whether a v2 response already does what the row's own Dismiss would.
///
/// VRChat sends one of these on the rows with nothing to accept -- a group
/// post, a group join request -- and drawing the row's own Dismiss beside it
/// put two trash cans in the same row. VRChat's own wins: it is the button
/// VRChat named, and it carries whatever `data` goes back with it.
///
/// Mirrors `NOTIFY_DISMISS_TYPES` in the web front-end.
bool responseDismisses(ref const(NotificationResponse) response)
{
    return response.type == "delete" || response.type == "acknowledge";
}

/// Whether any of a notification's own responses dismisses it.
bool hasOwnDismiss(ref const(NotificationInfo) info)
{
    foreach (ref const(NotificationResponse) response; info.responses)
    {
        if (responseDismisses(response))
            return true;
    }
    return false;
}

/// VRChat's built-in emoji. Not API data -- no listing, no artwork -- only
/// names the game knows, which a boop takes as `default_<name>`. Mirrors
/// `BOOP_EMOJI` in the web front-end.
immutable string[] BOOP_EMOJI = [
    "Angry", "Blushing", "Crying", "Frown", "Hand Wave", "Hang Ten", "In Love",
    "Jack O Lantern", "Kiss", "Laugh", "Skull", "Smile", "Spooky Ghost",
    "Stoic", "Sunglasses", "Thinking", "Thumbs Down", "Thumbs Up",
    "Tongue Out", "Wow", "Arrow Point", "Can't see", "Hourglass", "Keyboard",
    "No Headphones", "No Mic", "Portal", "Shush", "Bats", "Cloud", "Fire",
    "Snow Fall", "Snowball", "Splash", "Web", "Beer", "Candy", "Candy Cane",
    "Candy Corn", "Champagne", "Drink", "Gingerbread", "Ice Cream",
    "Pineapple", "Pizza", "Tomato", "Beachball", "Coal", "Confetti", "Gift",
    "Gifts", "Life Ring", "Mistletoe", "Money", "Neon Shades", "Sun Lotion",
    "Boo", "Broken Heart", "Exclamation", "Go", "Heart", "Music Note",
    "Question", "Stop", "Zzz",
];

/// `default_` plus the name lowercased with spaces as underscores.
string boopEmojiId(string name) pure
{
    import std.string : replace, toLower;
    return "default_" ~ name.toLower.replace(" ", "_");
}

/// Built-in emoji IDs, in BOOP_EMOJI order.
private string[] boopEmojiIds() pure
{
    string[] ids;
    foreach (string name; BOOP_EMOJI)
        ids ~= boopEmojiId(name);
    return ids;
}

/// Worked out once, since the picker draws every one of them each frame.
immutable string[] BOOP_EMOJI_IDS = boopEmojiIds();

unittest
{
    assert(boopEmojiId("Thumbs Up") == "default_thumbs_up");
    assert(boopEmojiId("Can't see") == "default_can't_see");
}

/// Whether `response` is VRChat's own reply to a boop, which a boop-back replaces.
bool isBoopResponse(ref const(NotificationResponse) response)
{
    return response.type == "boop" || response.icon == "reply";
}


unittest
{
    // The type names the icon even when the hint disagrees or is missing.
    NotificationResponse accept = NotificationResponse("accept", "Accept", "", "");
    assert(responseIcon(accept) == ActionIcon.check);

    NotificationResponse ack = NotificationResponse("delete",
        "Acknowledge and dismiss this notification", "check", "");
    assert(responseIcon(ack) == ActionIcon.trash);

    // Unlisted type, usable hint.
    NotificationResponse odd = NotificationResponse("mysteryAction", "", "ban", "");
    assert(responseIcon(odd) == ActionIcon.ban);

    // Neither: still a button, just an unnamed one.
    NotificationResponse blank = NotificationResponse("mysteryAction", "", "", "");
    assert(responseIcon(blank) == ActionIcon.dots);
}

