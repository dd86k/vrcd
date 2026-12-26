/// The window: the side bar, the views it opens with their panes, MORE, and the sign-in dialogs.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.views;

import core.time : Duration, dur;

import std.algorithm.comparison : max, min;
import std.algorithm.searching : canFind, countUntil, startsWith;
import std.array : array, join;
import std.string : indexOf, lineSplitter, strip, toUpper;
import std.conv : ConvException, to;
import std.path : baseName, dirName;
import std.datetime.systime : Clock, SysTime, unixTimeToStdTime;
import std.format : format;
import std.math : isNaN, round;
import std.json : JSONType, JSONValue;
import std.meta : AliasSeq;
import std.range : retro;
import std.utf : count;

import ddlogger;
import dentrite.access : Live;
import dentrite.command : Command, command, shortcuts;
import dentrite.containers;
import dentrite.fontfind : FontFace, FontFamily;
import dentrite.geom : Insets, Point, Rect;
import dentrite.host : Alarm, Host;
import dentrite.image : Image;
import dentrite.node : Constraints, Fixed, Node, Size, Tree;
import dentrite.platform : FileDialogKind, FileFilter;
import dentrite.sdlimage : decodeImage;
import dentrite.signals : Computed, Signal, batch, computed, effect, onCleanup, signal, untracked;
import dentrite.theme : Variants;
import dentrite.widgets.button : Button, ButtonStyle, button;
import dentrite.widgets.combobox : comboBox;
import dentrite.widgets.checkbox : checkbox;
import dentrite.widgets.dialog : Dialog, dialog;
import dentrite.widgets.fontdialog : FontChoice, FontDialog, fontDialog;
import dentrite.widgets.icons : Icon, IconView, iconView;
import dentrite.widgets.image : Fit, imageView;
import dentrite.widgets.label : Label, TextStyle, TextAlign, label;
import dentrite.widgets.menu : contextMenu, menuItem, menuSeparator;
import dentrite.widgets.list : ListItem, ListStyle, keyedColumn, listItem, virtualList;
import dentrite.widgets.slider : slider;
import dentrite.widgets.splitpane : Keep, splitPane;
import dentrite.widgets.table : Table, table, tableColumn;
import dentrite.widgets.tabs : tabBar;
import dentrite.widgets.textarea : TextArea, textArea;
import dentrite.widgets.textbox : TextBox, textBox;

import vrcd.debugging : DEBUG_FAKES, DebugFake, isDebugNotification, isDebugUser;
import vrcd.events : feedEventLabels, prettyNotifType, prettyPlatform;
import vrcd.friends : FriendInfo, FriendRoster, InstanceGroup;
import vrcd.notifications : NotificationInfo, NotificationResponse, prettyResponseLabel;
import vrcd.profilefields : Language, PROFILE_BIO_MAX, PROFILE_LANGUAGES_MAX, PROFILE_LINKS_MAX,
    PROFILE_NOTE_MAX, PROFILE_PRONOUNS_MAX, isProfileLink, knownLanguages, languageName;
import vrcd.promotions : ALREADY_NOTIFIED_HINT, PromotableGroup, PromotionRule, RULES_MAX, RULE_NAME_MAX,
    RULE_USERS_MAX, cooldownPresets, promotableEvents, promotableStatuses;
import desktop.access : Announcer, Arrivals, StatusMark, Unspoken;
import desktop.bar : Pin, View, parsePins, pinNames, placePin, stepPin, togglePin;
import desktop.connection : PROTOCOL_ANNOUNCEMENTS, PROTOCOL_BOOP, PROTOCOL_BOOP_ITEMS, PROTOCOL_FRIEND_REQUESTS,
    PROTOCOL_GROUP_ADMIN, PROTOCOL_GROUPS, PROTOCOL_HISTORY, PROTOCOL_MODERATION, PROTOCOL_NOTES,
    PROTOCOL_PROMOTIONS, PROTOCOL_STATUS_RULES;
import desktop.directories : steamScreenshotDir, vrcdAppDataPath, vrcdConfigPath, vrchatLogDir, vrchatPicturesDir;
import desktop.feeddetail : eventContent, eventFields, eventUserId, eventWorldId, userPage, worldPage;
import desktop.groups : AnnouncementLookup, GROUP_ADMIN_PAGE, GroupAdminEntry, GroupAdminLookup, GroupAdminPage,
    GroupAnnouncement, GroupEntry, GroupLookup, GroupProfile, GroupRole, groupAdminCaptions, groupAdminLists,
    groupAdminListsFor, groupCode, groupPermits;
import desktop.history : HistoryLookup, HistoryPlace, UserHistory, durationText, stayText, visitsText;
import desktop.inbox;
import desktop.notifications : FeedFilterSection, feedFilterSections, notifyEventLabels, prettyEventType;
import desktop.profiles : ProfileLookup, ProfileState, ProfileView, UserProfile;
import desktop.faces : FaceLook, PANE_FACE_SIZE, ROW_FACE_SIZE, faceView;
import desktop.fontpref : FontPref, baseFontSize, maxBodySize, minBodySize, pickableFamilies;
import desktop.link : AuthKind, AuthPrompt, DapState, FeedRow, InboxEntry, Link, ProfileEdit, Shelf,
    profileChanges, withRule, withoutRule;
import desktop.logring : LogLine;
import desktop.settings : FeedColumn, Profile, Settings, maxUiScale, minUiScale;
import desktop.stream : tlsAvailable;
import desktop.tile : Tile;
import desktop.state : ContentFile, EventSource, INV_SECTIONS, InvSection, InventoryEntry, ModerationEntry,
    PrintEntry;
import desktop.utils : clockNow, openFolder;
import desktop.ytdlp : YtdlpState, queryYtdlpState, toggleYtdlp;

/// Styles the theme adds to the library's, for `Theme.check`.
alias AppStyles = AliasSeq!(
    Variants!(TextStyle, "title", "hero", "caption", "face", "faceLarge", "faceHero", "joinMe", "active", "askMe",
        "busy", "offline", "nav", "navActive", "badge", "tagServer", "tagLocal", "tagDap", "tagSys",
        "tagFake"),
    Variants!(PanelStyle, "group", "bar", "slot", "ghost", "badge", "card", "spineFriend", "spineInvite", "spineEnding",
        "spineTalk", "spineRule", "spineGroup", "spineOther", "tagServer", "tagLocal", "tagDap", "tagSys", "tagFake",
        "footer", "hero", "banner", "thumb", "faceRing", "fact", "joinMe", "active", "askMe", "busy", "offline"),
    Variants!(ButtonStyle, "action", "actionYes", "actionNo", "pager", "field", "fieldDanger", "chip", "chipOn",
        "bar", "barOn", "card", "corner", "cornerOn"),
    Variants!(ListStyle, "card", "thumb", "fact"));

/// Where the window opens.
struct PageSpec
{
    View view;      /// view
    size_t section; /// STUFF section
    string pane;    /// pane opened beside the view, see `paneKind`
}

/// Where `--page` text `text` opens: a view, `stuff:SECTION`, `user:ID`, `group:ID`, `announcement:ID`
/// or `admin:ID`. Throws when it names none.
PageSpec parsePageSpec(string text)
{
    PageSpec p;
    ptrdiff_t colon = text.indexOf(':');
    string head = colon < 0 ? text : text[0 .. colon];
    string rest = colon < 0 ? null : text[colon + 1 .. $];
    switch (head)
    {
    case "user":
        if (paneKind(rest) != PaneKind.person)
            throw new Exception("user: needs a user ID");
        return PageSpec(View.friends, 0, rest);
    case "group", "announcement", "admin":
        if (paneKind(rest) != PaneKind.group)
            throw new Exception(head ~ ": needs a group ID");
        string key = head == "group" ? rest : (head == "admin" ? adminKey : postKey) ~ rest;
        return PageSpec(View.groups, 0, key);
    // Names older versions took.
    case "notifications": p.view = View.inbox; break;
    case "inventory":     p.view = View.stuff; break;
    case "other":         p.view = View.tools; break;
    case "tools":
        p.view = colon < 0 ? View.tools : rest.to!View;
        return p;
    default:              p.view = head.to!View;
    }
    if (colon < 0)
        return p;
    if (p.view != View.stuff)
        throw new Exception(head ~ " has no sections");
    p.section = rest.to!InvSection;
    return p;
}

// Views, sections and panes, and what names none.
unittest
{
    assert(parsePageSpec("settings").view == View.settings);
    assert(parsePageSpec("inventory:prints") == PageSpec(View.stuff, InvSection.prints));
    assert(parsePageSpec("muted") == PageSpec(View.muted));
    assert(parsePageSpec("tools") == PageSpec(View.tools));
    assert(parsePageSpec("other") == PageSpec(View.tools));
    assert(parsePageSpec("tools:diagnostics") == PageSpec(View.diagnostics));
    assert(parsePageSpec("user:usr_a") == PageSpec(View.friends, 0, "usr_a"));
    assert(parsePageSpec("group:grp_a") == PageSpec(View.groups, 0, "grp_a"));
    assert(parsePageSpec("announcement:grp_a") == PageSpec(View.groups, 0, postKey ~ "grp_a"));
    assert(parsePageSpec("admin:grp_a") == PageSpec(View.groups, 0, adminKey ~ "grp_a"));
    foreach (string bad; ["", "nope", "feed:x", "stuff:nope", "user:", "user:grp_a", "group:usr_a",
        "announcement:", "tools:"])
    {
        bool threw;
        try
            parsePageSpec(bad);
        catch (Exception)
            threw = true;
        assert(threw, bad);
    }
}

/// Width of the side bar at the default text size.
private enum float barWidth = 104;

/// Height of a pin on the bar at the default text size.
private enum float pinHeight = 68;

/// Size of the `[text.nav]` captions `barWidth` and `pinHeight` fit.
private enum float navSize = 13;

/// One child sized `w` by `h`, NaN leaving an axis free, growing with the text size so bar captions fit.
private final class TextSized : Node
{
    private float w; /// width at `navSize`, or NaN
    private float h; /// height at `navSize`, or NaN

    /// Wraps `child`.
    this(float w, float h, Node child)
    {
        this.w = w;
        this.h = h;
        add(child);
    }

    /// Lays out the child at the grown size.
    protected override Size performLayout(Constraints c)
    {
        float k = max(1f, tree.style!TextStyle("nav").size / navSize);
        Constraints own = c;
        if (isNaN(w) == false)
            own.minW = own.maxW = round(w * k);
        if (isNaN(h) == false)
            own.minH = own.maxH = round(h * k);
        children[0].offset = Point.init;
        return children[0].layout(own);
    }
}

/// Pane key of your own status, in the pane the bar opens.
private enum string selfKey = "me";

/// Name of view `v`.
private string viewTitle(View v)
{
    final switch (v)
    {
    case View.online:      return "Online";
    case View.inbox:       return "Inbox";
    case View.feed:        return "Feed";
    case View.friends:     return "Friends";
    case View.groups:      return "Groups";
    case View.stuff:       return "Stuff";
    case View.profile:     return "Profile";
    case View.rules:       return "Rules";
    case View.muted:       return "Muted";
    case View.blocked:     return "Blocked";
    case View.pictures:    return "Pictures";
    case View.tools:       return "Tools";
    case View.diagnostics: return "Diagnostics";
    case View.settings:    return "Settings";
    case View.more:        return "More";
    }
}

/// Icon of view `v`, decoded once.
private Icon viewIcon(View v)
{
    static Icon[View.max + 1] icons;
    static bool[View.max + 1] done;
    if (done[v] == false)
    {
        done[v] = true;
        icons[v] = pngIcon(viewPng(v));
    }
    return icons[v];
}

/// PNG behind the icon of view `v`.
private string viewPng(View v)
{
    final switch (v)
    {
    case View.online:      return import("res/icons/online.png");
    case View.inbox:       return import("res/icons/inbox.png");
    case View.feed:        return import("res/icons/feed.png");
    case View.friends:     return import("res/icons/friends.png");
    case View.groups:      return import("res/icons/group.png");
    case View.stuff:       return import("res/icons/stuff.png");
    case View.profile:     return import("res/icons/profile.png");
    case View.rules:       return import("res/icons/bell.png");
    case View.muted:       return import("res/icons/mute.png");
    case View.blocked:     return import("res/icons/ban.png");
    case View.pictures:    return import("res/icons/camera.png");
    case View.tools:       return import("res/icons/tools.png");
    case View.diagnostics: return import("res/icons/status.png");
    case View.settings:    return import("res/icons/settings.png");
    case View.more:        return import("res/icons/dots.png");
    }
}

/// Whole window: the side bar, the view `start` names, and beside it a pane for a pinned friend or your status.
/// Sign-in dialogs open over `host`, whose width decides how panes sit beside lists. `fonts` applies the font
/// setting.
Node shell(Link link, PageSpec start, Host host, FontPref fonts)
{
    Signal!uint putAside = signal(0u);
    Tree tree = host.tree;
    WindowLayout layout = windowLayout(host, start.view, parsePins(link.settings.pins));
    effect(() {
        string[] names = pinNames(layout.pins.get);
        link.editPrefs((ref Settings s) { s.pins = names; });
    });
    Signal!(string[]) dropped = signal(cast(string[]) null);
    Signal!string picked = signal("");
    /// Pane view `v` opens with.
    string pane(View v)
    {
        return start.view == v ? start.pane : "";
    }

    /// Opens view `v`. A pane over the whole window goes, one beside the view stays.
    void go(View v)
    {
        batch(() {
            if (layout.wide.get == false)
                layout.aside.set("");
            layout.view.set(v);
        });
    }

    Node[View.max + 1] views;
    views[View.online] = onlinePage(link, layout);
    views[View.inbox] = inboxPage(link, tree, layout);
    views[View.feed] = feedPage(link, tree, layout, host);
    views[View.friends] = listPage(link, layout, View.friends, pane(View.friends),
        (Signal!string chosen) => friendList(link, chosen, layout.keys));
    views[View.groups] = listPage(link, layout, View.groups, pane(View.groups),
        (Signal!string chosen) => groupList(link, chosen, layout.keys));
    views[View.stuff] = stuffPage(link, layout, host, picked, start.section);
    views[View.profile] = profilePage(link);
    views[View.rules] = listPage(link, layout, View.rules, pane(View.rules),
        (Signal!string chosen) => ruleList(link, chosen));
    views[View.muted] = listPage(link, layout, View.muted, pane(View.muted),
        (Signal!string chosen) => moderatedList(link, chosen, false));
    views[View.blocked] = listPage(link, layout, View.blocked, pane(View.blocked),
        (Signal!string chosen) => moderatedList(link, chosen, true));
    views[View.pictures] = scroll()(pagePad()(column(gap: 16)(picturesPane(), stripPane(dropped))));
    views[View.tools] = scroll()(pagePad()(column(gap: 16)(videoPane(() => layout.view.get == View.tools),
        dapPane(link))));
    views[View.diagnostics] = diagnosticsSection(link, host);
    views[View.settings] = settingsPage(link, putAside, host, fonts);

    host.onFileDrop = (string[] paths, Point at) {
        // On STUFF a picture is one to upload, anywhere else one to strip.
        if (layout.view.peek == View.stuff)
        {
            if (paths.length > 0)
                picked.set(paths[0]);
            return;
        }
        batch(() {
            dropped.set(queued(dropped.peek, paths));
            go(View.pictures);
        });
    };
    onCleanup(() { host.onFileDrop = null; });
    effect(() {
        if (layout.view.get == View.inbox && link.inbox.get.length > 0)
            link.markInboxSeen();
    });
    signInDialogs(link, tree, putAside);

    SideBar bar = new SideBar(link, host, layout, &go);
    views[View.more] = morePage(bar);
    Flexible body = expanded(views[layout.view.peek]);
    Node head = column()();
    effect(() {
        View v = layout.view.get;
        untracked(() {
            // Decided on the way in, so PIN does not take the row it sits in away.
            bool named = v != View.more && layout.pins.peek.canFind(Pin(v)) == false;
            head.setChildren(named ? [viewHead(layout.pins, v, &go)] : null);
            body.setChildren([views[v]]);
        });
    });
    Node main = expanded(besidePane(layout, expanded(column()(head, body)), asidePane(link, layout, &go)));

    Label state = label(() => "● " ~ linkState(link));
    effect(() {
        state.setVariant(link.auth.get.kind != AuthKind.none ? "busy"
            : link.connected.get == false ? "offline" : "askMe");
    });
    Announcer announcer = new Announcer;
    effect(() { announcer.say(linkState(link)); });
    // Room for clocks that disagree.
    Arrivals arrivals = Arrivals(Clock.currTime.toUnixTime!long() - 60);
    effect(() { announcer.say(arrivals.take(link.inbox.get)); });
    Node window = column()(
        expanded(row(cross: CrossAlign.stretch)(new TextSized(barWidth, float.nan, bar.node), main)),
        // Only while there is something to say, live is how it should be.
        shownWhile(() => link.auth.get.kind != AuthKind.none || link.connected.get == false
            || link.caughtUp.get == false, panel("status")(state)),
        announcer,
    );
    return shortcuts(windowShortcuts(host, layout, &go, &bar.press), window: true)(bar.withGhost(window));
}

/// Row over view `v` opened from MORE: back to it through `go`, the name, and PIN.
private Node viewHead(Signal!(Pin[]) pins, View v, void delegate(View) go)
{
    Button pin = button("", onClick: () { pins.set(togglePin(pins.peek, Pin(v))); }, variant: "field");
    effect(() { pin.setCaption(pins.get.canFind(Pin(v)) ? "UNPIN" : "PIN"); });
    static Icon back;
    if (back.empty)
        back = pngIcon(import("res/icons/back.png"));
    return panel("header")(row(gap: 12, cross: CrossAlign.center)(
        button("", onClick: () { go(View.more); }, icon: back, variant: "corner", tooltip: "Back to More",
            accessName: "Back to More"),
        expanded(label(viewTitle(v), "title")),
        pin,
    ));
}

/// Square button putting `p`, named `name`, on the bar or taking it off, lit while it is there.
private Button pinButton(Signal!(Pin[]) pins, Pin p, string name)
{
    static Icon icon;
    if (icon.empty)
        icon = pngIcon(import("res/icons/pin.png"));
    Button b = button("", onClick: () { pins.set(togglePin(pins.peek, p)); }, icon: icon, variant: "corner");
    effect(() {
        bool on = pins.get.canFind(p);
        b.variant = on ? "cornerOn" : "corner";
        b.accessName = (on ? "Unpin " : "Pin ") ~ name;
        b.setTooltip(on ? "Take it off the bar" : "Pin it to the bar");
        b.markNeedsPaint();
    });
    return b;
}

/// Every view as a square card by title, its pin in the corner. A press opens it, a drag puts it on `bar`.
private Node morePage(SideBar bar)
{
    import std.algorithm.sorting : sort;
    import std.traits : EnumMembers;

    Node card(View v)
    {
        Tile t = new Tile(column()(
            row(cross: CrossAlign.start)(iconView(viewIcon(v), 40), spacer(),
                pinButton(bar.layout.pins, Pin(v), viewTitle(v))),
            spacer(),
            label(viewTitle(v), "strong"),
        ), "card", () { bar.go(v); });
        t.accessName = viewTitle(v);
        t.square = true;
        bar.drags(t, Pin(v), viewTitle(v));
        return t;
    }

    View[] views;
    foreach (View v; EnumMembers!View)
        if (v != View.more)
            views ~= v;
    views.sort!((a, b) => viewTitle(a) < viewTitle(b));

    Node[] cards;
    foreach (View v; views)
        cards ~= card(v);
    return scroll()(pagePad()(grid(minCell: 140, gap: 10)(cards)));
}

/// Pane the bar opens beside any view: the pinned friend `layout.aside` names, or your status.
private Node delegate() asidePane(Link link, WindowLayout layout, void delegate(View) go)
{
    Signal!string armed = signal(""); /// what waits on a confirm, see `manageLines`
    // The friend's pane never hears of your status, so it does not look you up.
    Signal!string friend = signal("");
    effect(() { friend.set(layout.aside.get == selfKey ? "" : layout.aside.get); });
    effect(() {
        if (friend.get.length == 0 && layout.aside.peek != selfKey)
            layout.aside.set("");
    });
    Node person = expanded(friendPane(link, friend, armed, layout.pins));
    Node self = expanded(selfPane(link, layout.aside, go));
    return () => layout.aside.get.length == 0 ? null : layout.aside.get == selfKey ? self : person;
}

/// Your face, name and the status picker. PROFILE opens the rest through `go`, CLOSE empties `aside`.
private Node selfPane(Link link, Signal!string aside, void delegate(View) go)
{
    Label status = label(() => statusName(link.selfStatus.get));
    effect(() { status.setVariant(statusVariant(link.selfStatus.get)); });
    return scroll()(pagePad()(column(gap: 16)(
        panel("pane")(column(gap: 10)(
            row(gap: 16, cross: CrossAlign.start)(
                selfFace(link, paneFace, "faceLarge", PANE_FACE_SIZE, paneFacePixels),
                expanded(column(gap: 8)(
                    label(() => link.selfName.get.length > 0 ? link.selfName.get : link.profileName(), "title",
                        wrap: true),
                    row(gap: 12)(statusDot(() => statusVariant(link.selfStatus.get)), expanded(status)),
                )),
                button("CLOSE", onClick: () { aside.set(""); }, variant: "field"),
            ),
            row()(button("PROFILE", onClick: () { go(View.profile); }, variant: "field",
                tooltip: "Your bio, links, pronouns and languages")),
        )),
        statusPane(link),
    )));
}

/// Your face of side `side`, its picture asked at `size` and cut to `pixels`, initials in text style `variant`.
private Node selfFace(Link link, float side, string variant, int size, int pixels)
{
    return faceView(side, variant, () => FaceLook(true, link.selfName.get,
        link.face(link.selfPicture.get.fileId, link.selfPicture.get.revision, size, pixels)));
}

/// Side bar: what is pinned, scrolling when it does not fit, then MORE and your status. Pins move by dragging,
/// and cards of MORE drop onto it.
private final class SideBar
{
    WindowLayout layout;        /// pins, open view and open pane
    void delegate(View) go;     /// opens a view
    Node node;                  /// the bar
    private Link link;
    private Host host;
    private ScrollView list;    /// scrolls the pins
    private Tile[] tiles;       /// pins on the bar, top to bottom
    private Pin held;           /// pin being dragged
    private Signal!ptrdiff_t slot;  /// slot a drop goes to, -1 for none
    private Signal!string carried;  /// name under the pointer during a drag, or empty
    private Signal!Point pointer;   /// where that name is drawn

    /// Bar over `layout` in the window of `host`, opening views through `go`.
    this(Link link, Host host, WindowLayout layout, void delegate(View) go)
    {
        this.link = link;
        this.host = host;
        this.layout = layout;
        this.go = go;
        slot = signal(cast(ptrdiff_t) -1);
        carried = signal("");
        pointer = signal(Point.init);

        Node pinned = column()();
        effect(() {
            Pin[] pins = layout.pins.get;
            untracked(() { pinned.setChildren(entries(pins)); });
        });
        // Padded inside, so the scroll bar sits at the edge and covers less of the pins.
        list = scroll()(pad(x: 8, y: 0)(pinned));
        node = panel("bar")(column(gap: 4)(
            expanded(list),
            pad(x: 8, y: 0)(column(gap: 4)(
                viewTile(View.more, () => layout.pins.get.canFind(Pin(layout.view.get)) == false, "Ctrl+0"),
                selfTile(),
            )),
        ));
    }

    /// Lets `t` be dragged onto the bar as `p`, named `name`.
    void drags(Tile t, Pin p, string name)
    {
        t.onDrag = (Point at) {
            held = p;
            batch(() {
                carried.set(name);
                pointer.set(at);
                slot.set(slotAt(at));
            });
        };
        t.onDragEnd = (bool dropped) {
            ptrdiff_t to = slot.peek;
            batch(() {
                carried.set("");
                slot.set(-1);
                if (dropped && to >= 0)
                    layout.pins.set(placePin(layout.pins.peek, held, to));
            });
        };
    }

    /// `window` with the name of what is dragged over it, beside the pointer.
    Node withGhost(Node window)
    {
        Label name = label(() => carried.get, "strong");
        Padding ghost = pad()(column(cross: CrossAlign.start)(panel("ghost")(name)));
        Node all = stack(x: CrossAlign.stretch, y: CrossAlign.stretch)(window);
        // On top it would take every press, so it is there only during a drag.
        effect(() { all.setChildren(carried.get.length > 0 ? [window, ghost] : [window]); });
        effect(() {
            Point p = pointer.get;
            ghost.insets = Insets(p.x + 14, p.y + 14, 0, 0);
            ghost.markNeedsLayout();
        });
        return all;
    }

    /// Slot between the pins a drop at `at` goes to, or -1 off the bar.
    private ptrdiff_t slotAt(Point at)
    {
        if (node.bounds.contains(at) == false)
            return -1;
        size_t i;
        foreach (Tile t; tiles)
        {
            Rect b = t.bounds;
            i += at.y > b.y + b.h / 2;
        }
        return i;
    }

    /// Tiles of `pins` with a mark between each two, lit where a drop goes.
    private Node[] entries(Pin[] pins)
    {
        tiles = null;
        Node[] nodes = [slotMark(0)];
        foreach (size_t i, Pin p; pins)
        {
            Tile t = p.userId.length > 0 ? friendTile(p.userId)
                : viewTile(p.view, ((View v) => () => layout.view.get == v)(p.view), pinShortcut(i));
            t.shortcut = pinShortcut(i);
            tiles ~= t;
            nodes ~= [new TextSized(float.nan, pinHeight, withPinMenu(t, p, i, pins.length)), slotMark(i + 1)];
        }
        return nodes;
    }

    /// `t`, the pin `p` in place `i` of `n`, with a menu to move it and take it off, for whoever cannot drag.
    private Node withPinMenu(Tile t, Pin p, size_t i, size_t n)
    {
        void step(bool down)
        {
            layout.pins.set(stepPin(layout.pins.peek, p, down));
            // The tiles were made anew, keep the focus on the one that moved.
            ptrdiff_t at = layout.pins.peek.countUntil(p);
            if (at >= 0 && at < tiles.length && tiles[at].tree)
                host.setFocus(tiles[at]);
        }
        return contextMenu(
            menuItem("Move &up", () { step(false); }, keys: "Alt+Up", enabled: () => i > 0),
            menuItem("Move &down", () { step(true); }, keys: "Alt+Down", enabled: () => i + 1 < n),
            menuSeparator(),
            menuItem("&Take off the bar", () { layout.pins.set(togglePin(layout.pins.peek, p)); }),
        )(t);
    }

    /// Presses the pin in place `i` from the top, if there is one.
    void press(size_t i)
    {
        if (i < tiles.length)
            tiles[i].activate();
    }

    /// Line in slot `i`, shown while a drop would go there.
    private Node slotMark(size_t i)
    {
        Panel mark = panel()(row()());
        effect(() {
            string v = slot.get == i ? "slot" : null;
            if (mark.variant == v)
                return;
            mark.variant = v;
            mark.markNeedsPaint();
        });
        return sized(h: 4)(mark);
    }

    /// Tile with `picture` over `caption`, lit while `on`.
    private Tile barTile(Node picture, Node caption, bool delegate() on, void delegate() press)
    {
        Tile t = new Tile(column(gap: 3, cross: CrossAlign.center)(
            spacer(), sized(h: 30)(row(cross: CrossAlign.center)(picture)), caption, spacer()), "bar", press);
        effect(() { t.setVariant(on() ? "barOn" : "bar"); });
        return t;
    }

    /// Tile opening view `v`, as shortcut `keys` does, with the unread count on the inbox, or on MORE while the
    /// inbox is not pinned.
    private Tile viewTile(View v, bool delegate() on, string keys)
    {
        IconView glyph = iconView(viewIcon(v), 26, "nav");
        Label caption = label(v == View.diagnostics ? "DIAG" : viewTitle(v).toUpper, "nav");
        effect(() {
            string look = on() ? "navActive" : "nav";
            caption.setVariant(look);
            glyph.variant = look;
            glyph.markNeedsPaint();
        });
        size_t unread()
        {
            bool here = v == View.inbox || (v == View.more && layout.pins.get.canFind(Pin(View.inbox)) == false);
            return here ? unseen(link.inbox.get) : 0;
        }
        Panel pill = panel()(label(() => unread() == 0 ? "" : unread() > 99 ? "99+" : unread().to!string, "badge"));
        effect(() {
            string look = unread() > 0 ? "badge" : null;
            if (pill.variant == look)
                return;
            pill.variant = look;
            pill.markNeedsLayout();
        });
        // Badge in a side slot, out of the glyph's width, so the glyph centers like the others.
        Tile t = barTile(expanded(row(cross: CrossAlign.start)(spacer(), glyph, expanded(row()(pill)))), caption, on,
            () { go(v); });
        effect(() {
            size_t n = unread();
            t.accessName = n > 0 ? format("%s, %d unread", viewTitle(v), n) : viewTitle(v);
        });
        t.shortcut = keys;
        t.setTooltip(pieces([viewTip(v), keys]));
        if (v != View.more)
            drags(t, Pin(v), viewTitle(v));
        return t;
    }

    /// Tile opening the pane of friend `userId`: their face, status and name.
    private Tile friendTile(string userId)
    {
        Computed!FriendInfo friend = computed(() => rosterFriend(link.roster.get, userId));
        string name()
        {
            return friend.get.displayName.length > 0 ? friend.get.displayName : "Friend";
        }
        bool on()
        {
            return layout.aside.get == userId;
        }
        Node face = stack()(
            faceView(30, "face", () => FaceLook(true, name(), link.face(friend.get.imageFileId,
                friend.get.imageVersion, ROW_FACE_SIZE, rowFacePixels))),
            aligned(x: CrossAlign.end, y: CrossAlign.end)(statusDot(() => statusVariant(friend.get.status), 12)),
        );
        Label caption = label(() => shortCaption(name(), 10), "nav");
        effect(() { caption.setVariant(on() ? "navActive" : "nav"); });
        Tile t = barTile(face, caption, &on, () { layout.aside.set(on() ? "" : userId); });
        effect(() {
            t.accessName = name() ~ ", " ~ spokenStatus(friend.get.status);
            t.setTooltip(name());
            drags(t, Pin.friend(userId), name());
        });
        return t;
    }

    /// Tile opening your status.
    private Node selfTile()
    {
        bool on()
        {
            return layout.aside.get == selfKey;
        }
        Node face = stack()(
            selfFace(link, 40, "face", ROW_FACE_SIZE, rowFacePixels),
            aligned(x: CrossAlign.end, y: CrossAlign.end)(statusDot(() => statusVariant(link.selfStatus.get), 14)),
        );
        Label caption = label("STATUS", "nav");
        effect(() { caption.setVariant(on() ? "navActive" : "nav"); });
        Tile t = new Tile(column(gap: 4, cross: CrossAlign.center)(face, caption), "bar",
            () { layout.aside.set(on() ? "" : selfKey); });
        effect(() { t.setVariant(on() ? "barOn" : "bar"); });
        effect(() {
            string status = statusName(link.selfStatus.get);
            t.accessName = status.length > 0 ? "Your status, " ~ status : "Your status";
            t.setTooltip(pieces([link.selfName.get, statusName(link.selfStatus.get), link.selfDescription.get]));
        });
        return t;
    }
}

/// Tooltip of view `v` on the bar.
private string viewTip(View v)
{
    switch (v)
    {
    case View.online: return "Friends online, by instance";
    case View.inbox:  return "Notifications, requests and invites";
    case View.feed:   return "What your friends are doing, as it happens";
    case View.stuff:  return "Gallery, icons, stickers, emoji, prints and items";
    case View.more:   return "Every view, and what to pin here";
    default:          return null;
    }
}

// Sign-in

/// Opens the dialog the pending sign-in asks for over `tree`, unless LATER put that prompt aside, recorded in
/// `putAside` by its serial.
private void signInDialogs(Link link, Tree tree, Signal!uint putAside)
{
    Signal!string user = signal("");
    Signal!string pass = signal("");
    Signal!string code = signal("");
    bool quiet; /// closing because the prompt went, not because of a button
    /// Answers with button `b` of a dialog: 1 sends, anything else puts the prompt aside.
    void closed(int b)
    {
        if (quiet)
            return;
        if (b == 1)
        {
            if (link.auth.peek.kind == AuthKind.credentials)
                link.signIn(user.peek, pass.peek);
            else
                link.sendCode(code.peek);
        }
        else
            putAside.set(link.auth.peek.serial);
        pass.set("");
        code.set("");
    }

    Dialog account = dialog("Sign in to VRChat", buttons: ["LATER", "SIGN IN"], primary: 1, width: 520,
        onClose: &closed)(column(gap: 10)(
            promptLine(link, () => "vrcd-server needs your VRChat account to connect."),
            label("Username or email", "muted"),
            textBox(user, accessName: "Username or email"),
            label("Password", "muted"),
            textBox(pass, accessName: "Password", password: true),
        ));
    Dialog twoFactor = dialog("Two-factor code", buttons: ["LATER", "VERIFY"], primary: 1, width: 520,
        onClose: &closed)(column(gap: 10)(
            promptLine(link, () => codeHint(link.auth.get.method)),
            textBox(code, placeholder: "123456", accessName: "Code"),
        ));
    effect(() {
        account.button(1).setEnabled(user.get.length > 0 && pass.get.length > 0);
        twoFactor.button(1).setEnabled(code.get.length > 0);
    });
    effect(() {
        AuthPrompt p = link.auth.get;
        bool shown = p.kind != AuthKind.none && p.serial != putAside.get;
        quiet = true;
        if (shown == false || p.kind != AuthKind.credentials)
            account.close();
        if (shown == false || p.kind != AuthKind.twoFactor)
            twoFactor.close();
        quiet = false;
        if (shown)
            (p.kind == AuthKind.credentials ? account : twoFactor).open(tree);
    });
}

/// Line atop a sign-in dialog: why the last answer was refused, in red, or `hint`.
private Node promptLine(Link link, string delegate() hint)
{
    Label l = label(() => link.auth.get.error.length > 0 ? link.auth.get.error : hint(), wrap: true, live: Live.polite);
    effect(() { l.setVariant(link.auth.get.error.length > 0 ? "error" : "muted"); });
    return l;
}

/// Where the code for 2FA method `method` comes from.
private string codeHint(string method)
{
    switch (method)
    {
    case "totp":     return "Enter the code from your authenticator app.";
    case "emailOtp": return "Enter the code VRChat sent to your email.";
    case "otp":      return "Enter one of your recovery codes.";
    default:         return "Enter your two-factor code.";
    }
}

/// Icon from white PNG `png`, drawn in the text color. None when it does not decode.
private Icon pngIcon(string png)
{
    try
        return Icon(decodeImage(cast(const(ubyte)[]) png), mono: true);
    catch (Exception ex)
    {
        logWarning("Page icon: %s", ex.msg);
        return Icon.none;
    }
}

/// Link state for the status bar and screen readers.
private string linkState(Link link)
{
    if (link.auth.get.kind != AuthKind.none)
        return "Sign-in needed";
    if (link.connected.get)
        return link.caughtUp.get ? "Live" : "Catching up";
    return link.serverStatus.get;
}

// Feed

/// Feed search and filter, the filter as last saved.
private final class FeedFilter
{
    Signal!string query;                         /// search text
    Signal!bool[feedEventLabels.length] visible; /// event types shown, by `feedEventLabels` index
    Signal!bool showSelf;                        /// events about the signed-in account shown

    /// Filter as `link` saved it, with no search.
    this(Link link)
    {
        query = signal("");
        bool[feedEventLabels.length] v = link.feedVisible();
        foreach (size_t i, ref Signal!bool s; visible)
            s = signal(v[i]);
        showSelf = signal(link.feedShowSelf());
    }

    /// Writes the filter into the settings through `link`.
    void save(Link link)
    {
        bool[feedEventLabels.length] v;
        foreach (size_t i, Signal!bool s; visible)
            v[i] = s.peek;
        link.saveFeedFilter(v, showSelf.peek);
    }

    /// Rows of `rows` that pass, all of them as given when nothing is filtered.
    FeedRow[] apply(FeedRow[] rows)
    {
        import std.string : strip;

        string q = query.get.strip;
        bool self = showSelf.get;
        bool[feedEventLabels.length] v;
        bool all = q.length == 0 && self;
        foreach (size_t i, Signal!bool s; visible)
        {
            v[i] = s.get;
            all = all && v[i];
        }
        if (all)
            return rows;
        FeedRow[] r;
        foreach (ref FeedRow row; rows)
        {
            if (row.self && self == false)
                continue;
            // Types without a label stay visible, so new VRChat events are seen.
            if (row.kind < v.length && v[row.kind] == false)
                continue;
            if (q.length > 0 && hasText(row.label, q) == false && hasText(row.user, q) == false
                && hasText(row.detail, q) == false)
                continue;
            r ~= row;
        }
        return r;
    }
}

/// True when `hay` holds `q`, ignoring case.
private bool hasText(string hay, string q)
{
    import std.algorithm.searching : canFind;
    import std.uni : toLower;

    return hay.canFind!((dchar a, dchar b) => toLower(a) == toLower(b))(q);
}

/// Feed table columns by the name their layout is saved under, in the default order.
private immutable string[] feedColumnIds = ["source", "time", "event", "user", "detail"];

/// Default widths of the feed table columns, by `feedColumnIds` index.
private immutable float[] feedColumnWidths = [64, 152, 166, 216, 480];

/// Event feed, newest first, a page at a time: search and FILTER above it, the count, pager and LOAD OLDER
/// under it. The newest page follows new events, an older one keeps its rows. Columns move, resize and hide,
/// and the layout is saved when the page goes. The filter dialog opens over the window of `tree`. A row opens the
/// event in a pane beside the list, sized by `layout`, and `host` opens its world and user pages.
private Node feedPage(Link link, Tree tree, WindowLayout layout, Host host)
{
    FeedFilter filter = new FeedFilter(link);
    Computed!(FeedRow[]) shown = computed(() => filter.apply(link.feed.get));
    // Newest row of the page in view by `FeedRow.seq`, 0 for the newest page.
    Signal!ulong anchor = signal(0UL);
    Computed!size_t start = computed(() => pageStart(shown.get, anchor.get, link.feedPageSize.get));
    Computed!(FeedRow[]) page = computed(() {
        FeedRow[] s = shown.get;
        return s[start.get .. min(start.get + link.feedPageSize.get, s.length)];
    });
    void delegate() openFilter = filterDialog(link, filter, tree);
    Signal!ulong chosen = signal(0UL); /// `FeedRow.seq` of the open event, 0 for none
    Table!(ulong, FeedRow) feed = feedTable(() => page.get, chosen);
    restoreColumns(feed, link.feedColumns);
    onCleanup(() { link.saveFeedColumns(columnLayout(feed)); });

    bool held;    /// `anchor` was set by new events while scrolled into the newest page
    ulong newest; /// `FeedRow.seq` of the newest feed row seen, 0 for none

    /// Goes to the page with newest row `a` from its top, the newest page for 0.
    void show(ulong a)
    {
        held = false;
        anchor.set(a);
        feed.view.scrollY = 0;
        feed.view.markNeedsLayout();
    }

    // A new search starts over, and so does a feed emptied by a switch of server.
    effect(() {
        filter.query.get;
        show(0);
    });
    effect(() {
        if (link.feed.get.length == 0)
            show(0);
    });
    // New rows push the newest page's last ones off its end, and a view scrolled into it would slide with them,
    // so the page holds still until the view is back at its top.
    effect(() {
        FeedRow[] f = link.feed.get;
        ulong was = newest;
        newest = f.length > 0 ? f[0].seq : 0;
        if (was == 0 || newest <= was)
            return;
        bool top = feed.view.scrollY <= 0.5f;
        if (anchor.peek == 0 && top == false)
        {
            held = true;
            anchor.set(was);
        }
        else if (held && top)
        {
            held = false;
            anchor.set(0);
        }
    });

    /// Goes to the page starting at row `i` of the shown ones, the newest page for 0.
    void goTo(size_t i)
    {
        show(i == 0 ? 0 : shown.get[i].seq);
    }

    size_t size() { return link.feedPageSize.get; }
    Icon firstIcon = pngIcon(import("res/icons/first.png"));
    Icon lastIcon = pngIcon(import("res/icons/last.png"));
    Node pane = expanded(feedPane(link, host, chosen));
    // Gone from the feed, past its cap or with a switch of server.
    effect(() {
        ulong seq = chosen.get;
        if (seq != 0 && link.feed.get.canFind!((FeedRow r) => r.seq == seq) == false)
            chosen.set(0);
    });
    onePane(layout, View.feed, () => chosen.get != 0, () { chosen.set(0); });
    return column()(
        panel("header")(row(gap: 16)(
            expanded(layout.keys.search[View.feed] = textBox(filter.query,
                placeholder: "Search names, events and details", accessName: "Search feed")),
            button("FILTER", onClick: openFilter, variant: "field", tooltip: "Event types to show"),
        )),
        expanded(besidePane(layout, expanded(feed), () => chosen.get != 0 ? pane : null)),
        panel("footer")(row(gap: 8)(
            // Left out where the buttons need the room.
            expanded(squeeze()(
                fits(minW: 120)(label(() => feedCount(link, shown.get.length), "muted")),
                row()(),
            )),
            row(gap: 8)(
                pagerButton(firstIcon, "Newest page, follows new events", () { goTo(0); }, () => anchor.get != 0),
                pagerButton(Icon.chevronLeft, "Newer page", () { goTo(start.get > size ? start.get - size : 0); },
                    () => start.get > 0),
                sized(w: 80)(label(() => pageName(start.get, shown.get.length, size), "mono",
                    align_: TextAlign.center)),
                pagerButton(Icon.chevronRight, "Older page", () { goTo(start.get + size); },
                    () => start.get + size < shown.get.length),
                pagerButton(lastIcon, "Oldest page", () { goTo((shown.get.length - 1) / size * size); },
                    () => start.get + size < shown.get.length),
            ),
            button("LOAD OLDER", onClick: () { link.fetchOlder(); }, variant: "field",
                enabled: () => link.connected.get && link.fetchingOlder.get == false && link.noOlder.get == false,
                tooltip: "Fetch earlier events from vrcd-server"),
        )),
    );
}

/// Square pager button showing `icon`, named `name`.
private Button pagerButton(Icon icon, string name, void delegate() onClick, bool delegate() enabled)
{
    return button("", onClick: onClick, icon: icon, variant: "pager", enabled: enabled, tooltip: name,
        accessName: name);
}

/// Index in `rows`, newest first, where the page with newest row `anchor` starts, `size` rows a page. 0 for
/// anchor 0. A row gone since is replaced by the next older one, and the last page stands in when none is left.
private size_t pageStart(const(FeedRow)[] rows, ulong anchor, size_t size)
{
    if (anchor == 0 || rows.length == 0)
        return 0;
    foreach (size_t i, ref const(FeedRow) r; rows)
        if (r.seq <= anchor)
            return i;
    return (rows.length - 1) / size * size;
}

/// "Page of pages" for a page starting at row `start` of `n`, `size` rows a page.
private string pageName(size_t start, size_t n, size_t size)
{
    return format("%d / %d", start / size + 1, n == 0 ? 1 : (n + size - 1) / size);
}

unittest
{
    FeedRow[] rows;
    foreach_reverse (ulong seq; 1 .. 26)
        rows ~= FeedRow(seq);
    assert(pageStart(rows, 0, 10) == 0);
    assert(pageStart(rows, rows[10].seq, 10) == 10);
    // Three newer rows push the page down without moving what it shows.
    FeedRow[] grown = [FeedRow(28), FeedRow(27), FeedRow(26)] ~ rows;
    assert(pageStart(grown, rows[10].seq, 10) == 13);
    assert(pageName(13, grown.length, 10) == "2 / 3");
    // Filtered out, the next older row stands in.
    assert(pageStart(rows[0 .. 10] ~ rows[11 .. $], rows[10].seq, 10) == 10);
    assert(pageStart(rows, 99, 10) == 0);
    assert(pageStart(rows[0 .. 0], 5, 10) == 0);
    assert(pageName(0, 0, 10) == "1 / 1");
    assert(pageName(20, 25, 10) == "3 / 3");
}

/// Line under the feed: how many entries, `shown` of them passing the filter, whether the backlog is in, and
/// how fetching older ones went.
private string feedCount(Link link, size_t shown)
{
    size_t n = link.feed.get.length;
    if (n == 0)
        return link.connected.get ? "Waiting for events" : "Not connected";
    string state = link.caughtUp.get == false ? ", catching up"
        : link.fetchingOlder.get ? ", loading older"
        : link.noOlder.get ? ", none older on vrcd-server"
        : "";
    if (shown == n)
        return format("%d entries%s", n, state);
    return format("%d of %d entries%s", shown, n, state);
}

/// Filter dialog for `f` over the window of `tree`, returning what opens it. Ticks apply at once, closing saves
/// through `link`.
private void delegate() filterDialog(Link link, FeedFilter f, Tree tree)
{
    void setAll(bool on)
    {
        batch(() {
            foreach (Signal!bool s; f.visible)
                s.set(on);
        });
    }

    Node[] parts = [row(gap: 8)(
        button("ALL ON", onClick: () { setAll(true); }),
        button("ALL OFF", onClick: () { setAll(false); }),
    )];
    foreach (ref immutable FeedFilterSection s; feedFilterSections)
    {
        Node[] boxes;
        // Gates every entry of its section, so it leads it.
        if (s.title == "Self & Avatar")
            boxes ~= checkbox(f.showSelf, "Show self events");
        foreach (size_t i; s.indices)
            boxes ~= checkbox(f.visible[i], feedEventLabels[i]);
        parts ~= label(s.title, "heading");
        parts ~= grid(minCell: 200, gap: 4)(boxes);
    }
    Dialog d = dialog("Feed filter", buttons: ["DONE"], width: 760, onClose: (int) { f.save(link); })(
        column(gap: 10)(parts));
    return () { d.open(tree); };
}

/// Feed table over `items` in the default layout, the row `selected` names drawn as selected, kept at the top
/// while scrolled there. No column sorts, so entries keep the feed's order.
private Table!(ulong, FeedRow) feedTable(FeedRow[] delegate() items, Signal!ulong selected)
{
    Table!(ulong, FeedRow) t = table(items: items, key: (FeedRow r) => r.seq, selected: selected)(
        tableColumn("Source", (FeedRow delegate() r) => feedTag(r), width: feedColumnWidths[0]),
        tableColumn("Time", (FeedRow delegate() r) => label(() => r().time, "monoMuted"),
            width: feedColumnWidths[1]),
        tableColumn("Event", (FeedRow delegate() r) => label(() => r().label), width: feedColumnWidths[2]),
        tableColumn("User", (FeedRow delegate() r) => label(() => r().user, "strong"),
            width: feedColumnWidths[3]),
        tableColumn("Detail", (FeedRow delegate() r) => feedDetail(r),
            width: feedColumnWidths[4]),
    );
    t.view.followTop = true;
    return t;
}

/// Lays feed table `feed` out as `saved` has it: widths, hidden columns, and the order of the shown ones.
/// Unknown names are skipped, and columns `saved` lacks stay shown after the ones it places.
private void restoreColumns(Table!(ulong, FeedRow) feed, const(FeedColumn)[] saved)
{
    import std.algorithm.searching : countUntil;

    size_t slot;
    foreach (ref const(FeedColumn) c; saved)
    {
        ptrdiff_t i = feedColumnIds.countUntil(c.id);
        if (i < 0)
            continue;
        feed.setWidth(i, c.width);
        if (c.shown)
            feed.moveColumn(i, slot++);
        else
            feed.showColumn(i, false);
    }
}

/// Layout of feed table `feed` to save: shown columns left to right, then hidden ones. Empty when it is the
/// default, so a new default reaches whoever never changed theirs.
private FeedColumn[] columnLayout(Table!(ulong, FeedRow) feed)
{
    import std.algorithm.searching : canFind;

    FeedColumn[] r;
    foreach (size_t i; feed.shownColumns)
        r ~= FeedColumn(feedColumnIds[i], feed.width(i), true);
    foreach (size_t i, string id; feedColumnIds)
        if (feed.shownColumns.canFind(i) == false)
            r ~= FeedColumn(id, feed.width(i), false);
    FeedColumn[] def;
    foreach (size_t i, string id; feedColumnIds)
        def ~= FeedColumn(id, feedColumnWidths[i], true);
    return r == def ? null : r;
}

// A saved layout comes back minus unknown names, and the default saves as nothing.
unittest
{
    import dentrite.signals : Scope, effectScope;

    Scope s = effectScope(() {
        Table!(ulong, FeedRow) t = feedTable(() => cast(FeedRow[]) null, signal(0UL));
        assert(columnLayout(t) is null);
        restoreColumns(t, [FeedColumn("user", 300, true), FeedColumn("gone", 50, true),
            FeedColumn("source", 64, false)]);
        assert(t.shownColumns == [3, 1, 2, 4]);
        assert(columnLayout(t) == [FeedColumn("user", 300, true), FeedColumn("time", 152, true),
            FeedColumn("event", 166, true), FeedColumn("detail", 480, true), FeedColumn("source", 64, false)]);
    });
    s.dispose();
}

/// Pane of the feed event `chosen` names: what it was, when and about whom, the world and user pages it links
/// to on the VRChat website, and the plain fields of its content. CLOSE empties `chosen`, `host` opens the
/// pages and takes a copy of the content.
private Node feedPane(Link link, Host host, Signal!ulong chosen)
{
    Computed!FeedRow subject = computed(() {
        ulong seq = chosen.get;
        if (seq != 0)
            foreach (ref FeedRow r; link.feed.get)
                if (r.seq == seq)
                    return r;
        return FeedRow.init;
    });
    Node body = column(gap: 10)();
    effect(() {
        FeedRow r = subject.get;
        untracked(() { body.setChildren(r.seq != 0 ? feedLines(host, r, chosen) : null); });
    });
    return scroll()(pagePad()(panel("pane")(body)));
}

/// Lines of the feed pane for `r`. CLOSE empties `chosen`, `host` opens pages and takes copies.
private Node[] feedLines(Host host, FeedRow r, Signal!ulong chosen)
{
    JSONValue content = eventContent(r.content);
    Node[] lines = [
        row(gap: 16, cross: CrossAlign.start)(
            expanded(label(r.label, "title", wrap: true)),
            button("CLOSE", onClick: () { chosen.set(0); }, variant: "field"),
        ),
    ];
    Node[] facts;
    void fact(string caption, string value)
    {
        if (value.length > 0)
            facts ~= copyField(caption, () => value);
    }
    fact("Time", r.time);
    fact("User", r.user);
    fact("Detail", r.detail);
    fact("Event ID", r.id > 0 ? r.id.to!string : null);
    final switch (r.source)
    {
    case EventSource.server:      fact("From", "vrcd-server"); break;
    case EventSource.local:       fact("From", "Game log"); break;
    case EventSource.dropaportal: fact("From", "Drop a Portal"); break;
    case EventSource.system:      fact("From", "vrcd"); break;
    }
    lines ~= hrule() ~ facts;

    string worldId = eventWorldId(content);
    string userId = eventUserId(content);
    Node[] open;
    if (worldId.length > 0)
        open ~= manageRow(button("WORLD PAGE", onClick: () { host.openUrl(worldPage(worldId)); }),
            "Open the world on the VRChat website.");
    if (userId.length > 0)
        open ~= manageRow(button("USER PAGE", onClick: () { host.openUrl(userPage(userId)); }),
            "Open their profile on the VRChat website.");
    if (r.content.length > 0)
    {
        Button copy;
        Alarm back;
        copy = button("COPY JSON", onClick: () {
            host.setClipboard(content.type == JSONType.object ? content.toPrettyString() : r.content);
            copy.setCaption("COPIED");
            if (back)
                back.cancel();
            back = host.after(copiedShown, () { copy.setCaption("COPY JSON"); });
        });
        open ~= manageRow(copy, "Copy what the event carried.");
    }
    if (open.length > 0)
        lines ~= hrule() ~ open;

    facts = null;
    foreach (string[2] f; eventFields(content))
        fact(f[0], f[1]);
    if (facts.length > 0)
        lines ~= [hrule(), label("CONTENT", "heading")] ~ facts;
    return lines;
}

/// Tag left of an entry: the game, outlined when vrcd-server heard it and filled when the local log did.
private Node feedTag(FeedRow delegate() r)
{
    Label text = label(() => tagText(r().source), align_: TextAlign.center);
    Panel box = panel()(text);
    effect(() {
        string v = tagVariant(r().source);
        text.setVariant(v);
        if (box.variant != v)
        {
            box.variant = v;
            box.markNeedsPaint();
        }
    });
    return sized(w: 42)(box);
}

/// Detail cell of an entry, led by a status dot on a status change.
private Node feedDetail(FeedRow delegate() r)
{
    // Gap inside the slot, since a row spaces even an empty one.
    return row()(
        shownWhile(() => r().status.length > 0,
            row(gap: 8)(statusDot(() => statusVariant(r().status)), new Fixed(Size.init))),
        expanded(label(() => r().detail, wrap: true)),
    );
}

/// Tag caption for an entry from `s`.
/// NOTE: The game is always VRChat until FeedRow carries one.
private string tagText(EventSource s)
{
    final switch (s)
    {
    case EventSource.server:      return "VRC";
    case EventSource.local:       return "VRC";
    case EventSource.dropaportal: return "DAP";
    case EventSource.system:      return "SYS";
    }
}

/// Panel and text variant of the tag for an entry from `s`.
private string tagVariant(EventSource s)
{
    final switch (s)
    {
    case EventSource.server:      return "tagServer";
    case EventSource.local:       return "tagLocal";
    case EventSource.dropaportal: return "tagDap";
    case EventSource.system:      return "tagSys";
    }
}

// Online

/// Width a pane opens at beside a list, until the divider is dragged.
private enum float paneWidth = 460;

/// Narrowest a list gets with a pane beside it.
private enum float minListWidth = 320;

/// Narrowest a pane gets beside a list.
private enum float minPaneWidth = 380;

/// What the views share: what is open, what is pinned, and how panes sit beside lists. Below `wide` a pane shows
/// alone.
private struct WindowLayout
{
    Signal!View view;       /// open view
    Signal!(Pin[]) pins;    /// what the side bar holds
    Signal!string aside;    /// pane the bar opened over the view's own: a user ID, `selfKey`, or empty
    Signal!float paneWidth; /// width of a pane beside a list, written by dragging the divider
    Computed!bool wide;     /// window fits a list and a pane side by side
    ViewKeys keys;          /// what the shortcuts act on
}

/// What the shortcuts act on in each view, filled in as the views are built.
private final class ViewKeys
{
    Node[View.max + 1] search;                 /// search box, null for none
    bool delegate()[View.max + 1] paneOpen;    /// whether the view has its pane open, null for no pane
    void delegate()[View.max + 1] closePane;   /// closes that pane
}

/// Layout following the window of `host`, open on `view` with `pins` on the bar.
private WindowLayout windowLayout(Host host, View view, Pin[] pins)
{
    return WindowLayout(signal(view), signal(pins), signal(""), signal(paneWidth),
        host.breakpoint(minW: barWidth + minListWidth + minPaneWidth + 1), new ViewKeys);
}

/// Space above an instance heading.
private enum float groupGap = 12;

/// Width the theme gives `[scroll]` bars, which dentrite draws over the content 2 pixels in from the edge.
private enum float scrollBar = 16;

/// Padding of a scrolling page, 16 around and the bar's width more on the right so the bar never covers it.
private PadSpec pagePad()
{
    return PadSpec(Insets(16, 16, scrollBar + 8, 16));
}

/// Side of a face in a roster row.
private enum float rowFace = 44;

/// Side of a face over a pane.
private enum float paneFace = 96;

/// Pixels a row face is cut to, enough for a display at twice the scale.
private enum int rowFacePixels = 88;

/// Pixels a pane face is cut to.
private enum int paneFacePixels = 192;

/// Roster line: an instance heading or a friend under it.
private struct RosterRow
{
    string key;    /// unique across the roster
    bool heading;  /// instance heading rather than a friend
    string title;  /// world or display name
    string note;   /// second line: friend count or status message
    string status; /// VRChat status, friends only
    string pane;   /// what a press opens into the pane beside the list, or empty
    string imageFileId; /// picture, friends only, or empty
    long imageVersion;  /// version of that picture
    bool spaced;        /// space above, on headings after the first
}

/// Prefix of an instance in the pane key, ahead of its instance ID. User IDs never start with it.
private enum string instanceKey = "i:";

/// Prefix of a group's announcement in the pane key, ahead of the group ID.
private enum string postKey = "post:";

/// Prefix of a group's admin pane in the pane key, ahead of the group ID.
private enum string adminKey = "admin:";

/// Prefix of a rule in the pane key, ahead of its ID.
private enum string ruleKey = "rule:";

/// Prefix of a rule not saved yet in the pane key, ahead of the ID it is saved under.
private enum string newRuleKey = "newrule:";

/// What a pane key opens beside a list.
private enum PaneKind { none, person, instance, group, post, rule, admin }

/// What pane key `c` opens: a user ID, a group ID, or one of the prefixed keys.
private PaneKind paneKind(string c)
{
    if (c.length == 0)
        return PaneKind.none;
    if (c.startsWith(ruleKey) || c.startsWith(newRuleKey))
        return PaneKind.rule;
    if (c.startsWith(instanceKey))
        return PaneKind.instance;
    if (c.startsWith(postKey))
        return PaneKind.post;
    if (c.startsWith(adminKey))
        return PaneKind.admin;
    if (c.startsWith("grp_"))
        return PaneKind.group;
    return PaneKind.person;
}

// Prefixes win over the bare IDs.
unittest
{
    assert(paneKind("") == PaneKind.none);
    assert(paneKind("usr_a") == PaneKind.person);
    assert(paneKind(instanceKey ~ "wrld_a:1") == PaneKind.instance);
    assert(paneKind("grp_a") == PaneKind.group);
    assert(paneKind(postKey ~ "grp_a") == PaneKind.post);
    assert(paneKind(adminKey ~ "grp_a") == PaneKind.admin);
    assert(paneKind(ruleKey ~ "rule_a") == PaneKind.rule && paneKind(newRuleKey ~ "rule_a") == PaneKind.rule);
}

/// `list` of view `view` with the pane for what `chosen` names beside it, behind a divider sized by `layout`. In a
/// window too narrow for both, the pane shows alone until its CLOSE. Block, unfriend, leave and deleting a rule
/// arm into `armed`.
private Node withPane(Link link, WindowLayout layout, View view, Node list, Signal!string chosen,
    Signal!string armed)
{
    Node[PaneKind.max + 1] panes;
    panes[PaneKind.person] = friendPane(link, chosen, armed, layout.pins);
    panes[PaneKind.instance] = instancePane(link, chosen);
    panes[PaneKind.group] = groupPane(link, chosen, armed);
    panes[PaneKind.post] = postPane(link, chosen);
    panes[PaneKind.rule] = rulePane(link, chosen, armed);
    panes[PaneKind.admin] = adminPane(link, chosen, armed);
    foreach (ref Node p; panes[PaneKind.person .. $])
        p = expanded(p);
    onePane(layout, view, () => chosen.get.length > 0, () { chosen.set(""); });
    return besidePane(layout, list, () => panes[paneKind(chosen.get)]);
}

/// Shortcuts of the window: Ctrl+1 to Ctrl+9 for the pins, Ctrl+0 for MORE, Ctrl+F to search, Escape to close the
/// pane. Pages open through `go`, pins as if pressed through `press`.
private Command[] windowShortcuts(Host host, WindowLayout layout, void delegate(View) go, void delegate(size_t) press)
{
    /// Whether text is being typed, where Escape only leaves the box and keeps what was written.
    bool typing()
    {
        return cast(TextBox) host.focused || cast(TextArea) host.focused;
    }
    bool paneOpen()
    {
        bool delegate() open = layout.keys.paneOpen[layout.view.peek];
        return layout.aside.peek.length > 0 || (open && untracked(open));
    }
    void closePane()
    {
        if (layout.aside.peek.length > 0)
            layout.aside.set("");
        else
            layout.keys.closePane[layout.view.peek]();
    }
    void find()
    {
        // Views with nothing to search send you to the friends list.
        if (layout.keys.search[layout.view.peek] is null)
            go(View.friends);
        Node box = layout.keys.search[layout.view.peek];
        // A pane showing alone has the list, and its box, out of the window.
        if (box.tree is null && paneOpen())
            closePane();
        if (box.tree)
            host.setFocus(box);
    }

    Command[] all = [
        command("Search", &find, keys: "Ctrl+F"),
        command("Close the pane", &closePane, keys: "Escape", enabled: () => typing() == false && paneOpen()),
        command("More", () { go(View.more); }, keys: "Ctrl+0"),
    ];
    foreach (size_t i; 0 .. 9)
        all ~= command("Pin", ((size_t n) => () { press(n); })(i), keys: pinShortcut(i));
    return all;
}

/// Shortcut of the pin in place `i` from the top, or null past the ninth.
private string pinShortcut(size_t i)
{
    return i < 9 ? format("Ctrl+%d", i + 1) : null;
}

/// Keeps the pane of view `view` and the one the bar opens from showing at once, the later one staying. `open` is
/// whether the view has its pane open and `close` closes it.
private void onePane(WindowLayout layout, View view, bool delegate() open, void delegate() close)
{
    layout.keys.paneOpen[view] = open;
    layout.keys.closePane[view] = close;
    effect(() {
        if (layout.aside.get.length > 0 && layout.view.peek == view)
            untracked(close);
    });
    effect(() {
        if (open() && layout.view.get == view)
            layout.aside.set("");
    });
}

/// `list` with the pane `pane` returns beside it behind a divider sized by `layout`, or the list alone while it
/// returns null. In a window too narrow for both, the pane shows alone.
private Node besidePane(WindowLayout layout, Node list, Node delegate() pane)
{
    Node listSlot = row(cross: CrossAlign.stretch)();
    Node paneSlot = column(cross: CrossAlign.stretch)();
    Node aloneSlot = column(cross: CrossAlign.stretch)();
    Node split = expanded(splitPane(layout.paneWidth, keep: Keep.second, minFirst: minListWidth,
        minSecond: minPaneWidth, accessName: "Pane width")(listSlot, paneSlot));
    Node alone = expanded(aloneSlot);
    Node body = row(cross: CrossAlign.stretch)(list);
    effect(() {
        Node p = pane();
        bool wide = layout.wide.get;
        // Emptied first, as the list and the panes move between them and a node has one parent.
        foreach (Node n; [body, listSlot, paneSlot, aloneSlot])
            n.setChildren(null);
        if (p && wide)
        {
            listSlot.setChildren([list]);
            paneSlot.setChildren([p]);
        }
        else if (p)
            aloneSlot.setChildren([p]);
        body.setChildren([p is null ? list : wide ? split : alone]);
    });
    return body;
}

/// Online friends by instance, then the ones active elsewhere. A friend's row opens their pane beside the list,
/// an instance heading the instance's, one at a time.
private Node onlinePage(Link link, WindowLayout layout)
{
    Signal!string chosen = signal(""); /// open pane, see `paneKind`
    Signal!string armed = signal("");  /// what waits on a confirm in the pane, see `manageLines`
    Flexible list = expanded(scroll(followTop: true)(virtualList!(string, RosterRow)(
        items: () => rosterRows(link.roster.get),
        key: (RosterRow r) => r.key,
        row: (RosterRow delegate() r) => rosterRow(link, r, chosen))));
    Flexible page = expanded(column()(rosterHeader(link), list));
    return withPane(link, layout, View.online, page, chosen, armed);
}

/// Count of friends online over the roster, with REFRESH.
private Node rosterHeader(Link link)
{
    string state()
    {
        if (link.friendsRefreshing.get)
            return "Asking VRChat for the whole list";
        if (link.friendsRefreshNote.get.length > 0)
            return link.friendsRefreshNote.get;
        if (link.connected.get == false)
            return "Not connected";
        FriendRoster r = link.roster.get;
        size_t n = r.activeElsewhere.length;
        foreach (ref InstanceGroup g; r.instances)
            n += g.friends.length;
        return format("%s online of %d", plural(n, "friend"), r.all.length);
    }
    Button refresh = button("REFRESH", onClick: () { link.refreshFriends(); }, variant: "field",
        enabled: () => link.canRefreshFriends());
    effect(() { refresh.setCaption(link.friendsRefreshing.get ? "REFRESHING" : "REFRESH"); });
    return panel("header")(row(gap: 16, cross: CrossAlign.center)(
        expanded(label(&state, "muted", wrap: true)),
        refresh,
    ));
}

/// `roster` flattened to headings and friends, in drawing order.
private RosterRow[] rosterRows(FriendRoster roster)
{
    RosterRow[] rows;
    foreach (ref InstanceGroup g; roster.instances)
    {
        bool hidden = g.instanceId == "private";
        string title = hidden ? "Private" : g.worldName.length > 0 ? g.worldName : g.instanceId;
        string note = plural(g.friends.length, "friend");
        if (g.nUsers >= 0 && g.capacity > 0)
            note ~= format(", %d of %d here", g.nUsers, g.capacity);
        RosterRow head = RosterRow(instanceKey ~ g.instanceId, true, title, note, null, instanceKey ~ g.instanceId);
        head.spaced = rows.length > 0;
        rows ~= head;
        foreach (ref FriendInfo f; g.friends)
            rows ~= friendRow(instanceKey ~ g.instanceId, f);
    }
    if (roster.activeElsewhere.length > 0)
    {
        RosterRow head = RosterRow("web", true, "Active elsewhere", plural(roster.activeElsewhere.length, "friend"));
        head.spaced = rows.length > 0;
        rows ~= head;
        foreach (ref FriendInfo f; roster.activeElsewhere)
            rows ~= friendRow("web", f);
    }
    if (rows.length == 0)
        rows ~= RosterRow("none", true, "Nobody online", null);
    return rows;
}

/// Friend `f` under the heading keyed `group`.
private RosterRow friendRow(string group, ref FriendInfo f)
{
    return RosterRow(group ~ "/" ~ f.userId, false, f.displayName, statusText(f), f.status, f.userId,
        f.imageFileId, f.imageVersion);
}

/// Status message of `f`, or the name of their status when they set none.
private string statusText(ref const(FriendInfo) f)
{
    string message = f.statusDescription.strip;
    if (message.length > 0)
        return message;
    return f.status.length > 0 ? statusName(f.status) : "Offline";
}

unittest
{
    FriendInfo f;
    assert(statusText(f) == "Offline");
    f.status = "ask me";
    f.statusDescription = "  ";
    assert(statusText(f) == "Ask Me");
    f.statusDescription = "hi";
    assert(statusText(f) == "hi");
}

/// "`n` `word`s", singular for one.
private string plural(size_t n, string word)
{
    return format("%d %s%s", n, word, n == 1 ? "" : "s");
}

/// One roster line, read through `r`: a heading over its count on a band, or a face, a status dot and a name over
/// the status message. A press opens the row's pane into `chosen` or closes it when already open.
private Node rosterRow(Link link, RosterRow delegate() r, Signal!string chosen)
{
    FaceLook look()
    {
        RosterRow x = r();
        if (x.heading)
            return FaceLook.init;
        return FaceLook(true, x.title, link.face(x.imageFileId, x.imageVersion, ROW_FACE_SIZE, rowFacePixels));
    }
    /// Status for screen readers, empty where the note already is its name.
    string spoken()
    {
        RosterRow x = r();
        string name = spokenStatus(x.status);
        return x.heading || x.note == name ? null : name;
    }
    Node dot = statusDot(() => r().heading ? null : statusVariant(r().status), statusDotSize, &spoken);
    Label title = label(() => r().title);
    // Gap inside the slot, since a row spaces even an empty one.
    Node lead = shownWhile(() => r().heading == false,
        row(gap: 12)(faceView(rowFace, "face", &look), dot, new Fixed(Size.init)));
    Node text = column(gap: 2)(
        title,
        shownWhile(() => r().note.length > 0, label(() => r().note, "muted")),
    );
    Panel band = panel()(listItem(onClick: () {
        RosterRow x = r();
        if (x.pane.length > 0)
            chosen.set(x.pane == chosen.peek ? "" : x.pane);
    }, selected: () => r().pane.length > 0 && r().pane == chosen.get)(row()(lead, expanded(text))));
    Padding holder = pad()(band);
    effect(() {
        RosterRow x = r();
        title.setVariant(x.heading ? "title" : "strong");
        string v = x.heading ? "group" : null;
        if (band.variant != v)
        {
            band.variant = v;
            band.markNeedsLayout();
        }
        float top = x.spaced ? groupGap : 0;
        if (holder.insets.top != top)
        {
            holder.insets.top = top;
            holder.markNeedsLayout();
        }
    });
    return holder;
}

/// Who a friend's pane is about: their roster entry and fetched profile, and the instance they can be joined in.
private struct FriendSubject
{
    ProfileView view;
    string world;    /// world of a joinable instance, or empty
    string location; /// full location of that instance, or empty
}

/// Subject of the pane for `userId`, asking for the profile when nothing usable is held.
private FriendSubject friendSubject(Link link, string userId)
{
    FriendSubject s;
    s.view.userId = userId;
    if (userId.length == 0)
        return s;
    FriendRoster roster = link.roster.get;
    foreach (ref InstanceGroup g; roster.instances)
        foreach (ref FriendInfo f; g.friends)
        {
            if (f.userId != userId)
                continue;
            s.view.hasSnapshot = true;
            s.view.snapshot = f;
            if (g.instanceId != "private")
            {
                s.world = g.worldName.length > 0 ? g.worldName : g.instanceId;
                s.location = g.location.length > 0 ? g.location : g.instanceId;
            }
        }
    if (s.view.hasSnapshot == false)
        foreach (ref FriendInfo f; roster.all)
            if (f.userId == userId)
            {
                s.view.hasSnapshot = true;
                s.view.snapshot = f;
            }
    ProfileLookup p = link.lookupProfile(userId);
    s.view.state = p.state;
    s.view.profile = p.profile;
    s.view.error = p.error;
    // A stranger whose profile is not in hand goes by the name a moderation list has.
    if (s.view.hasSnapshot == false && s.view.profile.displayName.length == 0)
        foreach (ModerationEntry e; link.muted.get ~ link.blocked.get)
            if (e.userId == userId)
                s.view.profile.displayName = e.displayName;
    return s;
}

/// Pane of the friend `chosen` names: who they are, the profile behind them, your note, HISTORY, OPEN and
/// SELF-INVITE when they stand in an instance that can be joined, NOTIFY WHEN ONLINE, then mute, block and
/// unfriend, armed into `armed`. A friend can be put in `pins`. Rebuilt only when what it shows changes.
private Node friendPane(Link link, Signal!string chosen, Signal!string armed, Signal!(Pin[]) pins)
{
    Computed!FriendSubject subject = computed(() {
        string c = chosen.get;
        return friendSubject(link, paneKind(c) == PaneKind.person ? c : "");
    });
    Node head = column(gap: 10)();
    Node tail = column(gap: 10)();
    effect(() {
        FriendSubject s = subject.get;
        untracked(() {
            head.setChildren(friendLines(link, s, chosen, pins));
            tail.setChildren(friendActions(link, s, armed));
        });
    });
    // The note sits apart from both, so a roster change does not take the box being typed in.
    return scroll()(pagePad()(panel("pane")(
        column(gap: 10)(head, noteSlot(link, chosen), historySlot(link, chosen), tail))));
}

/// Who `s` is and what their profile says, at the top of the pane. CLOSE empties `chosen`, and a friend gets a
/// button for `pins`.
private Node[] friendLines(Link link, FriendSubject s, Signal!string chosen, Signal!(Pin[]) pins)
{
    ProfileView v = s.view;
    string name = v.displayName.length > 0 ? v.displayName : v.userId;
    string fileId = v.imageFileId;
    long fileVersion = v.imageVersion;
    Node[] corner = [button("CLOSE", onClick: () { chosen.set(""); }, variant: "field")];
    if (v.hasSnapshot && isDebugUser(v.userId) == false)
        corner ~= pinButton(pins, Pin.friend(v.userId), name);
    Node[] lines = [
        row(gap: 16, cross: CrossAlign.start)(
            faceView(paneFace, "faceLarge",
                () => FaceLook(true, name, link.face(fileId, fileVersion, PANE_FACE_SIZE, paneFacePixels))),
            expanded(column(gap: 8)(
                label(name, "title", wrap: true),
                row(gap: 12)(
                    statusDot(statusVariant(v.status)),
                    label(statusName(v.status), "strong"),
                    expanded(label(prettyPlatform(v.platform), "muted")),
                ),
            )),
            column(gap: 8, cross: CrossAlign.end)(corner),
        ),
    ];
    if (v.statusDescription.length > 0)
        lines ~= label(v.statusDescription, "muted", wrap: true);
    string who = pieces([v.profile.trustRank, v.pronouns, v.profile.moderator ? "VRChat Staff" : null,
        v.profile.troll ? "Flagged" : null]);
    if (who.length > 0)
        lines ~= label(who, "muted", wrap: true);
    Node[] more; /// under the rule, which is left out when nothing is
    final switch (v.state)
    {
    case ProfileState.pending:
        more ~= label("Loading profile", "muted");
        break;
    case ProfileState.failed:
        string id = v.userId;
        more ~= row(gap: 12)(
            expanded(label("Profile unavailable: " ~ v.error, "error", wrap: true)),
            button("RETRY", onClick: () { link.retryProfile(id); }, variant: "field"),
        );
        break;
    case ProfileState.ready:
        break;
    }

    void detail(string caption, string value)
    {
        if (value.length > 0)
            more ~= copyField(caption, () => value);
    }
    detail("World", s.world.length > 0 ? s.world : v.location == "private" ? "Private instance"
        : v.location == "traveling" ? "Traveling" : null);
    detail("Bio", v.bio);
    detail("Links", v.bioLinks.join("\n"));
    detail("Languages", languageList(v.profile.languages));
    detail("Joined", v.profile.dateJoined);
    if (more.length > 0)
        lines ~= hrule() ~ more;
    return lines;
}

/// OPEN and SELF-INVITE where `s` can be joined, then NOTIFY WHEN ONLINE and MANAGE, block and unfriend
/// arming into `armed`.
private Node[] friendActions(Link link, FriendSubject s, Signal!string armed)
{
    ProfileView v = s.view;
    string name = v.displayName.length > 0 ? v.displayName : v.userId;
    Node[] lines;
    if (s.location.length > 0)
        lines ~= joinLines(link, s.location);
    // An invented person has no moderation path, and nobody manages themselves.
    if (isDebugUser(v.userId) == false && v.userId != link.selfId.get)
    {
        if (v.hasSnapshot)
            lines ~= watchLines(link, v.userId);
        lines ~= manageLines(link, v.userId, name, v.hasSnapshot, armed);
    }
    return lines;
}

/// Your note on the person `chosen` names, rebuilt only when the person changes. Nothing for yourself or an
/// invented person.
private Node noteSlot(Link link, Signal!string chosen)
{
    Computed!string who = computed(() {
        string c = chosen.get;
        return paneKind(c) == PaneKind.person && isDebugUser(c) == false && c != link.selfId.get ? c : "";
    });
    Node slot = column()();
    effect(() {
        string id = who.get;
        untracked(() { slot.setChildren(id.length > 0 ? [noteLines(link, id)] : null); });
    });
    return slot;
}

/// Your note on `userId` under a rule with ADD NOTE or EDIT NOTE, or the box while editing.
private Node noteLines(Link link, string userId)
{
    Computed!ProfileLookup fetched = computed(() => link.lookupProfile(userId));
    Signal!bool editing = signal(false);
    Signal!string draft = signal("");
    // A save that landed closes the box, a refusal keeps it open with the reason.
    uint saves = link.noteSaved.peek;
    effect(() {
        uint n = link.noteSaved.get;
        if (n == saves)
            return;
        saves = n;
        untracked(() { editing.set(false); });
    });

    Node body = column(gap: 10)();
    effect(() {
        bool e = editing.get;
        untracked(() {
            body.setChildren(e ? noteEditor(link, userId, draft, fetched, editing)
                : noteView(link, draft, fetched, editing));
        });
    });
    return body;
}

/// The note as VRChat has it and the button that seeds `draft` from it and starts `editing`.
private Node[] noteView(Link link, Signal!string draft, Computed!ProfileLookup fetched, Signal!bool editing)
{
    Label text = label(() => fetched.get.profile.note.length > 0 ? fetched.get.profile.note : "None", wrap: true);
    effect(() { text.setVariant(fetched.get.profile.note.length > 0 ? null : "muted"); });
    Button edit = button("ADD NOTE", onClick: () {
        batch(() {
            draft.set(untracked(() => fetched.get).profile.note);
            link.noteError.set("");
            editing.set(true);
        });
    }, variant: "field", enabled: () => link.canEditNote() && fetched.get.state == ProfileState.ready,
        tooltip: "Only you see it, here and in VRChat");
    effect(() { edit.setCaption(fetched.get.profile.note.length > 0 ? "EDIT NOTE" : "ADD NOTE"); });
    return [
        hrule(),
        row(gap: 12, cross: CrossAlign.start)(
            expanded(column(gap: 4)(label("Note", "muted"), text)),
            edit,
        ),
    ];
}

/// The box for your note on `userId`, SAVE NOTE sending `draft` once it differs, and CANCEL ending `editing`.
private Node[] noteEditor(Link link, string userId, Signal!string draft, Computed!ProfileLookup fetched,
    Signal!bool editing)
{
    bool tooLong() => count(draft.get.strip) > PROFILE_NOTE_MAX;
    Label outcome = label(() => link.noteSaving.get ? "Saving" : link.noteError.get.length > 0
        ? "Failed: " ~ link.noteError.get : tooLong() ? format("At most %d characters.", PROFILE_NOTE_MAX) : "",
        wrap: true, live: Live.polite);
    effect(() { outcome.setVariant(link.noteSaving.get ? "muted" : "error"); });

    return [
        hrule(),
        label("Note", "muted"),
        sized(h: 120)(textArea(draft, placeholder: "Only you see it, here and in VRChat", wrap: true,
            accessName: "Note")),
        label(() => format("%d/%d", count(draft.get.strip), PROFILE_NOTE_MAX), "monoMuted"),
        row(gap: 16)(
            button("SAVE NOTE", onClick: () { link.saveNote(userId, draft.peek.strip); }, variant: "primary",
                enabled: () => link.canEditNote() && tooLong() == false
                    && draft.get.strip != fetched.get.profile.note),
            button("CANCEL", onClick: () { editing.set(false); }, enabled: () => link.noteSaving.get == false),
            expanded(outcome),
        ),
    ];
}

/// Places a HISTORY block lists before SHOW ALL.
private enum size_t HISTORY_SHOWN = 5;

/// HISTORY of the person `chosen` names, rebuilt when it changes. Nothing for yourself, an invented person, or a
/// vrcd-server too old to keep one.
private Node historySlot(Link link, Signal!string chosen)
{
    Computed!string who = computed(() {
        string c = chosen.get;
        return paneKind(c) == PaneKind.person && isDebugUser(c) == false && c != link.selfId.get
            && link.protocol.get >= PROTOCOL_HISTORY ? c : "";
    });
    Computed!HistoryLookup found = computed(() {
        string id = who.get;
        if (id.length == 0)
            return HistoryLookup.init;
        // An event that moves the history moves one of these, and the lookup asks again once the cache lets it.
        link.roster.get;
        link.location.get;
        return link.lookupHistory(id);
    });
    Signal!string allFor = signal(""); /// user ID whose places are all shown
    Node slot = column(gap: 10)();
    effect(() {
        string id = who.get;
        HistoryLookup h = found.get;
        bool all = allFor.get == id;
        untracked(() { slot.setChildren(id.length > 0 ? historyLines(link, id, h, all, allFor) : null); });
    });
    return slot;
}

/// Lines of `historySlot` for `userId` under a rule: time together, last online and offline, and the places in
/// `h`, all of them when `all`, else the first few and SHOW ALL setting `allFor`.
private Node[] historyLines(Link link, string userId, HistoryLookup h, bool all, Signal!string allFor)
{
    Node[] lines = [hrule(), label("HISTORY", "heading")];
    final switch (h.state)
    {
    case ProfileState.pending:
        return lines ~ label("Loading history", "muted");
    case ProfileState.failed:
        return lines ~ row(gap: 12)(
            expanded(label("History unavailable: " ~ h.error, "error", wrap: true)),
            button("RETRY", onClick: () { link.retryHistory(userId); }, variant: "field"),
        );
    case ProfileState.ready:
        break;
    }

    UserHistory x = h.profile;
    if (x.since == 0)
        return lines ~ label("Nothing recorded yet.", "muted");

    void add(string caption, string value)
    {
        if (value.length > 0)
            lines ~= field(caption, () => value);
    }
    string stamp(long unix) => unix > 0 ? localStamp(unix) : null;
    if (x.together)
    {
        add("Together", x.togetherSessions > 0
            ? durationText(x.togetherSeconds) ~ " over " ~ visitsText(x.togetherSessions)
            : x.togetherSince > 0 ? "None since " ~ localStamp(x.togetherSince) : "Not recorded yet");
        add("Last met", stamp(x.togetherLast));
    }
    add("Last online", stamp(x.lastOnline));
    add("Last offline", stamp(x.lastOffline));
    add("Recorded", "since " ~ localStamp(x.since));

    long now = clockNow().toUnixTime!long();
    size_t shown = all ? x.places.length : min(x.places.length, HISTORY_SHOWN);
    foreach (ref const(HistoryPlace) p; x.places[0 .. shown])
    {
        string name = p.worldName.length > 0 ? p.worldName : p.worldId.length > 0 ? p.worldId : p.location;
        lines ~= column(gap: 4)(
            label(name, "strong", wrap: true),
            label(localStamp(p.at) ~ ", " ~ stayText(p, now), "muted", wrap: true),
        );
    }
    if (shown < x.places.length)
        lines ~= row()(button(format("SHOW ALL %d", x.places.length), onClick: () { allFor.set(userId); },
            variant: "field"));
    if (x.partial)
        lines ~= label("vrcd-server was not always recording, so some times run short.", "muted", wrap: true);
    return lines;
}

/// OPEN and SELF-INVITE on instance `location` under a rule, and how the last one went.
private Node[] joinLines(Link link, string location)
{
    Button open = button("OPEN", onClick: () { link.join(location); }, variant: "primary",
        enabled: () => link.joining.get == false, tooltip: "Open the instance in VRChat, starting it if needed");
    effect(() { open.setCaption(link.joining.get ? "OPENING" : "OPEN"); });
    return [
        hrule(),
        row(gap: 16)(
            // As wide as OPENING, so SELF-INVITE stays put.
            sized(w: 132)(open),
            button("SELF-INVITE", onClick: () { link.selfInvite(location); },
                enabled: () => link.connected.get, tooltip: "Ask VRChat for an invite to this instance"),
        ),
        label(() => link.joinOutcome.get, "muted", wrap: true),
    ];
}

/// Width of the buttons under MANAGE, two fitting across a pane.
private enum float manageWidth = 180;

/// What `armed` holds while unfriending `userId` waits on a confirm. A block holds the bare ID, as the inbox's
/// Block does, so the same person armed in either reads as armed in both.
private string unfriendKey(string userId)
{
    return "unfriend:" ~ userId;
}

/// What `armed` holds while a friend request to `userId` waits on a confirm.
private string friendKey(string userId)
{
    return "friend:" ~ userId;
}

/// What the MANAGE lines of a pane show.
private struct ManageLook
{
    bool shown;   /// vrcd-server can moderate
    bool muted;   /// VRChat mutes them for you
    bool blocked; /// VRChat blocks them for you
    string request; /// a stranger's friend request: "none", "outgoing" or "incoming", or empty when not offered
    string armed; /// "block", "unfriend" or "friend" waiting on a confirm, or empty
}

/// MANAGE under a rule for `userId`, named `name`: for a stranger add friend, arming into `armed` first, or
/// cancel the request in one press, then mute and unmute in one press, block and, for a `friend`, unfriend
/// arming first. Armed, Cancel takes the pressed button's place and the confirm sits on the next line one
/// button further right, so a double press cancels. Unblock is one press, it undoes.
private Node manageLines(Link link, string userId, string name, bool friend, Signal!string armed)
{
    Node body = column(gap: 10)();
    ManageLook shown;
    bool built;
    effect(() {
        string a = armed.get;
        ManageLook l = ManageLook(link.protocol.get >= PROTOCOL_MODERATION, link.isMuted(userId),
            link.isBlocked(userId), friend ? null : friendRequest(link, userId),
            a == userId ? "block" : a == unfriendKey(userId) ? "unfriend" : a == friendKey(userId) ? "friend" : null);
        if (built && l == shown)
            return;
        built = true;
        shown = l;
        untracked(() { body.setChildren(l.shown ? manageButtons(link, userId, name, friend, l, armed) : null); });
    });
    return body;
}

/// Where a friend request between you and stranger `userId` stands: "none", "outgoing" or "incoming", or
/// empty while their profile is not in hand or vrcd-server cannot send one. Only the profile says.
private string friendRequest(Link link, string userId)
{
    if (link.protocol.get < PROTOCOL_FRIEND_REQUESTS)
        return null;
    ProfileLookup p = link.lookupProfile(userId);
    if (p.state != ProfileState.ready || p.profile.isFriend)
        return null;
    string s = p.profile.friendRequestStatus;
    return s.length == 0 ? "none" : s == "outgoing" || s == "incoming" ? s : null;
}

/// Lines of `manageLines` in look `l`.
private Node[] manageButtons(Link link, string userId, string name, bool friend, ManageLook l,
    Signal!string armed)
{
    bool delegate() can = () => link.canModerate();
    Node[] lines = [hrule(), label("MANAGE", "heading")];
    void armable(string kind, string caption, string verb, string key, string note)
    {
        lines ~= armableRows(armed, key, l.armed == kind, caption, note, verb ~ " " ~ name ~ "?",
            () { link.moderate(userId, kind); }, can);
    }

    // Armed like block, since the other side sees it. An incoming one is answered from the inbox.
    if (l.request == "none")
        lines ~= armableRows(armed, friendKey(userId), l.armed == "friend", "ADD FRIEND",
            "Send them a friend request.", "Send " ~ name ~ " a friend request?",
            () { link.moderate(userId, "friend_request"); }, can, "primary");
    else if (l.request == "outgoing")
        lines ~= manageRow(button("CANCEL REQUEST", onClick: () { link.moderate(userId, "cancel_friend_request"); },
            enabled: can), "Friend request sent, waiting on them.");
    else if (l.request == "incoming")
        lines ~= label("They sent you a friend request. Answer it from INBOX.", "muted", wrap: true);

    lines ~= manageRow(button(l.muted ? "UNMUTE" : "MUTE",
        onClick: () { link.moderate(userId, l.muted ? "unmute" : "mute"); }, enabled: can),
        l.muted ? "Muted, you do not hear them." : "Stop hearing them.");
    if (l.blocked)
        lines ~= manageRow(button("UNBLOCK", onClick: () { link.moderate(userId, "unblock"); }, enabled: can),
            "Blocked, neither of you sees the other.");
    else
        armable("block", "BLOCK", "Block", userId, "Hide each of you from the other.");
    // A stranger is not unfriended, and the roster is what says who is a friend.
    if (friend)
        armable("unfriend", "UNFRIEND", "Unfriend", unfriendKey(userId), "Take them off your friends list.");
    lines ~= label(() => link.moderating.get == userId ? "Waiting for VRChat" : link.moderationOutcome.get,
        "muted", wrap: true);
    return lines;
}

/// Lines of a MANAGE button arming into `armed` as `key`: `caption` with `note` beside it, or when `isArmed`
/// CANCEL in its place asking `question`, and the `caption` confirm running `fire` on the next line one button
/// further right in `confirmVariant`, so a double press cancels. Both wait on `can`.
private Node[] armableRows(Signal!string armed, string key, bool isArmed, string caption, string note,
    string question, void delegate() fire, bool delegate() can, string confirmVariant = "danger")
{
    if (isArmed == false)
        return [manageRow(button(caption, onClick: () { armed.set(key); }, enabled: can), note)];
    return [
        manageRow(button("CANCEL", onClick: () { armed.set(""); }), label(question, "strong", wrap: true)),
        row(gap: 16)(sized(w: manageWidth)(new Fixed(Size.init)), sized(w: manageWidth)(
            button(caption, onClick: () {
                armed.set("");
                fire();
            }, variant: confirmVariant, enabled: can))),
    ];
}

/// Button `b` at the manage width, then `note` beside it.
private Node manageRow(Node b, string note)
{
    return manageRow(b, label(note, "muted", wrap: true));
}

/// Button `b` at the manage width, then `note` beside it.
private Node manageRow(Node b, Node note)
{
    return row(gap: 16, cross: CrossAlign.center)(sized(w: manageWidth)(b), expanded(note));
}

/// Pane of the instance `chosen` names: the world, what kind of instance it is, your friends in it each opening
/// their own pane, and OPEN and SELF-INVITE when it can be joined. Rebuilt only when what it shows changes.
private Node instancePane(Link link, Signal!string chosen)
{
    InstanceGroup held; /// the open instance as last seen, kept once none of your friends are left in it
    Computed!InstanceGroup subject = computed(() {
        string c = chosen.get;
        InstanceGroup g;
        if (c.startsWith(instanceKey) == false)
            return g;
        g.instanceId = c[instanceKey.length .. $];
        bool found;
        foreach (ref InstanceGroup i; link.roster.get.instances)
            if (i.instanceId == g.instanceId)
            {
                g = i;
                found = true;
            }
        if (found == false && held.instanceId == g.instanceId)
        {
            g = held;
            g.friends = null;
            g.nUsers = -1;
        }
        held = g;
        return g;
    });
    Node body = column(gap: 10)();
    effect(() {
        InstanceGroup g = subject.get;
        untracked(() { body.setChildren(instanceLines(link, g, chosen)); });
    });
    return scroll()(pagePad()(panel("pane")(body)));
}

/// Lines of the pane for instance `g`. A friend's row opens their pane into `chosen`, CLOSE empties it.
private Node[] instanceLines(Link link, InstanceGroup g, Signal!string chosen)
{
    bool hidden = g.instanceId == "private";
    string title = hidden ? "Private" : g.worldName.length > 0 ? g.worldName : g.instanceId;
    string kind = hidden ? "Private or traveling" : pieces([instanceType(g.location), instanceRegion(g.location),
        g.nUsers >= 0 && g.capacity > 0 ? format("%d of %d in the instance", g.nUsers, g.capacity) : null]);
    Node[] lines = [
        row(gap: 16, cross: CrossAlign.start)(
            expanded(column(gap: 8)(
                label(title, "title", wrap: true),
                label(kind, "muted", wrap: true),
            )),
            button("CLOSE", onClick: () { chosen.set(""); }, variant: "field"),
        ),
        hrule(),
        label(g.friends.length > 0 ? plural(g.friends.length, "friend") : "None of your friends are here now",
            "heading"),
    ];
    foreach (ref FriendInfo f; g.friends)
        lines ~= instanceFriend(link, f, chosen);
    if (hidden == false && g.location.length > 0)
        lines ~= joinLines(link, g.location);
    return lines;
}

/// Row of friend `f` in an instance pane, opening their pane into `chosen`.
private Node instanceFriend(Link link, FriendInfo f, Signal!string chosen)
{
    return listItem(onClick: () { chosen.set(f.userId); })(row(gap: 12)(
        faceView(rowFace, "face", () => FaceLook(true, f.displayName,
            link.face(f.imageFileId, f.imageVersion, ROW_FACE_SIZE, rowFacePixels))),
        statusDot(statusVariant(f.status), spokenStatus(f.status)),
        expanded(label(f.displayName, "strong")),
    ));
}

/// Who may join instance `location`, in VRChat's words.
private string instanceType(string location)
{
    if (location.indexOf("~private(") >= 0)
        return location.indexOf("~canRequestInvite") >= 0 ? "Invite+" : "Invite";
    if (location.indexOf("~hidden(") >= 0)
        return "Friends+";
    if (location.indexOf("~friends(") >= 0)
        return "Friends";
    if (location.indexOf("~group(") >= 0)
    {
        if (location.indexOf("~groupAccessType(public)") >= 0)
            return "Group Public";
        if (location.indexOf("~groupAccessType(plus)") >= 0)
            return "Group+";
        return "Group";
    }
    return "Public";
}

/// Region of instance `location` upper-cased, or empty when it names none.
private string instanceRegion(string location)
{
    enum string tag = "~region(";
    ptrdiff_t at = location.indexOf(tag);
    if (at < 0)
        return null;
    string rest = location[at + tag.length .. $];
    ptrdiff_t end = rest.indexOf(')');
    return end < 0 ? null : rest[0 .. end].toUpper;
}

// Tags read off a location, whatever order they come in.
unittest
{
    assert(instanceType("wrld_a:1") == "Public");
    assert(instanceType("wrld_a:1~hidden(usr_b)~region(eu)") == "Friends+");
    assert(instanceType("wrld_a:1~friends(usr_b)") == "Friends");
    assert(instanceType("wrld_a:1~private(usr_b)~canRequestInvite~region(jp)") == "Invite+");
    assert(instanceType("wrld_a:1~private(usr_b)") == "Invite");
    assert(instanceType("wrld_a:1~group(grp_c)~groupAccessType(plus)") == "Group+");
    assert(instanceType("wrld_a:1~group(grp_c)") == "Group");
    assert(instanceRegion("wrld_a:1~region(use)~hidden(usr_b)") == "USE");
    assert(instanceRegion("wrld_a:1~region(eu") is null);
    assert(instanceRegion("wrld_a:1") is null);
}

/// The non-empty strings of `list`, joined by a dot.
private string pieces(string[] list)
{
    string r;
    foreach (string p; list)
        if (p.length > 0)
            r ~= r.length > 0 ? " · " ~ p : p;
    return r;
}

/// Side of a status dot.
private enum float statusDotSize = 20;

/// Status mark for panel variant `v`, `spoken` naming it for screen readers where no label does.
private Node statusDot(string v, string spoken = null)
{
    StatusMark mark = new StatusMark(statusDotSize);
    mark.show(v, spoken);
    return mark;
}

/// Status mark `side` across following the panel variant `v` returns, blank on null. `spoken` as for a fixed one.
private Node statusDot(string delegate() v, float side = statusDotSize, string delegate() spoken = null)
{
    StatusMark mark = new StatusMark(side);
    effect(() { mark.show(v(), spoken ? spoken() : null); });
    return mark;
}

/// Name of VRChat status `s` for screen readers, a friend without one being offline.
private string spokenStatus(string s)
{
    return s.length > 0 ? statusName(s) : "Offline";
}

/// Label and dot variant for VRChat status `s`.
private string statusVariant(string s)
{
    switch (s)
    {
    case "join me": return "joinMe";
    case "active":  return "active";
    case "ask me":  return "askMe";
    case "busy":    return "busy";
    default:        return "offline";
    }
}

// Inbox

/// Side of an action square, matching `[button.action]` in the theme.
private enum float actionSize = 64;

/// Width of an action square over its name at the default text size.
private enum float labelledWidth = 96;

/// Entries in `inbox` not shown yet.
private size_t unseen(InboxEntry[] inbox)
{
    size_t n;
    foreach (ref InboxEntry e; inbox)
        n += e.seen == false;
    return n;
}

/// Pending notifications in arrival order, oldest or newest first as saved, and never re-sorted otherwise. A
/// card from a person or a group opens their pane beside the list, an announcement opens the announcement, and
/// BOOP BACK opens its picker over the window of `tree`.
private Node inboxPage(Link link, Tree tree, WindowLayout layout)
{
    Signal!string armed = signal("");  /// what waits on a confirm, see `manageLines`
    Signal!string chosen = signal(""); /// open pane, see `paneKind`
    Signal!bool newest = pref!"inboxNewestFirst"(link);
    void delegate(NotificationInfo) boop = boopPicker(link, tree);
    InboxEntry[] ordered()
    {
        InboxEntry[] all = link.inbox.get;
        return newest.get ? all.retro.array : all;
    }
    Node list = keyedColumn(&ordered, (InboxEntry e) => format("%s#%d", e.info.id, e.revision),
        (InboxEntry e) => inboxCard(link, e.info, armed, chosen, boop));
    Node none = pad(all: 16)(label(() => link.connected.get ? "No notifications" : "Not connected", "muted"));
    Node body = pad()(none);
    effect(() { body.setChildren([link.inbox.get.length > 0 ? list : none]); });
    Flexible cards = expanded(column()(
        panel("header")(inboxHeader(link, newest, armed)),
        expanded(scroll()(body)),
    ));
    return withPane(link, layout, View.inbox, cards, chosen, armed);
}

/// What `armed` holds while DISMISS ALL waits on a confirm.
private enum string dismissAllKey = "dismiss-all";

/// Count, the order flipping `newest`, and DISMISS ALL, which arms through `armed` first.
private Node inboxHeader(Link link, Signal!bool newest, Signal!string armed)
{
    Button order = button("", onClick: () { newest.set(newest.peek == false); }, variant: "field",
        tooltip: "Order of the list");
    effect(() { order.setCaption(newest.get ? "NEWEST FIRST" : "OLDEST FIRST"); });
    Node idle = row(gap: 16, cross: CrossAlign.center)(
        expanded(label(() => plural(link.inbox.get.length, "notification"), "muted")),
        order,
        button("DISMISS ALL", onClick: () { armed.set(dismissAllKey); }, enabled: () => link.dismissable() > 0,
            variant: "field", tooltip: "Dismiss every notification VRChat lets go"),
    );
    // Cancel takes the place DISMISS ALL was in, so a double press cancels.
    Node arming = row(gap: 16, cross: CrossAlign.center)(
        expanded(label(() => format("Dismiss %s?", plural(link.dismissable(), "notification")), "strong")),
        button("DISMISS", onClick: () {
            armed.set("");
            link.dismissAll();
        }, variant: "fieldDanger", enabled: () => link.dismissable() > 0),
        button("CANCEL", onClick: () { armed.set(""); }, variant: "field"),
    );
    Node holder = pad()(idle);
    effect(() { holder.setChildren([armed.get == dismissAllKey ? arming : idle]); });
    return holder;
}

/// What the actions under an inbox entry depend on, besides the entry.
private struct ActionState
{
    bool pending; /// answered, waiting for the result
    bool canBoop; /// a boop vrcd-server can answer with one
    bool block;   /// from a person vrcd-server can block, not blocked yet
    bool armed;   /// Block pressed, waiting for a confirm
    bool labels;  /// names under the icons
}

/// Entry `n`: a spine coloured by its family, type and time, sender, message, then its actions. `armed` holds
/// the sender whose Block was pressed, `chosen` the open pane, and `boop` opens the boop picker. A card from a
/// person or group opens their pane and an announcement its post, or closes it when already open.
private Node inboxCard(Link link, NotificationInfo n, Signal!string armed, Signal!string chosen,
    void delegate(NotificationInfo) boop)
{
    Node head = label(headLine(n), "muted");
    // A fake answered by mistake for a real one, or the other way, is the danger, so it says what it is.
    if (isDebugNotification(n.id))
        head = row(gap: 10, cross: CrossAlign.center)(head,
            sized(w: 54)(panel("tagFake")(label("FAKE", "tagFake", align_: TextAlign.center))));
    Node[] lines = [head];
    string from = senderLine(n);
    if (from.length > 0)
        lines ~= label(from, "strong", wrap: true);
    if (n.message.length > 0)
        lines ~= label(n.message, wrap: true);
    Node actions = pad()(row()());
    ActionState shown;
    bool built;
    effect(() {
        ActionState s = actionState(link, n, armed.get);
        if (built && s == shown)
            return;
        built = true;
        shown = s;
        actions.setChildren([actionRow(link, n, s, armed, boop)]);
    });
    lines ~= actions;
    Node content = stack()(
        aligned(y: CrossAlign.stretch)(sized(w: 5)(panel(spineVariant(n.notificationType))(new Fixed(Size.init)))),
        pad(x: 24, y: 14)(column(gap: 6)(lines)),
    );
    // A group's notification names the group as its sender, and an announcement is there to be read.
    string sender = n.senderUserId;
    string opens = n.notificationType == "group.announcement" && sender.startsWith("grp_") ? postKey ~ sender
        : sender.startsWith("usr_") || sender.startsWith("grp_") ? sender : null;
    if (opens.length > 0)
        content = listItem(onClick: () { chosen.set(opens == chosen.peek ? "" : opens); },
            selected: () => chosen.get == opens, variant: "card")(content);
    return panel("card")(content);
}

/// Type and local time of `n`. A rule's entry is named by its rule.
private string headLine(ref const(NotificationInfo) n)
{
    string kind = n.notificationType == "vrcd.promoted" && n.title.length > 0 ? n.title
        : prettyNotifType(n.notificationType);
    return n.receivedAtUnix == 0 ? kind : kind ~ " · " ~ localStamp(n.receivedAtUnix);
}

/// UNIX time `unix` as local "MM-DD HH:MM".
private string localStamp(long unix)
{
    SysTime t = SysTime(unixTimeToStdTime(unix)).toLocalTime();
    return format("%02d-%02d %02d:%02d", t.month, t.day, t.hour, t.minute);
}

/// Who `n` is from, or a group notification's title, or empty when that only repeats the type.
private string senderLine(ref const(NotificationInfo) n)
{
    if (n.senderName.length > 0)
        return n.senderName;
    return n.title != prettyNotifType(n.notificationType) && n.notificationType != "vrcd.promoted" ? n.title : null;
}

/// Panel variant of the spine for notification type `type`.
private string spineVariant(string type)
{
    final switch (notifFamily(type))
    {
    case NotifFamily.friend: return "spineFriend";
    case NotifFamily.invite: return "spineInvite";
    case NotifFamily.ending: return "spineEnding";
    case NotifFamily.talk:   return "spineTalk";
    case NotifFamily.rule:   return "spineRule";
    case NotifFamily.group:  return "spineGroup";
    case NotifFamily.other:  return "spineOther";
    }
}

/// Actions state of `n` from the link, with `armedId` the sender whose Block was pressed.
private ActionState actionState(Link link, ref const(NotificationInfo) n, string armedId)
{
    import std.algorithm.searching : startsWith;

    ActionState s;
    foreach (ref InboxEntry e; link.inbox.get)
        if (e.info.id == n.id)
            s.pending = e.pending;
    bool person = n.senderUserId.startsWith("usr_");
    bool fake = isDebugNotification(n.id);
    s.canBoop = person && n.notificationType == "boop" && link.protocol.get >= PROTOCOL_BOOP;
    // A rule's entry names who it is about, not who sent it.
    // A block has no fake path, it would reach VRChat.
    s.block = person && fake == false && n.notificationType != "vrcd.promoted"
        && link.protocol.get >= PROTOCOL_MODERATION && link.isBlocked(n.senderUserId) == false;
    s.armed = s.block && armedId == n.senderUserId;
    s.labels = link.actionLabels.get;
    return s;
}

/// Square buttons for `n` in state `s`. VRChat's own responses first, Block last and so furthest from
/// Accept. Armed, Cancel takes the square Block was in, so a double press cancels, and the confirm sits on
/// the next row one square further right.
private Node actionRow(Link link, NotificationInfo n, ActionState s, Signal!string armed,
    void delegate(NotificationInfo) boop)
{
    if (s.pending)
        return sized(h: actionSize)(row()(label("Waiting for VRChat", "muted")));
    Node square(ActionIcon icon, string name, void delegate() onClick, string variant = null,
        bool delegate() enabled = null)
    {
        return actionButton(icon, name, onClick, variant, enabled, s.labels);
    }

    Node[] squares;
    if (s.canBoop)
        squares ~= square(ActionIcon.reply, "Boop back", () { boop(n); });
    foreach (NotificationResponse r; n.responses)
    {
        if (s.canBoop && isBoopResponse(r))
            continue;
        squares ~= square(responseIcon(r), prettyResponseLabel(r), responder(link, n, r));
    }
    // A v2 entry's own responses replace this, a group invite is not accepted as a friend request.
    if (n.responses.length == 0 && n.notificationType == "friendRequest")
        squares ~= square(ActionIcon.check, "Accept", () { link.respond(n, "accept"); });
    // An invite is answered by going there, VRChat's accept does nothing for one.
    if (n.location.length > 0)
        squares ~= square(ActionIcon.join, "Join", () { link.join(n.location); },
            enabled: () => link.joining.get == false);
    // VRChat clears some itself and refuses a dismiss for those.
    if (n.canDelete && hasOwnDismiss(n) == false)
        squares ~= square(ActionIcon.trash, "Dismiss", () { link.respond(n, "hide"); });
    if (s.block)
        squares ~= square(ActionIcon.ban, "Block", () { armed.set(n.senderUserId); });
    if (s.armed == false)
        return row(gap: 8)(squares);

    string who = n.senderName.length > 0 ? n.senderName : n.senderUserId;
    Node[] first = spacers(squares.length - 1, s.labels);
    first ~= square(ActionIcon.cross, "Cancel", () { armed.set(""); }, "action");
    first ~= label("Block " ~ who ~ "?", "strong");
    Node[] second = spacers(squares.length, s.labels);
    second ~= button("BLOCK", onClick: () {
        armed.set("");
        link.blockSender(n);
    }, variant: "danger", enabled: () => link.canModerate());
    return column(gap: 8, cross: CrossAlign.start)(row(gap: 8)(first), row(gap: 8)(second));
}

/// Handler sending response `r` of `n`.
private void delegate() responder(Link link, NotificationInfo n, NotificationResponse r)
{
    return () { link.respond(n, "respond", r.type, r.data); };
}

/// Icon button `name`, tinted by what it does unless `variant` says otherwise, pressable while `enabled`, and over
/// its name when `labelled`.
private Node actionButton(ActionIcon icon, string name, void delegate() onClick, string variant,
    bool delegate() enabled, bool labelled)
{
    if (variant is null)
        variant = icon == ActionIcon.check || icon == ActionIcon.join ? "actionYes"
            : icon == ActionIcon.cross || icon == ActionIcon.ban ? "actionNo" : "action";
    Button b = button("", onClick: onClick, icon: actionIcon(icon), variant: variant, tooltip: name, accessName: name,
        enabled: enabled);
    if (labelled == false)
        return b;
    // The button already has the name for screen readers.
    return new TextSized(labelledWidth, float.nan, column(gap: 4, cross: CrossAlign.center)(b,
        new Unspoken(label(name, "caption", wrap: true, align_: TextAlign.center))));
}

/// `n` empty squares, holding places in an action row, `labelled` or not.
private Node[] spacers(size_t n, bool labelled)
{
    Node[] r;
    foreach (size_t i; 0 .. n)
        r ~= labelled ? new TextSized(labelledWidth, float.nan, new Fixed(Size.init))
            : sized(w: actionSize, h: actionSize)(new Fixed(Size.init));
    return r;
}

/// Picture for `icon`, decoded once.
private Icon actionIcon(ActionIcon icon)
{
    static Icon[ActionIcon.max + 1] decoded;
    static bool[ActionIcon.max + 1] done;
    if (done[icon] == false)
    {
        decoded[icon] = pngIcon(actionPng(icon));
        done[icon] = true;
    }
    return decoded[icon];
}

/// PNG of `icon`.
private string actionPng(ActionIcon icon)
{
    final switch (icon)
    {
    case ActionIcon.check:     return import("res/icons/check.png");
    case ActionIcon.cross:     return import("res/icons/cross.png");
    case ActionIcon.trash:     return import("res/icons/trash.png");
    case ActionIcon.ban:       return import("res/icons/ban.png");
    case ActionIcon.bellSlash: return import("res/icons/bellslash.png");
    case ActionIcon.join:      return import("res/icons/join.png");
    case ActionIcon.reply:     return import("res/icons/reply.png");
    case ActionIcon.dots:      return import("res/icons/dots.png");
    }
}

/// Boop picker over the window of `tree`, returning what opens it for a boop. A press selects and only BOOP
/// sends, since a mis-press in a grid of sixty names would otherwise reach somebody.
private void delegate(NotificationInfo) boopPicker(Link link, Tree tree)
{
    Signal!NotificationInfo target = signal(NotificationInfo.init);
    Signal!BoopPick chosen = signal(BoopPick.init);
    // NOTE: Plain boop kept out of the loop. Choosing between `BoopPick.init` and `BoopPick(...)` with `?:` there
    // crashes DMD 2.110 in codegen.
    Node[] names = [emojiItem(chosen, "Plain boop", BoopPick.init)];
    foreach (size_t i, string name; BOOP_EMOJI)
        names ~= emojiItem(chosen, name, BoopPick(BOOP_EMOJI_IDS[i]));
    Node pictures = column(gap: 10)();
    effect(() {
        Shelf sh = link.shelves[InvSection.emoji].get;
        // A fake is answered by the link, whatever the server speaks.
        bool items = link.protocol.get >= PROTOCOL_BOOP_ITEMS || isDebugNotification(target.get.id);
        untracked(() { pictures.setChildren(boopPictures(link, chosen, sh, items)); });
    });
    Dialog d = dialog("Boop back", buttons: ["CANCEL", "BOOP"], primary: 1, width: 760, onClose: (int b) {
        BoopPick p = chosen.peek;
        if (b == 1)
            link.boopBack(target.peek, p.emojiId, p.emojiVersion, p.itemId);
    })(column(gap: 10)(
        label(() => "Pick what " ~ (target.get.senderName.length > 0 ? target.get.senderName : "they") ~ " gets.",
            "muted"),
        sized(h: 400)(scroll()(column(gap: 10)(
            pictures,
            label("BUILT-IN", "heading"),
            grid(minCell: 160, gap: 4)(names),
        ))),
    ));
    return (NotificationInfo n) {
        batch(() {
            target.set(n);
            chosen.set(BoopPick.init);
        });
        link.listShelf(InvSection.emoji);
        d.open(tree);
    };
}

/// What a boop is sent with. All empty is a plain boop.
private struct BoopPick
{
    string emojiId;    /// built-in `default_<name>` or uploaded `file_...`
    long emojiVersion; /// version of an uploaded emoji
    string itemId;     /// exclusive emoji, `inv_...`
}

/// Picker groups for the emoji you uploaded and, with `items`, the exclusive ones in shelf `sh`, choosing into
/// `chosen`. Empty when there are neither.
private Node[] boopPictures(Link link, Signal!BoopPick chosen, Shelf sh, bool items)
{
    Node[] groups;
    void group(string title, Node body)
    {
        groups ~= label(title, "heading");
        groups ~= body;
    }
    Node[] mine;
    foreach (ref ContentFile f; sh.files)
        if (f.fileVersion > 0)
            mine ~= emojiPicture(link, chosen, BoopPick(f.fileId, f.fileVersion), f.name, f.fileId, f.fileVersion);
    if (mine.length > 0)
        group("YOUR EMOJI", grid(minCell: 120, gap: 4)(mine));
    else if (sh.error.length > 0)
        group("YOUR EMOJI", label(sh.error, "muted", wrap: true));
    else if (sh.loading)
        group("YOUR EMOJI", label("Loading", "muted"));
    if (items == false)
        return groups;
    Node[] given;
    foreach (ref InventoryEntry it; sh.exclusive)
        given ~= emojiPicture(link, chosen, BoopPick(null, 0, it.id), it.name, it.imageFileId, it.imageVersion);
    if (given.length > 0)
        group("EXCLUSIVE", grid(minCell: 120, gap: 4)(given));
    else if (sh.exclusiveError.length > 0)
        group("EXCLUSIVE", label(sh.exclusiveError, "muted", wrap: true));
    return groups;
}

/// Picker entry `name`, choosing `pick` into `chosen`.
private Node emojiItem(Signal!BoopPick chosen, string name, BoopPick pick)
{
    return listItem(onClick: () { chosen.set(pick); }, selected: () => chosen.get == pick)(label(name));
}

/// Picker entry showing picture `fileId` at `fileVersion` over `name`, choosing `pick` into `chosen`.
private Node emojiPicture(Link link, Signal!BoopPick chosen, BoopPick pick, string name, string fileId,
    long fileVersion)
{
    Image pic()
    {
        return link.face(fileId, fileVersion, THUMB_SIZE, 0);
    }
    return listItem(onClick: () { chosen.set(pick); }, selected: () => chosen.get == pick, variant: "thumb")(
        column(gap: 4)(
            sized(h: 96)(stack(x: CrossAlign.stretch, y: CrossAlign.stretch)(
                panel("thumb")(new Fixed(Size.init)),
                imageView(&pic, Fit.contain),
            )),
            label(shortCaption(name.length > 0 ? name : "Untitled", 14), "caption", align_: TextAlign.center),
        ));
}

// Stuff

/// STUFF section titles, by `InvSection`.
private immutable string[INV_SECTIONS] shelfTitles = ["GALLERY", "ICONS", "STICKERS", "EMOJI", "PRINTS", "ITEMS"];

/// Thumbnail asked for behind a grid cell.
private enum int THUMB_SIZE = 256;

/// Narrowest a grid cell gets.
private enum float cellMinWidth = 170;

/// Height of the picture in a grid cell.
private enum float cellPicture = 140;

/// Space between grid cells.
private enum float cellGap = 8;

/// Most cells across a grid row.
private enum size_t cellsMax = 8;

/// Height of the picture over the STUFF pane.
private enum float panePicture = 360;

/// Prefix of a file in the STUFF pane key, ahead of its ID.
private enum string fileKey = "file:";

/// Prefix of a print in the STUFF pane key, ahead of its ID.
private enum string printKey = "print:";

/// Prefix of an inventory item in the STUFF pane key, ahead of its ID.
private enum string itemKey = "item:";

/// One entry of the STUFF grid.
private struct StuffCell
{
    string key;       /// pane key, see `fileKey`
    string fileId;    /// picture, or empty
    long fileVersion; /// version of that picture
    string caption;   /// name under the picture
}

/// Line of the STUFF grid: a heading, a note, LOAD MORE, or a row of cells.
private struct StuffRow
{
    string key;        /// unique in the grid
    string heading;    /// group heading, or empty
    string note;       /// muted line, or empty
    bool more;         /// LOAD MORE
    StuffCell[] cells; /// pictures across
    size_t span;       /// cells a full row holds
}

/// Your uploads, prints and items, a section at a time under a strip, in a grid of pictures. A picture opens its
/// pane beside the grid. A PNG dropped on the window or picked with CHOOSE FILE goes into `picked`, uploaded to
/// the open section with UPLOAD, `first` at the start. Sections are listed once the view is open and the link
/// allows, and again after a change.
private Node stuffPage(Link link, WindowLayout layout, Host host, Signal!string picked, size_t first)
{
    Signal!size_t section = signal(first);
    Signal!string chosen = signal(""); /// open pane, see `fileKey`
    Signal!string armed = signal("");  /// delete waiting on a confirm
    Signal!string note = signal("");   /// note for a print upload
    InvSection open()
    {
        return cast(InvSection) section.get;
    }
    effect(() {
        section.get;
        untracked(() {
            chosen.set("");
            armed.set("");
        });
    });
    effect(() {
        InvSection s = open();
        Shelf sh = link.shelves[s].get;
        if (layout.view.get == View.stuff && link.connected.get && sh.loading == false
            && (sh.loaded == false || sh.stale))
            untracked(() { link.listShelf(s); });
    });
    // An upload that went through is done with its file.
    bool sent;
    effect(() {
        bool now = link.uploading.get;
        if (sent && now == false && link.stuffFailed.peek == false)
            untracked(() {
                picked.set("");
                note.set("");
            });
        sent = now;
    });
    Computed!size_t across = computed(() {
        float w = host.windowSize().w - barWidth - 40 - scrollBar;
        if ((chosen.get.length > 0 || layout.aside.get.length > 0) && layout.wide.get)
            w -= layout.paneWidth.get + 8;
        size_t n = w > cellMinWidth ? cast(size_t)((w + cellGap) / (cellMinWidth + cellGap)) : 1;
        return min(n, cellsMax);
    });
    Flexible grid = expanded(scroll()(pagePad()(virtualList!(string, StuffRow)(
        items: () => stuffRows(link.shelves[open()].get, open(), across.get),
        key: (StuffRow r) => r.key,
        row: (StuffRow delegate() r) => stuffLine(link, r, &open, chosen)))));
    Node list = column()(stuffHeader(link, host, &open, picked, note, chosen), grid);
    Node pane = expanded(stuffPane(link, &open, chosen, armed));
    onePane(layout, View.stuff, () => chosen.get.length > 0, () { chosen.set(""); });
    Node body = besidePane(layout, expanded(list), () => chosen.get.length > 0 ? pane : null);
    return column()(tabBar(() => shelfStrip(link), section), expanded(body));
}

/// Section titles, each counted once it has landed.
private string[] shelfStrip(Link link)
{
    string[] titles;
    foreach (size_t i, string t; shelfTitles)
    {
        Shelf sh = link.shelves[i].get;
        size_t n = sh.files.length + sh.prints.length + sh.items.length + sh.exclusive.length;
        titles ~= sh.loaded && n > 0 ? format("%s  %d", t, n) : t;
    }
    return titles;
}

/// Bar over the grid of section `open`: what it holds with REFRESH, and for a section taking uploads the file in
/// `picked` with CHOOSE FILE and UPLOAD, a print with its `note`. What came of the last action shows while no
/// pane in `chosen` shows it.
private Node stuffHeader(Link link, Host host, InvSection delegate() open, Signal!string picked, Signal!string note,
    Signal!string chosen)
{
    Label count = label(() => shelfCount(link, open()), "muted", live: Live.polite);
    effect(() {
        Shelf sh = link.shelves[open()].get;
        count.setVariant(sh.error.length > 0 && sh.loading == false ? "error" : "muted");
    });
    Node top = row(gap: 16, cross: CrossAlign.center)(
        expanded(count),
        button("REFRESH", onClick: () { link.refreshShelf(open()); }, variant: "field",
            enabled: () => link.connected.get && link.shelves[open()].get.loading == false),
    );
    Node noteBox = sized(w: 240)(textBox(note, "Note"));
    Node noteSlot = row()();
    Node uploads = row(gap: 12, cross: CrossAlign.center)(
        button("CHOOSE FILE", onClick: () {
            host.fileDialog(FileDialogKind.open, (string[] paths) {
                if (paths.length > 0)
                    picked.set(paths[0]);
            }, [FileFilter("PNG pictures", "png")]);
        }, variant: "field"),
        expanded(label(() => picked.get.length > 0 ? baseName(picked.get) : "Or drop a PNG", "muted", wrap: true)),
        noteSlot,
        button("UPLOAD", onClick: () { link.upload(open(), picked.peek, note.peek.strip); }, variant: "primary",
            enabled: () => picked.get.length > 0 && link.canActOnStuff()),
    );
    Node uploadSlot = column()();
    string saying()
    {
        return link.uploading.get ? "Uploading" : chosen.get.length > 0 ? "" : link.stuffOutcome.get;
    }
    Label said = label(&saying, "muted", wrap: true, live: Live.polite);
    effect(() { said.setVariant(link.stuffFailed.get ? "error" : "muted"); });
    Node saidSlot = column()();
    effect(() { saidSlot.setChildren(saying().length > 0 ? [cast(Node) said] : null); });
    effect(() {
        InvSection s = open();
        noteSlot.setChildren(s == InvSection.prints ? [noteBox] : null);
        uploadSlot.setChildren(s == InvSection.items ? null : [uploads]);
    });
    return panel("header")(column(gap: 8)(top, uploadSlot, saidSlot));
}

/// What section `s` holds, or where its listing stands.
private string shelfCount(Link link, InvSection s)
{
    Shelf sh = link.shelves[s].get;
    if (link.connected.get == false)
        return "Not connected";
    if (sh.loading && sh.loaded == false)
        return "Loading";
    if (sh.error.length > 0)
        return sh.error;
    final switch (s) with (InvSection)
    {
    case gallery, icons, stickers, emoji:
        string n = plural(sh.files.length, "file");
        // Said only once there are some, as a server too old to list them would report none.
        return sh.exclusive.length > 0 ? format("%s, %d exclusive", n, sh.exclusive.length) : n;
    case prints:
        return plural(sh.prints.length, "print");
    case items:
        return format("%d of %s", sh.items.length, plural(cast(size_t) sh.total, "item"));
    }
}

/// Lines of the grid for section `s` as `sh` holds it, `across` cells to a row.
private StuffRow[] stuffRows(Shelf sh, InvSection s, size_t across)
{
    StuffRow[] rows;
    void cells(StuffCell[] all)
    {
        for (size_t i = 0; i < all.length; i += across)
        {
            StuffCell[] r = all[i .. min(i + across, all.length)];
            rows ~= StuffRow(r[0].key, null, null, false, r, across);
        }
    }
    void heading(string text)
    {
        rows ~= StuffRow("h:" ~ text, text);
    }
    final switch (s) with (InvSection)
    {
    case gallery, icons, stickers, emoji:
        bool grouped = sh.exclusive.length > 0 || sh.exclusiveError.length > 0 || sh.exclusiveLoading;
        if (grouped)
            heading("UPLOADED");
        StuffCell[] files;
        foreach (ref ContentFile f; sh.files)
            files ~= StuffCell(fileKey ~ f.fileId, f.fileId, f.fileVersion, f.name);
        cells(files);
        if (sh.more)
            rows ~= StuffRow("more", null, null, true);
        if (grouped)
        {
            heading("EXCLUSIVE");
            if (sh.exclusiveError.length > 0)
                rows ~= StuffRow("x:error", null, sh.exclusiveError);
            else if (sh.exclusiveLoading && sh.exclusive.length == 0)
                rows ~= StuffRow("x:loading", null, "Loading");
            StuffCell[] given;
            foreach (ref InventoryEntry it; sh.exclusive)
                given ~= StuffCell(itemKey ~ it.id, it.imageFileId, it.imageVersion, it.name);
            cells(given);
        }
        break;
    case prints:
        StuffCell[] list;
        foreach (ref PrintEntry p; sh.prints)
            list ~= StuffCell(printKey ~ p.printId, p.fileId, p.fileVersion,
                p.note.length > 0 ? p.note : p.worldName);
        cells(list);
        break;
    case items:
        // Grouped by kind, kinds in the order they first come up.
        string[] kinds;
        foreach (ref InventoryEntry it; sh.items)
            if (kinds.canFind(itemKind(it)) == false)
                kinds ~= itemKind(it);
        foreach (string k; kinds)
        {
            heading(k.toUpper);
            StuffCell[] list;
            foreach (ref InventoryEntry it; sh.items)
                if (itemKind(it) == k)
                    list ~= StuffCell(itemKey ~ it.id, it.imageFileId, it.imageVersion, it.name);
            cells(list);
        }
        break;
    }
    if (rows.length == 0 && sh.loaded)
        rows ~= StuffRow("none", null, "Nothing here yet");
    return rows;
}

// Rows split at the width, headings only once there are two groups to tell apart.
unittest
{
    Shelf sh;
    sh.loaded = true;
    foreach (string id; ["a", "b", "c"])
        sh.files ~= ContentFile("file_" ~ id, id, 1);
    StuffRow[] r = stuffRows(sh, InvSection.stickers, 2);
    assert(r.length == 2 && r[0].cells.length == 2 && r[1].cells.length == 1 && r[0].heading.length == 0);
    sh.exclusive ~= InventoryEntry("inv_x", "x");
    r = stuffRows(sh, InvSection.stickers, 2);
    assert(r[0].heading == "UPLOADED" && r[3].heading == "EXCLUSIVE" && r[4].cells[0].key == itemKey ~ "inv_x");
    assert(stuffRows(Shelf.init, InvSection.prints, 4).length == 0);
    sh = Shelf.init;
    sh.loaded = true;
    assert(stuffRows(sh, InvSection.items, 4)[0].note.length > 0);
}

/// The kind an item is grouped under: VRChat's label for its type, the type, or "Other".
private string itemKind(ref const(InventoryEntry) it)
{
    if (it.itemTypeLabel.length > 0)
        return it.itemTypeLabel;
    if (it.itemType.length > 0)
        return it.itemType;
    return "Other";
}

/// Grid line following `r`, its cells opening their pane into `chosen`. LOAD MORE asks for more of `open`.
private Node stuffLine(Link link, StuffRow delegate() r, InvSection delegate() open, Signal!string chosen)
{
    Node holder = column()();
    effect(() {
        StuffRow x = r();
        untracked(() {
            Node n;
            if (x.heading.length > 0)
                n = pad(x: 4, y: 10)(label(x.heading, "heading"));
            else if (x.note.length > 0)
                n = pad(x: 4, y: 10)(label(x.note, "muted", wrap: true));
            else if (x.more)
                n = pad(y: 8)(row()(button("LOAD MORE", onClick: () { link.moreFiles(open()); },
                    enabled: () => link.shelves[open()].get.loading == false)));
            else
            {
                Node[] across;
                foreach (StuffCell c; x.cells)
                    across ~= expanded(stuffCell(link, c, chosen));
                // A short last row keeps its cells the width of the rest.
                foreach (size_t i; x.cells.length .. max(x.cells.length, x.span))
                    across ~= expanded(new Fixed(Size.init));
                n = pad(y: cellGap / 2)(row(gap: cellGap, cross: CrossAlign.start)(across));
            }
            holder.setChildren([n]);
        });
    });
    return holder;
}

/// Grid cell of `c`: its picture over its name, opening its pane into `chosen` or closing it again.
private Node stuffCell(Link link, StuffCell c, Signal!string chosen)
{
    Image pic()
    {
        return link.face(c.fileId, c.fileVersion, THUMB_SIZE, 0);
    }
    return listItem(onClick: () { chosen.set(chosen.peek == c.key ? "" : c.key); },
        selected: () => chosen.get == c.key, variant: "thumb")(column(gap: 6)(
        sized(h: cellPicture)(stack(x: CrossAlign.stretch, y: CrossAlign.stretch)(
            panel("thumb")(new Fixed(Size.init)),
            imageView(&pic, Fit.contain),
            aligned(x: CrossAlign.center, y: CrossAlign.center)(
                label(c.fileId.length > 0 ? "" : "No picture", "muted")),
        )),
        label(shortCaption(c.caption.length > 0 ? c.caption : "Untitled"), "caption", align_: TextAlign.center),
    ));
}

/// `s` cut to `n` characters with an ellipsis, since a label does not shorten itself.
private string shortCaption(string s, size_t n = 20)
{
    size_t seen;
    foreach (size_t i, dchar ch; s)
        if (seen++ == n)
            return s[0 .. i] ~ "…";
    return s;
}

// Cut by characters, not bytes.
unittest
{
    assert(shortCaption("abc", 3) == "abc");
    assert(shortCaption("abcd", 3) == "abc…");
    assert(shortCaption("ëëëë", 2) == "ëë…");
}

/// What the STUFF pane is about: the entry `chosen` names in the open section, as the shelf holds it.
private struct StuffSubject
{
    string key;          /// pane key, empty when nothing is open
    InvSection section;  /// section it was opened from
    ContentFile file;    /// a file you uploaded
    PrintEntry print;    /// a print
    InventoryEntry item; /// an item, or a sticker or emoji VRChat gave you
    bool deleteArmed;    /// DELETE waits on its confirm
}

/// Pane of the STUFF entry `chosen` names in section `open`: the full-size picture, what it is, and what can be
/// done with it, DELETE arming into `armed`. Rebuilt only when what it shows changes.
private Node stuffPane(Link link, InvSection delegate() open, Signal!string chosen, Signal!string armed)
{
    Computed!StuffSubject subject = computed(() {
        StuffSubject s;
        string c = chosen.get;
        if (c.length == 0)
            return s;
        s.section = open();
        Shelf sh = link.shelves[s.section].get;
        bool found;
        if (c.startsWith(fileKey))
            foreach (ref ContentFile f; sh.files)
                if (fileKey ~ f.fileId == c)
                {
                    s.file = f;
                    found = true;
                }
        if (c.startsWith(printKey))
            foreach (ref PrintEntry p; sh.prints)
                if (printKey ~ p.printId == c)
                {
                    s.print = p;
                    found = true;
                }
        if (c.startsWith(itemKey))
            foreach (ref InventoryEntry it; sh.items ~ sh.exclusive)
                if (itemKey ~ it.id == c)
                {
                    s.item = it;
                    found = true;
                }
        // Gone from the list, deleted most likely.
        if (found == false)
            return StuffSubject.init;
        s.key = c;
        s.deleteArmed = armed.get == c;
        return s;
    });
    Node body = column(gap: 10)();
    effect(() {
        StuffSubject s = subject.get;
        untracked(() { body.setChildren(s.key.length > 0 ? stuffLines(link, s, chosen, armed) : null); });
    });
    return scroll()(pagePad()(panel("pane")(body)));
}

/// Lines of the STUFF pane for `s`. CLOSE empties `chosen`, DELETE arms into `armed`.
private Node[] stuffLines(Link link, StuffSubject s, Signal!string chosen, Signal!string armed)
{
    bool asItem = s.key.startsWith(itemKey);
    bool asPrint = s.key.startsWith(printKey);
    string fileId = asItem ? s.item.imageFileId : asPrint ? s.print.fileId : s.file.fileId;
    long ver = asItem ? s.item.imageVersion : asPrint ? s.print.fileVersion : s.file.fileVersion;
    string id = asItem ? s.item.id : asPrint ? s.print.printId : s.file.fileId;
    string name = asItem ? s.item.name : asPrint ? (s.print.note.length > 0 ? s.print.note : s.print.worldName)
        : s.file.name;

    // The thumbnail already in hand stands in while the full size comes down the link.
    Image shown()
    {
        Image full = link.original(fileId, ver);
        return full ? full : link.face(fileId, ver, THUMB_SIZE, 0);
    }
    Node[] lines = [
        row(gap: 16, cross: CrossAlign.start)(
            expanded(label(name.length > 0 ? name : "Untitled", "title", wrap: true)),
            button("CLOSE", onClick: () { chosen.set(""); }, variant: "field"),
        ),
    ];
    if (fileId.length > 0)
        lines ~= sized(h: panePicture)(imageView(&shown, Fit.contain));
    else
        lines ~= label("No picture", "muted");

    Node[] facts;
    void fact(string caption, string value)
    {
        if (value.length > 0)
            facts ~= copyField(caption, () => value);
    }
    if (asItem)
    {
        fact("Kind", itemKind(s.item));
        fact("About", s.item.description);
        fact("Worn in", s.item.equipSlot);
    }
    else if (asPrint)
    {
        fact("Note", s.print.note);
        fact("World", s.print.worldName);
        fact("Taken", isoDay(s.print.timestamp));
    }
    else
        fact("Type", s.file.mimeType);
    fact("ID", id);
    lines ~= hrule() ~ facts;

    bool delegate() can = () => link.canActOnStuff();
    lines ~= [hrule(), label("MANAGE", "heading")];
    if (s.section == InvSection.icons && asItem == false)
    {
        lines ~= manageRow(button("SET AS ICON", onClick: () { link.stuffAction("set_icon", id); }, enabled: can),
            "Show it as your profile picture. Needs VRC+.");
        lines ~= manageRow(button("CLEAR ICON", onClick: () { link.stuffAction("set_icon", ""); }, enabled: can),
            "Go back to your avatar's picture.");
    }
    if (asItem)
    {
        bool equippable = s.item.flags.canFind("equippable");
        if (equippable && s.item.equipSlot.length > 0)
        {
            string slot = s.item.equipSlot;
            lines ~= manageRow(button("EQUIP", onClick: () { link.stuffAction("equip", id, slot); }, enabled: can),
                "Wear it in " ~ slot ~ ".");
            lines ~= manageRow(button("UNEQUIP", onClick: () { link.stuffAction("unequip", id, slot); },
                enabled: can), "Take it off.");
        }
        if (s.item.flags.canFind("consumable"))
            lines ~= manageRow(button("USE", onClick: () { link.stuffAction("consume", id); }, enabled: can),
                "Use it up.");
    }
    if (fileId.length > 0)
        lines ~= manageRow(button("DOWNLOAD", onClick: () { link.saveOriginal(fileId, ver, name); },
            enabled: () => link.canSaveOriginal(fileId, ver)), "Save the full-size picture to your Downloads.");
    // What VRChat gave you is not yours to delete.
    if (asItem == false)
        lines ~= armableRows(armed, s.key, s.deleteArmed, "DELETE", "Delete it from VRChat.",
            "Delete " ~ (name.length > 0 ? name : "this") ~ " for good?",
            () { link.stuffAction(asPrint ? "delete_print" : "delete_file", id); }, can);
    Label said = label(() => link.stuffActing.get.length > 0 ? "Waiting for VRChat" : link.stuffOutcome.get,
        "muted", wrap: true, live: Live.polite);
    effect(() { said.setVariant(link.stuffFailed.get && link.stuffActing.get.length == 0 ? "error" : "muted"); });
    lines ~= said;
    return lines;
}

// Tools

/// Width of the buttons at the right of a tools pane, so their edges line up.
private enum float toolButtonWidth = 130;

/// View `view` over the list `list` makes, whose rows open their person, group or rule into the signal it is
/// given. `pane` is the one open at the start.
private Node listPage(Link link, WindowLayout layout, View view, string pane, Node delegate(Signal!string) list)
{
    Signal!string chosen = signal(pane); /// open pane, see `paneKind`
    Signal!string armed = signal("");    /// what waits on a confirm, see `manageLines`
    return withPane(link, layout, view, expanded(list(chosen)), chosen, armed);
}

/// Every friend, online or not, by name and narrowed by a search. A row opens their pane into `chosen`.
private Node friendList(Link link, Signal!string chosen, ViewKeys keys)
{
    Signal!string query = signal("");
    RosterRow[] rows()
    {
        string q = query.get;
        RosterRow[] r;
        foreach (ref FriendInfo f; link.roster.get.all)
            if (q.length == 0 || hasText(f.displayName, q))
                r ~= friendRow("all", f);
        if (r.length == 0)
            r ~= RosterRow("none", true, q.length > 0 ? "Nobody matches" : "No friends yet", null);
        return r;
    }
    string count()
    {
        size_t all = link.roster.get.all.length;
        size_t shown;
        string q = query.get;
        foreach (ref FriendInfo f; link.roster.get.all)
            shown += q.length == 0 || hasText(f.displayName, q);
        return shown == all ? plural(all, "friend") : format("%d of %s", shown, plural(all, "friend"));
    }
    return column()(
        panel("header")(row(gap: 16, cross: CrossAlign.center)(
            expanded(keys.search[View.friends] = textBox(query, "Search friends"), 3),
            expanded(label(&count, "muted"), 2),
        )),
        expanded(scroll()(virtualList!(string, RosterRow)(
            items: &rows,
            key: (RosterRow r) => r.key,
            row: (RosterRow delegate() r) => rosterRow(link, r, chosen)))),
    );
}

/// People VRChat blocks for you when `blocks`, mutes otherwise, with REFRESH and the undo on each row. A row
/// opens the person's pane into `chosen`.
private Node moderatedList(Link link, Signal!string chosen, bool blocks)
{
    Signal!bool acted = signal(false); /// an UNMUTE or UNBLOCK went out from this list since the last REFRESH
    ModerationEntry[] entries()
    {
        return blocks ? link.blocked.get : link.muted.get;
    }
    string state()
    {
        if (link.moderationsLoading.get)
            return "Loading";
        if (link.moderationsError.get.length > 0)
            return "Could not fetch the list: " ~ link.moderationsError.get;
        if (link.connected.get && link.protocol.get < PROTOCOL_MODERATION)
            return "vrcd-server is too old for mutes and blocks";
        if (link.moderationsLoaded.get == false)
            return link.connected.get ? "Not fetched yet" : "Not connected";
        if (acted.get && link.moderating.get.length > 0)
            return "Waiting for VRChat";
        size_t n = entries().length;
        string count = n == 0 ? (blocks ? "Nobody is blocked" : "Nobody is muted") : n == 1 ? "1 person"
            : format("%d people", n);
        return acted.get && link.moderationOutcome.get.length > 0 ? link.moderationOutcome.get ~ ". " ~ count
            : count;
    }
    Label status = label(&state, "muted", wrap: true, live: Live.polite);
    effect(() { status.setVariant(link.moderationsError.get.length > 0 ? "error" : "muted"); });
    Node list = keyedColumn(&entries, (ModerationEntry e) => e.userId ~ "#" ~ e.displayName,
        (ModerationEntry e) => moderatedRow(link, e, chosen, blocks, acted));
    return column()(
        panel("header")(row(gap: 16, cross: CrossAlign.center)(
            expanded(status),
            button("REFRESH", onClick: () {
                acted.set(false);
                link.refreshModerations();
            }, variant: "field", enabled: () => link.connected.get && link.protocol.get >= PROTOCOL_MODERATION
                    && link.moderationsLoading.get == false),
        )),
        expanded(scroll()(list)),
    );
}

/// Row of moderated `e`, opening their pane into `chosen`, with UNBLOCK when `blocks` or UNMUTE, which sets `acted`
/// once sent.
private Node moderatedRow(Link link, ModerationEntry e, Signal!string chosen, bool blocks, Signal!bool acted)
{
    string id = e.userId;
    string name = e.displayName.length > 0 ? e.displayName : e.userId;
    FaceLook look()
    {
        FriendInfo f = rosterFriend(link.roster.get, id);
        return FaceLook(true, name, link.face(f.imageFileId, f.imageVersion, ROW_FACE_SIZE, rowFacePixels));
    }
    string note()
    {
        FriendInfo f = rosterFriend(link.roster.get, id);
        if (f.userId.length == 0)
            return "Not on your friends list";
        return f.statusDescription.length > 0 ? f.statusDescription : statusName(f.status);
    }
    return listItem(onClick: () { chosen.set(id == chosen.peek ? "" : id); }, selected: () => chosen.get == id)(
        row(gap: 12, cross: CrossAlign.center)(
            faceView(rowFace, "face", &look),
            expanded(column(gap: 2)(label(name, "strong"), label(&note, "muted"))),
            button(blocks ? "UNBLOCK" : "UNMUTE", onClick: () {
                if (link.moderate(id, blocks ? "unblock" : "unmute"))
                    acted.set(true);
            },
                variant: "field", enabled: () => link.canModerate()),
        ));
}

/// Friend `userId` in `roster`, or an empty entry when they are not one.
private FriendInfo rosterFriend(FriendRoster roster, string userId)
{
    foreach (ref FriendInfo f; roster.all)
        if (f.userId == userId)
            return f;
    return FriendInfo.init;
}

/// Thumbnail asked for behind an announcement's picture.
private enum int POST_PICTURE_SIZE = 1024;

/// Who sees you in a group, as VRChat names the setting.
private immutable string[3] groupVisibilities = ["visible", "friends", "hidden"];

/// Captions of `groupVisibilities`, in order.
private immutable string[3] visibilityCaptions = ["EVERYONE", "FRIENDS", "NOBODY"];

/// Your groups by name, narrowed by a search, with REFRESH. A row opens the group's pane into `chosen`.
private Node groupList(Link link, Signal!string chosen, ViewKeys keys)
{
    Signal!string query = signal("");
    GroupEntry[] entries()
    {
        string q = query.get;
        GroupEntry[] r;
        foreach (ref GroupEntry g; link.groups.get)
            if (q.length == 0 || hasText(g.name, q) || hasText(groupCode(g.shortCode, g.discriminator), q))
                r ~= g;
        return r;
    }
    string state()
    {
        if (link.groupsLoading.get)
            return "Loading";
        if (link.groupsError.get.length > 0)
            return "Could not fetch the list: " ~ link.groupsError.get;
        if (link.connected.get && link.protocol.get < PROTOCOL_GROUPS)
            return "vrcd-server is too old for groups";
        if (link.groupsLoaded.get == false)
            return link.connected.get ? "Not fetched yet" : "Not connected";
        size_t all = link.groups.get.length;
        if (all == 0)
            return "You are not in any group";
        size_t shown = entries().length;
        return shown == all ? plural(all, "group") : format("%d of %s", shown, plural(all, "group"));
    }
    Label status = label(&state, "muted", wrap: true, live: Live.polite);
    effect(() { status.setVariant(link.groupsError.get.length > 0 ? "error" : "muted"); });
    Node list = keyedColumn(&entries,
        (GroupEntry g) => format("%s#%s#%s#%d", g.id, g.name, groupNote(g), g.iconVersion),
        (GroupEntry g) => groupRow(link, g, chosen));
    return column()(
        panel("header")(row(gap: 16, cross: CrossAlign.center)(
            expanded(keys.search[View.groups] = textBox(query, "Search groups"), 3),
            expanded(status, 2),
            button("REFRESH", onClick: () { link.refreshGroups(); }, variant: "field",
                enabled: () => link.connected.get && link.protocol.get >= PROTOCOL_GROUPS
                    && link.groupsLoading.get == false),
        )),
        expanded(scroll()(list)),
    );
}

/// What the row of group `g` says under its name.
private string groupNote(ref const(GroupEntry) g)
{
    return pieces([groupCode(g.shortCode, g.discriminator), plural(cast(size_t) g.memberCount, "member"),
        g.isRepresenting ? "Representing" : null]);
}

/// Row of group `g`, opening its pane into `chosen`.
private Node groupRow(Link link, GroupEntry g, Signal!string chosen)
{
    string id = g.id;
    string name = g.name.length > 0 ? g.name : g.id;
    FaceLook look()
    {
        return FaceLook(true, name, link.face(g.iconFileId, g.iconVersion, ROW_FACE_SIZE, rowFacePixels));
    }
    return listItem(onClick: () { chosen.set(id == chosen.peek ? "" : id); }, selected: () => chosen.get == id
        || chosen.get == adminKey ~ id)(
        row(gap: 12, cross: CrossAlign.center)(
            faceView(rowFace, "face", &look),
            expanded(column(gap: 2)(label(name, "strong"), label(groupNote(g), "muted"))),
        ));
}

/// What a group's pane is drawn from.
private struct GroupSubject
{
    string id;        /// group ID, empty for none
    GroupLookup page; /// fetched page
    bool listed;      /// in your list
    GroupEntry entry; /// your list's copy, when listed
    bool listLoaded;  /// your list landed, and so says whether you are in it
    bool posts;       /// vrcd-server fetches announcements
    bool admin;       /// your roles open an admin list and vrcd-server serves them
    bool owner;       /// you own it, so cannot leave it
    bool leaveArmed;  /// LEAVE waits on a confirm
}

/// What `armed` holds while leaving group `groupId` waits on a confirm.
private string leaveKey(string groupId)
{
    return "leave:" ~ groupId;
}

/// Pane of the group `chosen` names: what it is, ANNOUNCEMENT, then for a member representation, announcements,
/// who sees you and LEAVE armed into `armed`, or for anyone else how to join. Rebuilt only when what it shows
/// changes.
private Node groupPane(Link link, Signal!string chosen, Signal!string armed)
{
    Computed!GroupSubject subject = computed(() {
        GroupSubject s;
        string c = chosen.get;
        if (paneKind(c) != PaneKind.group)
            return s;
        s.id = c;
        s.page = link.lookupGroup(c);
        s.listed = link.listedGroup(c, s.entry);
        s.listLoaded = link.groupsLoaded.get;
        s.posts = link.protocol.get >= PROTOCOL_ANNOUNCEMENTS;
        s.admin = link.protocol.get >= PROTOCOL_GROUP_ADMIN
            && groupAdminListsFor(s.page.profile.permissions).length > 0;
        string owner = s.page.profile.ownerId.length > 0 ? s.page.profile.ownerId : s.entry.ownerId;
        s.owner = owner.length > 0 && owner == link.selfId.get;
        s.leaveArmed = armed.get == leaveKey(c);
        return s;
    });
    Node body = column(gap: 10)();
    effect(() {
        GroupSubject s = subject.get;
        untracked(() { body.setChildren(s.id.length > 0 ? groupLines(link, s, chosen, armed) : null); });
    });
    return scroll()(pagePad()(panel("pane")(body)));
}

/// Lines of the group pane for `s`. CLOSE empties `chosen`, ANNOUNCEMENT opens the post into it, and LEAVE arms
/// into `armed`. The list is live and the page is not, so membership comes from the list when it is in.
private Node[] groupLines(Link link, GroupSubject s, Signal!string chosen, Signal!string armed)
{
    GroupProfile p = s.page.profile;
    GroupEntry e = s.entry;
    string id = s.id;
    string name = p.name.length > 0 ? p.name : e.name.length > 0 ? e.name : id;
    bool member = s.listLoaded ? s.listed : s.page.state == ProfileState.ready && p.membershipStatus == "member";
    bool representing = s.listed ? e.isRepresenting : p.isRepresenting;
    string visibility = s.listed ? e.visibility : p.visibility;
    string iconId = p.iconFileId.length > 0 ? p.iconFileId : e.iconFileId;
    long iconVersion = p.iconFileId.length > 0 ? p.iconVersion : e.iconVersion;
    long members = p.memberCount > 0 ? p.memberCount : e.memberCount;
    string code = p.shortCode.length > 0 ? groupCode(p.shortCode, p.discriminator)
        : groupCode(e.shortCode, e.discriminator);

    Node[] head = [label(name, "title", wrap: true)];
    string marks = pieces([code, p.isVerified ? "Verified" : null, p.privacy == "private" ? "Private" : null]);
    if (marks.length > 0)
        head ~= label(marks, "muted", wrap: true);
    if (members > 0)
        head ~= label(p.onlineMemberCount > 0
            ? format("%s, %d online", plural(cast(size_t) members, "member"), p.onlineMemberCount)
            : plural(cast(size_t) members, "member"), "muted");
    string standing = member ? (representing ? "Member · Representing" : "Member") : groupStanding(p);
    if (standing.length > 0)
        head ~= label(standing, "strong");
    Node[] lines = [
        row(gap: 16, cross: CrossAlign.start)(
            faceView(paneFace, "faceLarge",
                () => FaceLook(true, name, link.face(iconId, iconVersion, PANE_FACE_SIZE, paneFacePixels))),
            expanded(column(gap: 8)(head)),
            button("CLOSE", onClick: () { chosen.set(""); }, variant: "field"),
        ),
    ];
    final switch (s.page.state)
    {
    case ProfileState.pending:
        lines ~= label("Loading group", "muted");
        break;
    case ProfileState.failed:
        lines ~= row(gap: 12)(
            expanded(label("Group unavailable: " ~ s.page.error, "error", wrap: true)),
            button("RETRY", onClick: () { link.retryGroup(id); }, variant: "field"),
        );
        break;
    case ProfileState.ready:
        break;
    }
    // A button, since reading it costs a fetch and most visits to a group are not for that. ADMIN opens its own
    // pane, away from the buttons about your own membership.
    Node[] opens;
    if (s.posts)
        opens ~= button("ANNOUNCEMENT", onClick: () { chosen.set(postKey ~ id); });
    if (s.admin && member)
        opens ~= button("ADMIN", onClick: () { chosen.set(adminKey ~ id); });
    if (opens.length > 0)
        lines ~= row(gap: 8)(opens);

    Node[] more;
    void detail(string caption, string value)
    {
        if (value.length > 0)
            more ~= copyField(caption, () => value);
    }
    detail("About", p.description);
    detail("Rules", p.rules);
    detail("Links", p.links.join("\n"));
    detail("Languages", languageList(p.languages));
    detail("Created", isoDay(p.createdAt));
    if (member)
    {
        detail("Joined", isoDay(p.joinedAt));
        detail("Roles", p.roles.join(", "));
    }
    lines ~= hrule() ~ more;

    bool delegate() can = () => link.canActOnGroup();
    if (member)
    {
        lines ~= [hrule(), label("MEMBERSHIP", "heading")];
        lines ~= manageRow(button(representing ? "UNREPRESENT" : "REPRESENT",
            onClick: groupActor(link, id, representing ? "unrepresent" : "represent"), enabled: can),
            representing ? "Worn on your nameplate." : "Wear it on your nameplate.");
        // Only the page says whether you get them, and a button not knowing which way it points is worse than none.
        if (p.hasMember)
        {
            bool on = p.isSubscribedToAnnouncements;
            lines ~= manageRow(button(on ? "MUTE NEWS" : "GET NEWS",
                onClick: groupActor(link, id, on ? "unsubscribe" : "subscribe"), enabled: can),
                on ? "Currently receiving announcements." : "Announcements muted.");
        }
        lines ~= label("Who sees you in this group", "muted");
        Node[] choices;
        foreach (size_t i, string v; groupVisibilities)
        {
            bool on = visibility == v;
            choices ~= expanded(button(visibilityCaptions[i],
                onClick: on ? null : groupActor(link, id, "visibility", v),
                variant: on ? "primary" : null, enabled: can));
        }
        lines ~= row(gap: 8)(choices);
        // An owner cannot leave, VRChat wants ownership handed over first.
        if (s.owner == false)
            lines ~= [hrule(), label("MANAGE", "heading")] ~ armableRows(armed, leaveKey(id), s.leaveArmed, "LEAVE",
                "Leave the group.", "Leave " ~ name ~ "?", groupActor(link, id, "leave"), can);
    }
    else
    {
        string caption = groupJoinCaption(p);
        if (caption.length > 0)
        {
            string action = p.membershipStatus == "requested" ? "cancel_request" : "join";
            lines ~= [hrule(), row()(button(caption, onClick: groupActor(link, id, action),
                variant: action == "join" ? "primary" : null, enabled: can))];
        }
    }
    lines ~= label(() => link.groupActing.get == id ? "Waiting for VRChat" : link.groupOutcome.get, "muted",
        wrap: true);
    return lines;
}

/// Handler sending group action `action` on `groupId` with `value`.
private void delegate() groupActor(Link link, string groupId, string action, string value = null)
{
    return () { link.groupAction(groupId, action, value); };
}

/// Where you stand with group `p` when not in it, or empty when VRChat did not say.
private string groupStanding(ref const(GroupProfile) p)
{
    if (p.membershipStatus == "requested")
        return "Join requested";
    if (p.membershipStatus == "invited")
        return "Invited";
    switch (p.joinState)
    {
    case "open":    return "Open to join";
    case "request": return "Join by request";
    case "invite":  return "Invite only";
    case "closed":  return "Closed";
    default:        return null;
    }
}

/// Caption of the button joining group `p`, or cancelling the request to, or empty when there is none to press.
private string groupJoinCaption(ref const(GroupProfile) p)
{
    if (p.membershipStatus == "requested")
        return "CANCEL REQUEST";
    if (p.membershipStatus == "invited")
        return "ACCEPT INVITE";
    if (p.joinState == "open")
        return "JOIN";
    if (p.joinState == "request")
        return "REQUEST TO JOIN";
    return null;
}

/// Day of ISO 8601 `iso`, the time cut off.
private string isoDay(string iso)
{
    return iso.length >= 10 ? iso[0 .. 10] : iso;
}

/// What a group's admin pane is drawn from.
private struct AdminSubject
{
    string id;             /// group ID, empty for none
    string name;           /// group name
    string iconFileId;     /// group icon, or empty
    long iconVersion;      /// version of that icon
    GroupLookup group;     /// the group's page, for your permissions and its roles
    bool tooOld;           /// vrcd-server predates group admin
    string[] lists;        /// admin lists your permissions open
    string list;           /// the open one, empty while none is
    long offset;           /// first entry shown
    string query;          /// member search sent
    GroupAdminLookup page; /// the page shown
    string armed;          /// what waits on a confirm
    string rolesOpen;      /// member whose roles are open, or empty
}

/// Pane of the group admin `chosen` names: join requests, members, bans and the audit log a page at a time, each
/// list offered by your permissions in the group. Block, kick and ban arm into `armed`. Rebuilt only when what it
/// shows changes.
private Node adminPane(Link link, Signal!string chosen, Signal!string armed)
{
    Signal!string list = signal("");      // open list, empty for the first offered
    Signal!long offset = signal(0L);
    Signal!string typed = signal("");     // member search being typed
    Signal!string query = signal("");     // member search sent
    Signal!string rolesOpen = signal(""); // member whose roles are open
    string shown;                         // pane key the state above belongs to
    effect(() {
        string c = chosen.get;
        if (paneKind(c) != PaneKind.admin || c == shown)
            return;
        shown = c;
        untracked(() {
            batch(() {
                list.set("");
                offset.set(0);
                typed.set("");
                query.set("");
                rolesOpen.set("");
            });
        });
    });

    Computed!AdminSubject subject = computed(() {
        AdminSubject s;
        string c = chosen.get;
        if (paneKind(c) != PaneKind.admin)
            return s;
        s.id = c[adminKey.length .. $];
        s.group = link.lookupGroup(s.id);
        GroupEntry e;
        link.listedGroup(s.id, e);
        GroupProfile p = s.group.profile;
        s.name = p.name.length > 0 ? p.name : e.name.length > 0 ? e.name : s.id;
        s.iconFileId = p.iconFileId.length > 0 ? p.iconFileId : e.iconFileId;
        s.iconVersion = p.iconFileId.length > 0 ? p.iconVersion : e.iconVersion;
        s.tooOld = link.protocol.get < PROTOCOL_GROUP_ADMIN;
        s.lists = groupAdminListsFor(p.permissions);
        s.armed = armed.get;
        s.rolesOpen = rolesOpen.get;
        if (s.tooOld || s.lists.length == 0)
            return s;
        s.list = s.lists[0];
        foreach (string l; s.lists)
            if (l == list.get)
                s.list = l;
        s.offset = offset.get;
        s.query = s.list == "members" ? query.get : null;
        s.page = link.lookupGroupAdmin(s.id, s.list, s.offset, s.query);
        return s;
    });

    bool delegate() searchable = () {
        size_t n = typed.get.strip.length;
        return n == 0 || n >= 3;
    };
    Node search = row(gap: 8, cross: CrossAlign.center)(
        expanded(textBox(typed, "Search members, 3 characters or more")),
        button("SEARCH", onClick: () {
            batch(() {
                query.set(typed.peek.strip);
                offset.set(0);
                rolesOpen.set("");
            });
        }, variant: "field", enabled: searchable),
    );
    Node top = column(gap: 10)();
    Node searchSlot = column()();
    Node rest = column(gap: 10)();
    effect(() {
        AdminSubject s = subject.get;
        untracked(() {
            top.setChildren(s.id.length > 0 ? adminHead(link, s, chosen, list, offset, rolesOpen) : null);
            // Kept out of the rebuilt lines, so typing keeps its caret.
            searchSlot.setChildren(s.list == "members" ? [search] : null);
            rest.setChildren(s.list.length > 0 ? adminLines(link, s, chosen, armed, offset, rolesOpen) : null);
        });
    });
    return scroll()(pagePad()(panel("pane")(column(gap: 10)(top, searchSlot, rest))));
}

/// Head of the admin pane for `s`: the group with BACK opening its pane into `chosen` and CLOSE, then the lists
/// your permissions open, choosing into `list` and starting over at `offset` 0 with no roles open in `rolesOpen`.
private Node[] adminHead(Link link, AdminSubject s, Signal!string chosen, Signal!string list, Signal!long offset,
    Signal!string rolesOpen)
{
    string id = s.id;
    Node[] lines = [
        // CLOSE alone beside the name, as on the group pane, so a long name keeps its width.
        row(gap: 16, cross: CrossAlign.start)(
            faceView(rowFace, "face",
                () => FaceLook(true, s.name, link.face(s.iconFileId, s.iconVersion, ROW_FACE_SIZE, rowFacePixels))),
            expanded(column(gap: 2)(label(s.name, "title", wrap: true), label("Group admin", "muted"))),
            button("CLOSE", onClick: () { chosen.set(""); }, variant: "field"),
        ),
        row()(button("BACK TO GROUP", onClick: () { chosen.set(id); }, variant: "field")),
    ];
    if (s.tooOld)
        return lines ~ label("vrcd-server is too old for group admin", "muted");
    final switch (s.group.state)
    {
    case ProfileState.pending:
        return lines ~ label("Loading group", "muted");
    case ProfileState.failed:
        return lines ~ row(gap: 12)(
            expanded(label("Group unavailable: " ~ s.group.error, "error", wrap: true)),
            button("RETRY", onClick: () { link.retryGroup(id); }, variant: "field"),
        );
    case ProfileState.ready:
        break;
    }
    if (s.lists.length == 0)
        return lines ~ label("You have no admin rights in this group.", "muted");

    Node[] tabs;
    foreach (string l; s.lists)
        tabs ~= adminTab(l, l == s.list, list, offset, rolesOpen);
    tabs ~= button("REFRESH", onClick: () { link.refreshGroupAdmin(); }, variant: "field");
    return lines ~ grid(minCell: 120, gap: 4)(tabs);
}

/// Strip button of admin list `l`, opening it into `list` from the start unless `on` already.
private Node adminTab(string l, bool on, Signal!string list, Signal!long offset, Signal!string rolesOpen)
{
    string caption = l;
    foreach (size_t i, string known; groupAdminLists)
        if (known == l)
            caption = groupAdminCaptions[i];
    return button(caption, onClick: on ? null : () {
        batch(() {
            list.set(l);
            offset.set(0);
            rolesOpen.set("");
        });
    }, variant: on ? "primary" : null);
}

/// Lines of the open admin list of `s`: its entries, PREVIOUS and NEXT moving `offset`, and how the last action
/// went. A name opens that person's pane into `chosen`.
private Node[] adminLines(Link link, AdminSubject s, Signal!string chosen, Signal!string armed, Signal!long offset,
    Signal!string rolesOpen)
{
    Node[] lines;
    final switch (s.page.state)
    {
    case ProfileState.pending:
        return [label("Loading", "muted")];
    case ProfileState.failed:
        return [row(gap: 12)(
            expanded(label("Could not fetch the list: " ~ s.page.error, "error", wrap: true)),
            button("RETRY", onClick: () { link.refreshGroupAdmin(); }, variant: "field"),
        )];
    case ProfileState.ready:
        break;
    }

    GroupAdminPage page = s.page.profile;
    if (page.entries.length == 0)
        lines ~= label(adminEmpty(s.list), "muted");
    foreach (ref GroupAdminEntry e; page.entries)
    {
        lines ~= hrule();
        lines ~= s.list == "audit" ? auditLines(e) : adminEntryLines(link, s, e, chosen, armed, rolesOpen);
    }

    if (s.offset > 0 || page.more)
    {
        long at = s.offset;
        lines ~= [hrule(), row(gap: 8)(
            button("PREVIOUS", onClick: () { offset.set(at > GROUP_ADMIN_PAGE ? at - GROUP_ADMIN_PAGE : 0); },
                enabled: () => at > 0),
            button("NEXT", onClick: () { offset.set(at + GROUP_ADMIN_PAGE); }, enabled: () => page.more),
        )];
    }
    string waiting = s.id ~ "/";
    lines ~= label(() => link.adminActing.get.startsWith(waiting) ? "Waiting for VRChat" : link.adminOutcome.get,
        "muted", wrap: true);
    return lines;
}

/// What admin list `list` says when empty.
private string adminEmpty(string list)
{
    switch (list)
    {
    case "requests": return "Nobody is asking to join.";
    case "members":  return "Nobody matches.";
    case "bans":     return "Nobody is banned.";
    default:         return "Nothing logged.";
    }
}

/// Lines of audit log entry `e`: what happened, then who did it and when.
private Node[] auditLines(ref const(GroupAdminEntry) e)
{
    string when = e.createdAt.length >= 16 ? e.createdAt[0 .. 10] ~ " " ~ e.createdAt[11 .. 16] ~ " UTC"
        : e.createdAt;
    return [
        label(e.description.length > 0 ? e.description : e.eventType, wrap: true),
        label(pieces([e.actorName, e.eventType, when]), "muted", wrap: true),
    ];
}

/// Lines of request, member or ban `e` of `s`: the person, opening their pane into `chosen`, then what your
/// permissions let you do about them. Block, kick and ban arm into `armed`, ROLES opens theirs into `rolesOpen`.
private Node[] adminEntryLines(Link link, AdminSubject s, GroupAdminEntry e, Signal!string chosen,
    Signal!string armed, Signal!string rolesOpen)
{
    GroupProfile p = s.group.profile;
    string id = s.id;
    string userId = e.userId;
    string name = e.displayName.length > 0 ? e.displayName : userId;
    bool owner = userId == p.ownerId;
    string note;
    switch (s.list)
    {
    case "requests":
        note = "Asked " ~ isoDay(e.createdAt);
        break;
    case "bans":
        note = "Banned " ~ isoDay(e.bannedAt.length > 0 ? e.bannedAt : e.createdAt);
        break;
    default:
        string[] held;
        foreach (ref GroupRole r; p.roleList)
            if (e.roleIds.canFind(r.id))
                held ~= r.name;
        note = pieces([owner ? "Owner" : held.length > 0 ? held.join(", ") : "Member",
            e.joinedAt.length > 0 ? "joined " ~ isoDay(e.joinedAt) : null]);
    }
    string imageId = e.imageFileId;
    long imageVersion = e.imageVersion;
    Node[] lines = [
        listItem(onClick: () { chosen.set(userId); })(row(gap: 12, cross: CrossAlign.center)(
            faceView(rowFace, "face",
                () => FaceLook(true, name, link.face(imageId, imageVersion, ROW_FACE_SIZE, rowFacePixels))),
            expanded(column(gap: 2)(label(name, "strong"), label(note, "muted", wrap: true))),
        )),
    ];

    bool delegate() can = () => link.canAdminGroup();
    string at = id ~ "/" ~ userId;
    Node[] buttons;
    switch (s.list)
    {
    case "requests":
        buttons ~= button("ACCEPT", onClick: adminActor(link, id, "accept", userId), variant: "primary", enabled: can);
        buttons ~= button("REJECT", onClick: adminActor(link, id, "reject", userId), enabled: can);
        buttons ~= armedButtons(armed, "block:" ~ at, s.armed == "block:" ~ at, "BLOCK", "CONFIRM BLOCK",
            adminActor(link, id, "block", userId), can);
        break;
    case "bans":
        buttons ~= button("UNBAN", onClick: adminActor(link, id, "unban", userId), enabled: can);
        break;
    default:
        if (owner || userId == link.selfId.peek)
            break;
        bool open = s.rolesOpen == userId;
        if (groupPermits(p.permissions, ["group-roles-assign"]) && p.roleList.length > 0)
            buttons ~= button("ROLES", onClick: () { rolesOpen.set(open ? "" : userId); },
                variant: open ? "primary" : null);
        if (groupPermits(p.permissions, ["group-members-remove"]))
            buttons ~= armedButtons(armed, "kick:" ~ at, s.armed == "kick:" ~ at, "KICK", "CONFIRM KICK",
                adminActor(link, id, "kick", userId), can);
        if (groupPermits(p.permissions, ["group-bans-manage"]))
            buttons ~= armedButtons(armed, "ban:" ~ at, s.armed == "ban:" ~ at, "BAN", "CONFIRM BAN",
                adminActor(link, id, "ban", userId), can);
        if (open)
        {
            Node[] roles;
            foreach (ref GroupRole r; p.roleList)
                roles ~= roleButton(link, id, userId, r, e.roleIds.canFind(r.id), can);
            if (buttons.length > 0)
                lines ~= grid(minCell: 120, gap: 4)(buttons);
            buttons = null;
            lines ~= label("Roles, a press gives or takes one", "muted");
            lines ~= grid(minCell: 120, gap: 4)(roles);
        }
    }
    if (buttons.length > 0)
        lines ~= grid(minCell: 120, gap: 4)(buttons);
    return lines;
}

/// Button giving role `r` of group `groupId` to `userId`, or taking it when `held`.
private Node roleButton(Link link, string groupId, string userId, GroupRole r, bool held, bool delegate() can)
{
    return button(r.name, onClick: adminActor(link, groupId, held ? "remove_role" : "add_role", userId, r.id),
        variant: held ? "primary" : null, enabled: can);
}

/// `caption` arming into `armed` as `key`, or while `isArmed` CANCEL and the `confirm` button running `fire`.
private Node[] armedButtons(Signal!string armed, string key, bool isArmed, string caption, string confirm,
    void delegate() fire, bool delegate() can)
{
    if (isArmed == false)
        return [button(caption, onClick: () { armed.set(key); }, enabled: can)];
    return [
        button("CANCEL", onClick: () { armed.set(""); }),
        button(confirm, onClick: () {
            armed.set("");
            fire();
        }, variant: "danger", enabled: can),
    ];
}

/// Handler sending admin action `action` on `userId` in `groupId`, `roleId` for the role actions.
private void delegate() adminActor(Link link, string groupId, string action, string userId, string roleId = null)
{
    return () { link.groupAdmin(groupId, action, userId, roleId); };
}

/// What an announcement's pane is drawn from.
private struct PostSubject
{
    string groupId;          /// empty for none
    string name;             /// group name
    string iconFileId;       /// group icon, or empty
    long iconVersion;        /// version of that icon
    AnnouncementLookup post; /// fetched announcement
    string author;           /// who posted it, or empty
}

/// Pane of the announcement `chosen` names: the group on top, opening its pane, then the headline, who posted it,
/// the picture and the post. Rebuilt only when what it shows changes.
private Node postPane(Link link, Signal!string chosen)
{
    Computed!PostSubject subject = computed(() {
        PostSubject s;
        string c = chosen.get;
        if (paneKind(c) != PaneKind.post)
            return s;
        s.groupId = c[postKey.length .. $];
        GroupEntry e;
        if (link.listedGroup(s.groupId, e))
        {
            s.name = e.name;
            s.iconFileId = e.iconFileId;
            s.iconVersion = e.iconVersion;
        }
        // Not fetching the group page for a header, the list or the inbox usually has the name.
        if (s.name.length == 0)
            foreach (ref InboxEntry n; link.inbox.get)
                if (n.info.senderUserId == s.groupId && n.info.senderName.length > 0)
                    s.name = n.info.senderName;
        if (s.name.length == 0)
            s.name = s.groupId;
        s.post = link.lookupAnnouncement(s.groupId);
        string by = s.post.profile.authorId;
        // A friend is named from the roster, anyone else costs a profile fetch.
        if (by.length > 0)
            s.author = rosterFriend(link.roster.get, by).displayName;
        if (by.length > 0 && s.author.length == 0)
            s.author = link.lookupProfile(by).profile.displayName;
        return s;
    });
    Node body = column(gap: 10)();
    effect(() {
        PostSubject s = subject.get;
        untracked(() { body.setChildren(s.groupId.length > 0 ? postLines(link, s, chosen) : null); });
    });
    return scroll()(pagePad()(panel("pane")(body)));
}

/// Lines of the announcement pane for `s`. The group and the author open their panes into `chosen`, CLOSE
/// empties it.
private Node[] postLines(Link link, PostSubject s, Signal!string chosen)
{
    GroupAnnouncement a = s.post.profile;
    string groupId = s.groupId;
    string name = s.name;
    string iconId = s.iconFileId;
    long iconVersion = s.iconVersion;
    bool ready = s.post.state == ProfileState.ready && a.id.length > 0;
    string kind = ready && a.createdAtUnix > 0 ? "Group announcement · " ~ localStamp(a.createdAtUnix)
        : "Group announcement";
    Node[] lines = [
        row(gap: 16, cross: CrossAlign.center)(
            expanded(listItem(onClick: () { chosen.set(groupId); })(row(gap: 12, cross: CrossAlign.center)(
                faceView(rowFace, "face",
                    () => FaceLook(true, name, link.face(iconId, iconVersion, ROW_FACE_SIZE, rowFacePixels))),
                expanded(column(gap: 2)(label(name, "strong"), label(kind, "muted", wrap: true))),
            ))),
            button("CLOSE", onClick: () { chosen.set(""); }, variant: "field"),
        ),
        hrule(),
    ];
    final switch (s.post.state)
    {
    case ProfileState.pending:
        return lines ~ label("Loading announcement", "muted");
    case ProfileState.failed:
        return lines ~ row(gap: 12)(
            expanded(label("Announcement unavailable: " ~ s.post.error, "error", wrap: true)),
            button("RETRY", onClick: () { link.retryGroup(groupId); }, variant: "field"),
        );
    case ProfileState.ready:
        break;
    }
    if (ready == false)
        return lines ~ label("This group has no announcement.", "muted");

    if (a.title.length > 0)
        lines ~= label(a.title, "title", wrap: true);
    string edited = a.createdAtUnix > 0 && a.updatedAtUnix - a.createdAtUnix >= 60
        ? "edited " ~ localStamp(a.updatedAtUnix) : null;
    if (a.authorId.length > 0)
    {
        string by = a.authorId;
        lines ~= listItem(onClick: () { chosen.set(by); })(
            label(pieces(["by " ~ (s.author.length > 0 ? s.author : "someone"), edited]), "muted"));
    }
    else if (edited.length > 0)
        lines ~= label(edited, "muted");
    if (a.imageFileId.length > 0)
    {
        string fileId = a.imageFileId;
        long fileVersion = a.imageVersion > 0 ? a.imageVersion : 1;
        lines ~= imageView(() => link.face(fileId, fileVersion, POST_PICTURE_SIZE, 0), Fit.contain);
    }
    string text = a.text;
    if (text.length > 0)
        lines ~= textLines(() => text);
    return lines;
}

/// Narrowest chip in the rule editor's pickers.
private enum float chipWidth = 150;

/// Friends offered under the rule editor's search at most.
private enum size_t rulePickMax = 8;

/// Line of a rule in the list.
private struct RuleRow
{
    string id;      /// rule ID
    string title;   /// name, or its first event
    string summary; /// what it does
    bool enabled;   /// rule is on
}

/// The rules vrcd-server runs, ON and OFF on each sending at once, with NEW RULE. A row opens the rule in the
/// editor beside the list through `chosen`.
private Node ruleList(Link link, Signal!string chosen)
{
    RuleRow[] entries()
    {
        FriendRoster roster = link.roster.get;
        RuleRow[] r;
        foreach (ref PromotionRule x; link.rules.get)
            r ~= RuleRow(x.id, ruleTitle(x), ruleSummary(x, roster), x.enabled);
        return r;
    }
    string state()
    {
        if (link.rulesError.get.length > 0)
            return "Not saved: " ~ link.rulesError.get;
        if (link.rulesSaving.get)
            return "Saving";
        if (link.connected.get && link.protocol.get < PROTOCOL_PROMOTIONS)
            return "vrcd-server is too old for notification rules";
        if (link.rulesLoaded.get == false)
            return link.connected.get ? "Loading" : "Not connected";
        size_t n = link.rules.get.length;
        return n == 0 ? "No rules yet" : plural(n, "rule");
    }
    Label status = label(&state, "muted", wrap: true, live: Live.polite);
    effect(() { status.setVariant(link.rulesError.get.length > 0 ? "error" : "muted"); });
    Node list = keyedColumn(&entries, (RuleRow r) => format("%s#%s#%s#%s", r.id, r.title, r.summary, r.enabled),
        (RuleRow r) => ruleRow(link, r, chosen));
    return column()(
        panel("header")(row(gap: 16, cross: CrossAlign.center)(
            expanded(status),
            button("NEW RULE", onClick: () { chosen.set(newRuleKey ~ newRuleId()); }, variant: "field",
                enabled: () => link.canSaveRules() && link.rules.get.length < RULES_MAX),
        )),
        expanded(scroll()(list)),
    );
}

/// Row of rule `r`, opening it into `chosen`, with ON or OFF flipping it at once.
private Node ruleRow(Link link, RuleRow r, Signal!string chosen)
{
    string key = ruleKey ~ r.id;
    string id = r.id;
    bool on = r.enabled;
    return listItem(onClick: () { chosen.set(key == chosen.peek ? "" : key); }, selected: () => chosen.get == key)(
        row(gap: 12, cross: CrossAlign.center)(
            expanded(column(gap: 2)(label(r.title, on ? "strong" : "muted"), label(r.summary, "muted", wrap: true))),
            button(on ? "ON" : "OFF", onClick: () { flipRule(link, id); }, variant: on ? "chipOn" : "chip",
                enabled: () => link.canSaveRules(), tooltip: on ? "Turn this rule off" : "Turn this rule on"),
        ));
}

/// Turns rule `id` off when on and on when off, in the rules as they stand.
private void flipRule(Link link, string id)
{
    foreach (PromotionRule r; link.rules.peek)
        if (r.id == id)
        {
            r.enabled = r.enabled == false;
            link.saveRules(withRule(link.rules.peek, r));
            return;
        }
}

/// What rule `r` is called in a list: its name, or its first event.
private string ruleTitle(ref const(PromotionRule) r)
{
    if (r.name.length > 0)
        return r.name;
    return r.events.length > 0 ? prettyEventType(r.events[0]) : r.id;
}

/// One line saying what rule `r` does, naming people from `roster`.
private string ruleSummary(ref const(PromotionRule) r, FriendRoster roster)
{
    string[] events;
    foreach (string e; r.events)
        events ~= prettyEventType(e);
    string who = r.users.length == 0 ? "anyone" : r.users.length == 1 ? personName(roster, r.users[0])
        : format("%d people", r.users.length);
    string[] statuses;
    foreach (string s; r.statuses)
        statuses ~= statusName(s);
    return pieces([events.join(", "), who, statuses.join(" / "), r.cooldown > 0 ? "quiet " ~ cooldownName(r.cooldown)
        : null]);
}

// Named or not, a rule reads as what it does.
unittest
{
    PromotionRule r = PromotionRule("rule_a", "", true, ["friend-online", "friend-offline"], ["usr_x"], ["join me"],
        300);
    assert(ruleTitle(r) == prettyEventType("friend-online"));
    assert(ruleSummary(r, FriendRoster.init) == prettyEventType("friend-online") ~ ", "
        ~ prettyEventType("friend-offline") ~ " · usr_x · Join Me · quiet 5m");
    r.users = null;
    r.statuses = null;
    r.cooldown = 0;
    assert(ruleSummary(r, FriendRoster.init).canFind(" · anyone"));
}

/// Display name of `userId` on `roster`, or the ID.
private string personName(FriendRoster roster, string userId)
{
    FriendInfo f = rosterFriend(roster, userId);
    return f.displayName.length > 0 ? f.displayName : userId;
}

/// Quiet period of `seconds` as "Off", "45s", "5m" or "1h".
private string cooldownName(long seconds)
{
    if (seconds <= 0)
        return "Off";
    if (seconds % 3600 == 0)
        return format("%dh", seconds / 3600);
    if (seconds % 60 == 0)
        return format("%dm", seconds / 60);
    return format("%ds", seconds);
}

// The largest whole unit names it.
unittest
{
    assert(cooldownName(0) == "Off" && cooldownName(45) == "45s" && cooldownName(300) == "5m");
    assert(cooldownName(7200) == "2h" && cooldownName(90) == "90s");
}

/// ID for a rule made here, unique enough for a set of a hundred made by one person.
private string newRuleId()
{
    return "rule_" ~ Clock.currStdTime.to!string(36);
}

/// Rule being edited in the pane, staged until SAVE RULE.
private final class RuleDraft
{
    string id;                  /// ID it is saved under
    bool isNew;                 /// opened by NEW RULE
    bool enabled = true;        /// on or off as opened, for a rule gone from the set by the save
    Signal!string name;         /// as typed, trimmed on save
    Signal!(string[]) events;   /// event types picked
    Signal!bool someone;        /// for the people in `users` only, anyone otherwise
    Signal!(string[]) users;    /// user IDs picked
    Signal!(string[]) statuses; /// statuses required, empty for any
    Signal!long cooldown;       /// quiet period, in seconds
    Signal!string search;       /// friend search under the people picked

    /// Empty draft, seeded with `load`.
    this()
    {
        name = signal("");
        events = signal(cast(string[]) null);
        someone = signal(false);
        users = signal(cast(string[]) null);
        statuses = signal(cast(string[]) null);
        cooldown = signal(0L);
        search = signal("");
    }

    /// Seeds the fields for pane key `key`, from its rule in `set` or empty when there is none.
    void load(string key, PromotionRule[] set)
    {
        isNew = key.startsWith(newRuleKey);
        id = key[(isNew ? newRuleKey : ruleKey).length .. $];
        PromotionRule r = PromotionRule(id);
        foreach (ref PromotionRule x; set)
            if (x.id == id)
                r = x;
        enabled = r.enabled;
        batch(() {
            name.set(r.name);
            events.set(r.events.dup);
            someone.set(r.users.length > 0);
            users.set(r.users.dup);
            statuses.set(r.statuses.dup);
            cooldown.set(r.cooldown);
            search.set("");
        });
    }

    /// The rule to save into `set`: the name trimmed, nobody listed for anyone, and on or off as `set` has it so
    /// a flip made while editing stands.
    PromotionRule rule(PromotionRule[] set)
    {
        PromotionRule r = PromotionRule(id, name.peek.strip, enabled, events.peek.dup,
            someone.peek ? users.peek.dup : null, statuses.peek.dup, cooldown.peek);
        foreach (ref PromotionRule x; set)
            if (x.id == id)
                r.enabled = x.enabled;
        return r;
    }

    /// Why the draft cannot be saved, or empty. Follows the draft.
    string problem()
    {
        if (events.get.length == 0)
            return "Pick at least one event.";
        if (someone.get && users.get.length == 0)
            return "Add at least one friend, or pick ANYONE.";
        if (name.get.strip.length > RULE_NAME_MAX)
            return format("The name is too long, %d bytes at most.", RULE_NAME_MAX);
        return "";
    }
}

/// What `armed` holds while deleting rule `id` waits on a confirm.
private string deleteRuleKey(string id)
{
    return "rule-delete:" ~ id;
}

/// Pane of the rule `chosen` names, staged until SAVE RULE and closed once vrcd-server takes the save. DELETE
/// RULE arms into `armed`. Seeded as it opens, so a broadcast arriving mid-edit leaves the draft alone.
private Node rulePane(Link link, Signal!string chosen, Signal!string armed)
{
    RuleDraft draft = new RuleDraft;
    string waiting;  /// pane key a save from here waits on, or empty
    uint savedFrom;  /// `rulesSaved` when it went out
    /// Sends `set`, closing the pane once it is taken.
    void send(PromotionRule[] set)
    {
        uint before = link.rulesSaved.peek;
        if (link.saveRules(set))
        {
            waiting = chosen.peek;
            savedFrom = before;
        }
    }
    effect(() {
        uint n = link.rulesSaved.get;
        bool saving = link.rulesSaving.get;
        if (waiting.length == 0 || (n == savedFrom && saving))
            return;
        bool close = n != savedFrom && chosen.peek == waiting;
        waiting = null;
        if (close)
            chosen.set("");
    });
    Node body = column(gap: 10)();
    effect(() {
        string c = chosen.get;
        untracked(() {
            if (paneKind(c) != PaneKind.rule)
            {
                body.setChildren(null);
                return;
            }
            draft.load(c, link.rules.peek);
            body.setChildren(ruleLines(link, draft, chosen, armed, &send));
        });
    });
    return scroll()(pagePad()(panel("pane")(body)));
}

/// Lines of the rule pane for `draft`: name, events, who, status and quiet period, then SAVE RULE and DELETE
/// RULE armed into `armed`. CLOSE empties `chosen`, and `send` sends a whole set.
private Node[] ruleLines(Link link, RuleDraft draft, Signal!string chosen, Signal!string armed,
    void delegate(PromotionRule[]) send)
{
    string id = draft.id;
    bool isNew = draft.isNew;
    bool statusRules = link.protocol.peek >= PROTOCOL_STATUS_RULES;
    /// True if the set holds the rule. Follows the rules.
    bool held()
    {
        foreach (ref PromotionRule r; link.rules.get)
            if (r.id == id)
                return true;
        return false;
    }
    string title = "New rule";
    foreach (ref PromotionRule r; link.rules.peek)
        if (r.id == id && isNew == false)
            title = ruleTitle(r);

    Node[] lines = [
        row(gap: 16, cross: CrossAlign.start)(
            expanded(label(title, "title", wrap: true)),
            button("CLOSE", onClick: () { chosen.set(""); }, variant: "field"),
        ),
        shownWhile(() => isNew == false && held() == false,
            label("Deleted from somewhere else. Saving puts it back.", "warn", wrap: true)),
        hrule(),
        label("NAME", "heading"),
        textBox(draft.name, placeholder: "Optional, titles the notifications", accessName: "Rule name"),
        label("WHEN", "heading"),
        label(ALREADY_NOTIFIED_HINT, "muted", wrap: true),
    ];
    foreach (ref const(PromotableGroup) g; promotableEvents)
    {
        Node[] chips;
        foreach (string e; g.rawTypes)
            if (e != "status-change" || statusRules)
                chips ~= eventChip(draft, e);
        lines ~= label(g.title, "muted");
        lines ~= grid(minCell: chipWidth, gap: 8)(chips);
    }
    // Picked by another front-end and not offered here, listed so they can be taken out.
    Node others = column(gap: 10)();
    effect(() {
        string[] rest;
        foreach (string e; draft.events.get)
            if (offeredEvent(e, statusRules) == false)
                rest ~= e;
        untracked(() {
            Node[] chips;
            foreach (string e; rest)
                chips ~= eventChip(draft, e);
            others.setChildren(rest.length > 0 ? [label("Other", "muted"), grid(minCell: chipWidth, gap: 8)(chips)]
                : null);
        });
    });
    lines ~= others;

    lines ~= label("WHO", "heading");
    lines ~= grid(minCell: chipWidth, gap: 8)(
        chip("ANYONE", () => draft.someone.get == false, () { draft.someone.set(false); }),
        chip("SPECIFIC FRIENDS", () => draft.someone.get, () { draft.someone.set(true); }),
    );
    lines ~= shownWhile(() => draft.someone.get, rulePeople(link, draft));

    if (statusRules)
    {
        Node[] chips = [chip("ANY", () => draft.statuses.get.length == 0, () { draft.statuses.set(null); })];
        foreach (string s; promotableStatuses)
            chips ~= statusChip(draft, s);
        lines ~= label("WITH STATUS", "heading");
        lines ~= label("Only fire while they are in one of these.", "muted", wrap: true);
        lines ~= grid(minCell: chipWidth, gap: 8)(chips);
    }

    // A period set elsewhere stays pickable.
    long[] presets = cooldownPresets.dup;
    if (canFind(presets, draft.cooldown.peek) == false)
        presets ~= draft.cooldown.peek;
    Node[] quiet;
    foreach (long s; presets)
        quiet ~= cooldownChip(draft, s);
    lines ~= label("QUIET PERIOD", "heading");
    lines ~= label("After firing, stay quiet this long for the same person.", "muted", wrap: true);
    lines ~= grid(minCell: chipWidth, gap: 8)(quiet);

    Button save = button("SAVE RULE", onClick: () { send(withRule(link.rules.peek, draft.rule(link.rules.peek))); },
        variant: "primary", enabled: () => link.canSaveRules() && draft.problem().length == 0);
    effect(() { save.setCaption(isNew || held() == false ? "CREATE RULE" : "SAVE RULE"); });
    lines ~= hrule();
    lines ~= shownWhile(() => draft.problem().length > 0, label(() => draft.problem(), "muted", wrap: true));
    lines ~= shownWhile(() => link.rulesError.get.length > 0,
        label(() => "Not saved: " ~ link.rulesError.get, "error", wrap: true, live: Live.polite));
    lines ~= row(gap: 16)(save, label(() => link.rulesSaving.get ? "Saving" : "", "muted",
        live: Live.polite));
    if (isNew)
        return lines;

    Node remove = column(gap: 10)();
    effect(() {
        bool isArmed = armed.get == deleteRuleKey(id);
        bool shown = held();
        untracked(() {
            remove.setChildren(shown ? armableRows(armed, deleteRuleKey(id), isArmed, "DELETE RULE",
                "Takes it off vrcd-server for every front-end.", "Delete " ~ title ~ "?",
                () { send(withoutRule(link.rules.peek, id)); }, () => link.canSaveRules()) : null);
        });
    });
    return lines ~ remove;
}

/// True if event type `e` is on offer in the editor, `status-change` only with `statusRules`.
private bool offeredEvent(string e, bool statusRules)
{
    if (e == "status-change" && statusRules == false)
        return false;
    foreach (ref const(PromotableGroup) g; promotableEvents)
        if (canFind(g.rawTypes, e))
            return true;
    return false;
}

/// `n` while `when` holds, nothing otherwise.
private Node shownWhile(bool delegate() when, Node n)
{
    Node slot = column(cross: CrossAlign.stretch)();
    effect(() {
        bool on = when();
        untracked(() { slot.setChildren(on ? [n] : null); });
    });
    return slot;
}

/// Chip `caption`, lit while `on`, running `press`.
private Button chip(string caption, bool delegate() on, void delegate() press)
{
    Button b = button(caption, onClick: press, variant: "chip");
    effect(() {
        string v = on() ? "chipOn" : "chip";
        if (b.variant != v)
        {
            b.variant = v;
            b.markNeedsPaint();
        }
    });
    return b;
}

/// `list` with `value` added at the end, or taken out when it is there.
private string[] toggled(string[] list, string value)
{
    string[] kept;
    foreach (string v; list)
        if (v != value)
            kept ~= v;
    return kept.length == list.length ? list ~ value : kept;
}

// A second toggle undoes the first.
unittest
{
    assert(toggled(["a"], "b") == ["a", "b"]);
    assert(toggled(["a", "b"], "a") == ["b"]);
    assert(toggled(null, "a") == ["a"]);
}

/// Chip picking event type `e` in `draft`.
private Button eventChip(RuleDraft draft, string e)
{
    return chip(prettyEventType(e), () => canFind(draft.events.get, e),
        () { draft.events.set(toggled(draft.events.peek, e)); });
}

/// Chip requiring status `s` in `draft`.
private Button statusChip(RuleDraft draft, string s)
{
    return chip(statusName(s).toUpper, () => canFind(draft.statuses.get, s),
        () { draft.statuses.set(toggled(draft.statuses.peek, s)); });
}

/// Chip picking a quiet period of `seconds` in `draft`.
private Button cooldownChip(RuleDraft draft, long seconds)
{
    return chip(cooldownName(seconds), () => draft.cooldown.get == seconds, () { draft.cooldown.set(seconds); });
}

/// The people `draft` is for, each with REMOVE, then a search adding friends off the roster.
private Node rulePeople(Link link, RuleDraft draft)
{
    FriendInfo[] matches()
    {
        string q = draft.search.get.strip;
        FriendInfo[] r;
        if (q.length == 0)
            return r;
        foreach (ref FriendInfo f; link.roster.get.all)
            if (r.length < rulePickMax && canFind(draft.users.get, f.userId) == false && hasText(f.displayName, q))
                r ~= f;
        return r;
    }
    Node picked = keyedColumn(() => draft.users.get, (string id) => id, (string id) => rulePerson(link, draft, id),
        gap: 2);
    Node found = keyedColumn(&matches, (FriendInfo f) => f.userId ~ "#" ~ f.displayName,
        (FriendInfo f) => rulePick(link, draft, f), gap: 2);
    return column(gap: 10)(
        picked,
        shownWhile(() => draft.users.get.length < RULE_USERS_MAX, column(gap: 10)(
            textBox(draft.search, placeholder: "Add a friend", accessName: "Add a friend"),
            found,
            shownWhile(() => draft.search.get.strip.length > 0 && matches().length == 0,
                label("Nobody on your friends list matches.", "muted")),
        )),
    );
}

/// Row of `userId` among the people `draft` is for, with REMOVE.
private Node rulePerson(Link link, RuleDraft draft, string userId)
{
    FriendInfo friend()
    {
        return rosterFriend(link.roster.get, userId);
    }
    string name()
    {
        return personName(link.roster.get, userId);
    }
    FaceLook look()
    {
        FriendInfo f = friend();
        return FaceLook(true, name(), link.face(f.imageFileId, f.imageVersion, ROW_FACE_SIZE, rowFacePixels));
    }
    return row(gap: 12, cross: CrossAlign.center)(
        faceView(rowFace, "face", &look),
        expanded(column(gap: 2)(
            label(&name, "strong"),
            shownWhile(() => friend().userId.length == 0, label("Not on your friends list", "muted")),
        )),
        button("REMOVE", onClick: () { draft.users.set(toggled(draft.users.peek, userId)); }, variant: "field"),
    );
}

/// Search result `f`, adding them to the people `draft` is for.
private Node rulePick(Link link, RuleDraft draft, FriendInfo f)
{
    string id = f.userId;
    string name = f.displayName;
    FaceLook look()
    {
        return FaceLook(true, name, link.face(f.imageFileId, f.imageVersion, ROW_FACE_SIZE, rowFacePixels));
    }
    return listItem(onClick: () {
        batch(() {
            draft.users.set(draft.users.peek ~ id);
            draft.search.set("");
        });
    })(row(gap: 12, cross: CrossAlign.center)(faceView(rowFace, "face", &look), expanded(label(name, "strong"))));
}

/// NOTIFY WHEN ONLINE for friend `userId`, under a rule: adds them to the shared watch rule, or takes them out.
private Node[] watchLines(Link link, string userId)
{
    Button b = button("NOTIFY WHEN ONLINE", onClick: () { link.toggleWatched(userId); },
        enabled: () => link.canSaveRules());
    effect(() {
        bool on = link.isWatched(userId);
        b.setCaption(on ? "NOTIFYING WHEN ONLINE" : "NOTIFY WHEN ONLINE");
        string v = on ? "primary" : null;
        if (b.variant != v)
        {
            b.variant = v;
            b.markNeedsPaint();
        }
    });
    string note()
    {
        if (link.rulesError.get.length > 0)
            return "Not saved: " ~ link.rulesError.get;
        if (link.connected.get && link.protocol.get < PROTOCOL_PROMOTIONS)
            return "vrcd-server is too old for notification rules.";
        return link.isWatched(userId) ? "A notification lands in the inbox when they come online."
            : "Puts a notification in the inbox when they come online.";
    }
    Label l = label(&note, "muted", wrap: true, live: Live.polite);
    effect(() { l.setVariant(link.rulesError.get.length > 0 ? "error" : "muted"); });
    return [hrule(), row()(b), l];
}

/// The picture folders.
private Node picturesPane()
{
    string steam = steamScreenshotDir();
    return panel("pane")(column(gap: 10)(
        label("FOLDERS", "heading"),
        hrule(),
        folderRow("VRChat pictures", "Where VRChat saves its pictures.", vrchatPicturesDir()),
        hrule(),
        folderRow("Steam screenshots", "Captures taken with the Steam overlay.", steam),
    ));
}

/// `queue` with `paths` added at the end, those already in it skipped.
private string[] queued(string[] queue, string[] paths)
{
    string[] q = queue.dup;
    foreach (string p; paths)
        if (q.canFind(p) == false)
            q ~= p;
    return q;
}

/// Files queued in `dropped`, each removable, and STRIP ALL writing a copy of each without its text chunks.
private Node stripPane(Signal!(string[]) dropped)
{
    Signal!string outcome = signal("");
    Signal!bool failed = signal(false);
    Node list = keyedColumn(() => dropped.get, (string p) => p, (string p) => droppedRow(dropped, p), gap: 2);
    string said()
    {
        if (outcome.get.length > 0)
            return outcome.get;
        size_t n = dropped.get.length;
        return n == 0 ? "Nothing queued" : plural(n, "file") ~ " queued";
    }
    Label status = label(&said, "muted", wrap: true, live: Live.polite);
    effect(() { status.setVariant(failed.get ? "error" : "muted"); });
    return panel("pane")(column(gap: 10)(
        label("STRIP METADATA", "heading"),
        hrule(),
        label("Drop PNG files on the window to queue them. Each is copied beside itself as name-stripped.png, "
            ~ "without the text VRChat and vrcd write into pictures.", "muted", wrap: true),
        list,
        status,
        row(gap: 16, cross: CrossAlign.center)(
            button("STRIP ALL", onClick: () {
                string[] left;
                string why;
                size_t done = stripCopies(dropped.peek, left, why);
                batch(() {
                    dropped.set(left);
                    failed.set(left.length > 0);
                    outcome.set(left.length == 0 ? format("Stripped %s", plural(done, "file"))
                        : format("Stripped %d, %d failed: %s", done, left.length, why));
                });
            }, variant: "primary", enabled: () => dropped.get.length > 0),
            button("CLEAR", onClick: () {
                batch(() {
                    dropped.set(null);
                    outcome.set("");
                    failed.set(false);
                });
            }, enabled: () => dropped.get.length > 0),
            button("OPEN", onClick: () { openFolder(dirName(dropped.peek[0])); },
                enabled: () => dropped.get.length > 0, tooltip: "Folder of the first file queued",
                accessName: "Open folder"),
        ),
    ));
}

/// Row of queued file `path`, with REMOVE taking it out of `dropped`.
private Node droppedRow(Signal!(string[]) dropped, string path)
{
    return row(gap: 12, cross: CrossAlign.center)(
        expanded(column(gap: 2)(label(baseName(path), "strong"), label(dirName(path), "muted"))),
        button("REMOVE", onClick: () {
            string[] q;
            foreach (string p; dropped.peek)
                if (p != path)
                    q ~= p;
            dropped.set(q);
        }, variant: "field"),
    );
}

/// Writes a copy of each of `paths` without its iTXt chunks beside it. Count written, the rest into `left` with
/// the first reason in `why`.
private size_t stripCopies(string[] paths, out string[] left, out string why)
{
    import desktop.png : PNG;
    import std.path : extension, stripExtension;
    import std.uni : sicmp;

    size_t done;
    foreach (string path; paths)
    {
        try
        {
            if (sicmp(extension(path), ".png") != 0)
                throw new Exception("Not a PNG: " ~ baseName(path));
            PNG png = PNG(path);
            scope (exit) png.close();
            png.strip(stripExtension(path) ~ "-stripped.png");
            done++;
        }
        catch (Exception ex)
        {
            if (why.length == 0)
                why = ex.msg;
            left ~= path;
        }
    }
    return done;
}

/// VRChat's bundled yt-dlp and ENABLE or DISABLE, read again each time `visible` turns true.
private Node videoPane(bool delegate() visible)
{
    Signal!YtdlpState state = signal(queryYtdlpState());
    Signal!string outcome = signal("");
    effect(() {
        if (visible() == false)
            return;
        state.set(queryYtdlpState());
        outcome.set("");
    });
    Button toggle = button("DISABLE", onClick: () {
        bool ok = toggleYtdlp();
        batch(() {
            state.set(queryYtdlpState());
            outcome.set(ok ? "" : "Could not change it, VRChat may be using it. See the log.");
        });
    }, enabled: () => state.get != YtdlpState.missing);
    effect(() { toggle.setCaption(state.get == YtdlpState.disabled ? "ENABLE" : "DISABLE"); });
    string note()
    {
        if (outcome.get.length > 0)
            return outcome.get;
        final switch (state.get)
        {
        case YtdlpState.enabled:
            return "On. Video players in worlds resolve their links with it.";
        case YtdlpState.disabled:
            return "Off. Video players that need it stay blank, which beats a hang under Proton.";
        case YtdlpState.missing:
            return "Not found. VRChat puts it in place the first time it runs.";
        }
    }
    Label said = label(&note, "muted", wrap: true, live: Live.polite);
    effect(() { said.setVariant(outcome.get.length > 0 ? "error" : "muted"); });
    return panel("pane")(column(gap: 10)(
        label("VIDEO", "heading"),
        hrule(),
        toolRow("yt-dlp", said, toggle),
    ));
}

/// Drop a Portal pairing, with PAIR or CANCEL.
private Node dapPane(Link link)
{
    Button act = button("PAIR", onClick: () {
        if (link.dap.peek == DapState.pairing)
            link.cancelDap();
        else
            link.pairDap();
    }, enabled: () => link.dap.get == DapState.unpaired || link.dap.get == DapState.pairing);
    effect(() { act.setCaption(link.dap.get == DapState.pairing ? "CANCEL" : "PAIR"); });
    string note()
    {
        string n = link.dapNote.get;
        final switch (link.dap.get)
        {
        case DapState.unknown:
            return link.connected.get ? "Asking vrcd-server" : "Not connected";
        case DapState.unpaired:
            return "Not paired. PAIR opens your browser to approve vrcd-server.";
        case DapState.pairing:
            return n.length > 0 ? "Approve code " ~ n ~ " in your browser." : "Asking vrcd-server for a code";
        case DapState.paired:
            return (n.length > 0 ? "Paired as " ~ n : "Paired") ~ ". Unpairing is done on Drop a Portal.";
        }
    }
    return panel("pane")(column(gap: 10)(
        label("DROP A PORTAL", "heading"),
        hrule(),
        toolRow("Pairing", label(&note, "muted", wrap: true), act),
    ));
}

/// Log folders and the log since launch, then with --debug the fakes. `host` takes copies of the log.
private Node diagnosticsSection(Link link, Host host)
{
    Node log = logPane(link, host);
    // The fakes are a long pane, so the page scrolls and the log stops growing with the window.
    if (link.fakes)
        return scroll()(pagePad()(column(gap: 16)(foldersPane(), sized(h: logHeight)(log), debugPane(link))));
    return pagePad()(column(gap: 16)(foldersPane(), expanded(log)));
}

/// Height of the log under --debug, where the page scrolls.
private enum float logHeight = 420;

/// Folders of VRChat's logs, vrcd's data and vrcd's settings, each with where it is.
private Node foldersPane()
{
    return panel("pane")(column(gap: 10)(
        label("FOLDERS", "heading"),
        hrule(),
        folderRow("VRChat logs", "Where VRChat writes the logs vrcd watches.", vrchatLogDir()),
        hrule(),
        folderRow("vrcd data", "Daily logs, the image cache, and the local servers.", vrcdAppDataPath()),
        hrule(),
        folderRow("vrcd settings", "Settings and connection profiles.", vrcdConfigPath()),
    ));
}

/// Folder `name` with `note` and `path` under it, and OPEN, disabled while `path` is missing or empty.
private Node folderRow(string name, string note, string path)
{
    import std.file : exists;

    bool there = path.length > 0 && exists(path);
    string place = there ? path : path.length > 0 ? "Not found: " ~ path : "Not found";
    return toolRow(name,
        column(gap: 2)(label(note, "muted", wrap: true), label(place, "monoMuted", wrap: true)),
        button("OPEN", onClick: () { openFolder(path); }, enabled: () => there, accessName: "Open " ~ name));
}

/// Lines logged since launch, newest at the foot and followed while scrolled there, with COPY taking them all.
private Node logPane(Link link, Host host)
{
    Signal!bool copied = signal(false);
    effect(() {
        link.log.get;
        untracked(() { copied.set(false); });
    });
    return panel("pane")(column(gap: 10)(
        row(gap: 16, cross: CrossAlign.center)(
            label("LOG", "heading"),
            expanded(label(() => copied.get ? "Copied" : plural(link.log.get.length, "line") ~ " since launch",
                "muted")),
            button("COPY", onClick: () {
                host.setClipboard(logText(link.log.peek));
                copied.set(true);
            }, enabled: () => link.log.get.length > 0),
        ),
        hrule(),
        expanded(scroll(follow: true)(virtualList!(ulong, LogLine)(
            items: () => link.log.get,
            key: (LogLine l) => l.seq,
            row: (LogLine delegate() l) => logRow(l)))),
    ));
}

/// One log line: when, how bad, then the message, coloured when it is a warning or worse.
private Node logRow(LogLine delegate() line)
{
    Label level = label(() => logLevelName(line().level), "monoMuted");
    Label text = label(() => line().text, "mono", wrap: true);
    effect(() { text.setTooltip(line().origin); });
    effect(() {
        string v = logVariant(line().level);
        level.setVariant(v == "mono" ? "monoMuted" : v);
        text.setVariant(v);
    });
    return row(gap: 12, cross: CrossAlign.start)(
        label(() => line().time, "monoMuted"),
        sized(w: 72)(level),
        expanded(text),
    );
}

/// Text style of a line at `level`.
private string logVariant(LogLevel level)
{
    switch (level)
    {
    case LogLevel.critical, LogLevel.error: return "error";
    case LogLevel.warning:                  return "warn";
    default:                                return "mono";
    }
}

/// `lines` as plain text, one per line, for a bug report.
private string logText(LogLine[] lines)
{
    string s;
    foreach (ref LogLine l; lines)
        s ~= format("%s %-8s [%s] %s\n", l.time, logLevelName(l.level), l.origin, l.text);
    return s;
}

/// One row of every fake on offer, landing in the inbox the way a real notification does, and CLEAR.
private Node debugPane(Link link)
{
    Node[] lines = [
        label("DEBUGGING", "heading"),
        hrule(),
        label("Fakes take the real path into the inbox and wear a FAKE tag. Answering one never reaches VRChat.",
            "muted", wrap: true),
    ];
    foreach (ref const DebugFake f; DEBUG_FAKES)
    {
        lines ~= toolRow(f.label, label(f.hint, "muted", wrap: true),
            button("ADD", onClick: fakeAdder(link, f.action), accessName: "Add " ~ f.label));
        lines ~= hrule();
    }
    lines ~= toolRow("IN THE INBOX",
        label(() => fakeCount(link.inbox.get) > 0 ? plural(fakeCount(link.inbox.get), "fake") ~ " in the inbox"
            : "No fakes in the inbox", "muted", wrap: true),
        button("CLEAR", onClick: () { link.clearFakes(); }, enabled: () => fakeCount(link.inbox.get) > 0,
            accessName: "Clear fakes"));
    return panel("pane")(column(gap: 10)(lines));
}

/// Handler adding fake `action` to the inbox.
private void delegate() fakeAdder(Link link, string action)
{
    return () { link.addFake(action); };
}

/// Fakes among `entries`.
private size_t fakeCount(InboxEntry[] entries)
{
    size_t n;
    foreach (ref InboxEntry e; entries)
        n += isDebugNotification(e.info.id);
    return n;
}

/// `name` over `note`, with button `b` at the right.
private Node toolRow(string name, Node note, Node b)
{
    return row(gap: 16, cross: CrossAlign.center)(
        expanded(column(gap: 2)(label(name, "strong", wrap: true), note)),
        sized(w: toolButtonWidth)(b),
    );
}

// Profile

/// Longest status message VRChat takes, in characters.
private enum size_t statusMessageMax = 32;

/// Statuses VRChat takes from a client, in picker order.
private immutable string[4] pickableStatuses = ["join me", "active", "ask me", "busy"];

/// Side of the face on the profile page.
private enum float heroFace = 168;

/// Pixels the profile page's face is cut to.
private enum int heroFacePixels = 336;

/// Thumbnail size the profile page's face is asked at.
private enum int heroFaceSize = 512;

/// Height of the band across the top of the profile page.
private enum float heroBanner = 112;

/// Width of the ring around the profile page's face, as the theme pads `faceRing`.
private enum float heroRing = heroFace + 12;

/// Widest the profile page grows, so a bio on a wide window stays readable.
private enum float profileWidth = 960;

/// Own account: the face over a band with your name, what VRChat says about you, the bio and links or the
/// editor in their place, then the status picker.
private Node profilePage(Link link)
{
    Computed!ProfileLookup fetched = computed(() {
        string id = link.selfId.get;
        return id.length > 0 ? link.lookupProfile(id) : ProfileLookup.init;
    });
    Signal!bool editing = signal(false);
    ProfileDraft draft = new ProfileDraft();
    // A save that landed closes the editor, a refusal keeps it open with the reason.
    uint saves = link.profileSaved.peek;
    effect(() {
        uint n = link.profileSaved.get;
        if (n == saves)
            return;
        saves = n;
        untracked(() { editing.set(false); });
    });
    void edit()
    {
        batch(() {
            draft.load(untracked(() => fetched.get).profile);
            link.profileError.set("");
            editing.set(true);
        });
    }

    Node about = column()();
    effect(() {
        bool e = editing.get;
        untracked(() {
            about.setChildren([e ? profileEditor(link, draft, fetched, editing) : aboutPane(link, fetched)]);
        });
    });
    return scroll()(pagePad()(column(cross: CrossAlign.center)(sized(w: profileWidth)(column(gap: 16)(
        profileHero(link, fetched, &edit, editing),
        // One slot, so a hidden pane leaves no second gap.
        column()(profileFacts(link, fetched), lastInstancePane(link)),
        about,
        statusPane(link),
    )))));
}

/// Band, face and name at the top of the profile page, with EDIT PROFILE running `edit` until `editing`.
private Node profileHero(Link link, Computed!ProfileLookup fetched, void delegate() edit, Signal!bool editing)
{
    Node dot = statusDot(() => statusVariant(link.selfStatus.get));
    Label status = label(() => statusName(link.selfStatus.get));
    effect(() { status.setVariant(statusVariant(link.selfStatus.get)); });
    Node face = panel("faceRing")(faceView(heroFace, "faceHero", () => FaceLook(true, link.selfName.get,
        link.face(link.selfPicture.get.fileId, link.selfPicture.get.revision, heroFaceSize, heroFacePixels))));
    // Half the ring hangs over the band, the space beside it keeps the name clear of the other half.
    float over = heroBanner - heroRing / 2;
    Node text = pad(all: 20)(row(gap: 24, cross: CrossAlign.start)(
        sized(w: heroRing - 20, h: heroRing / 2 - 20)(column()()),
        expanded(column(gap: 8)(
            label(() => link.selfName.get.length > 0 ? link.selfName.get : "Not signed in", "hero", wrap: true),
            row(gap: 10, cross: CrossAlign.start)(
                dot,
                status,
                expanded(label(() => link.selfDescription.get, "muted", wrap: true)),
            ),
            label(() => pieces([link.selfPronouns.get, fetched.get.profile.trustRank,
                fetched.get.profile.moderator ? "VRChat Staff" : null]), "muted", wrap: true),
        )),
        button("EDIT PROFILE", onClick: edit, enabled: () => editing.get == false && link.canEditProfile()
            && fetched.get.state == ProfileState.ready, tooltip: "Edit your bio, links, pronouns and languages"),
    ));
    // Text over the face, so the face never takes a press meant for EDIT PROFILE.
    return panel("hero")(stack()(
        sized(h: heroBanner)(panel("banner")(column()())),
        column(cross: CrossAlign.start)(sized(h: over)(column()()), row()(sized(w: 24)(column()()), face)),
        column()(sized(h: heroBanner)(column()()), text),
    ));
}

/// Tiles under the band: when you joined, your languages, platform and instance.
private Node profileFacts(Link link, Computed!ProfileLookup fetched)
{
    string delegate() loading(string delegate() value)
    {
        return () => fetched.get.state == ProfileState.ready ? orDash(value()) : fetched.get.state
            == ProfileState.failed ? "Unavailable" : "Loading";
    }
    return grid(minCell: 200, gap: 12)(
        fact("JOINED", loading(() => fetched.get.profile.dateJoined)),
        fact("LANGUAGES", loading(() => languageList(fetched.get.profile.languages))),
        fact("PLATFORM", loading(() => prettyPlatform(fetched.get.profile.platform))),
        fact("INSTANCE", () => worldNameOf(link, link.location.get)),
    );
}

/// Tile with `caption` over `value`.
private Node fact(string caption, string delegate() value)
{
    return panel("fact")(column(gap: 6)(label(caption, "caption"), label(value, "strong", wrap: true)));
}

/// Names of language codes `codes`, comma separated.
private string languageList(const(string)[] codes)
{
    string r;
    foreach (string c; codes)
        r ~= (r.length > 0 ? ", " : "") ~ languageName(c);
    return r;
}

/// World of instance `at` as the roster names it, its ID when nobody there is a friend, or a dash.
private string worldNameOf(Link link, string at)
{
    if (at.length == 0)
        return "-";
    foreach (ref InstanceGroup g; link.roster.get.instances)
        if (g.worldName.length > 0 && (g.location == at || g.instanceId == at))
            return g.worldName;
    return at;
}

/// Last instance you were in, with OPEN and SELF-INVITE to go back. vrcd-server's survives leaving and its
/// restarts, the local log's only this run, so the log is the fallback.
private Node lastInstancePane(Link link)
{
    string delegate() place = () => link.selfLastPlace.get.length > 0 ? link.selfLastPlace.get : link.location.get;
    string delegate() world = () => link.selfLastPlace.get.length > 0 && link.selfLastWorld.get.length > 0
        ? link.selfLastWorld.get : worldNameOf(link, place());
    Node body = column(gap: 10)();
    effect(() {
        string at = place();
        untracked(() {
            Node[] head = [
                label("LAST INSTANCE", "heading"),
                label(world, "strong", wrap: true),
                label(at, "muted", wrap: true),
            ];
            body.setChildren(head ~ joinLines(link, at));
        });
    });
    return shownWhile(() => place().length > 0, column(gap: 16)(sized(h: 0)(column()()), panel("pane")(body)));
}

/// Bio and links. The self snapshot wins where it says something, the fetched profile fills in the rest.
private Node aboutPane(Link link, Computed!ProfileLookup fetched)
{
    string delegate() bio = () => link.selfBio.get.length > 0 ? link.selfBio.get : fetched.get.profile.bio;
    string delegate() links = () => (link.selfLinks.get.length > 0 ? link.selfLinks.get
        : fetched.get.profile.bioLinks).join("\n");
    return panel("pane")(column(gap: 10)(
        label("BIO", "heading"),
        shownWhile(() => bio().length == 0, label("Nothing written yet", "muted")),
        textLines(bio),
        shownWhile(() => links().length > 0, column(gap: 10)(
            hrule(),
            label("LINKS", "heading"),
            textLines(links, "accent"),
        )),
    ));
}

/// Your own profile as edited, seeded from the fetched one.
private final class ProfileDraft
{
    Signal!string bio;           /// as typed
    Signal!string pronouns;      /// as typed, trimmed on save
    Signal!string[] links;       /// a box per link VRChat takes, blanks dropped on save
    Signal!(string[]) languages; /// codes picked, in order
    Signal!string adding;        /// language picked to add, empty once added

    /// Empty draft, seeded with `load`.
    this()
    {
        bio = signal("");
        pronouns = signal("");
        foreach (size_t i; 0 .. PROFILE_LINKS_MAX)
            links ~= signal("");
        languages = signal(cast(string[]) null);
        adding = signal("");
    }

    /// Seeds the fields from `p`.
    void load(UserProfile p)
    {
        batch(() {
            bio.set(p.bio);
            pronouns.set(p.pronouns);
            foreach (size_t i, Signal!string l; links)
                l.set(i < p.bioLinks.length ? p.bioLinks[i] : "");
            languages.set(p.languages.dup);
            adding.set("");
        });
    }

    /// What saving would change about `p`. Follows the draft.
    ProfileEdit changes(UserProfile p)
    {
        string[] typed;
        foreach (Signal!string l; links)
            typed ~= l.get;
        return profileChanges(p, bio.get, pronouns.get, typed, languages.get);
    }

    /// Why the draft cannot be saved, or empty. Follows the draft.
    string problem()
    {
        if (count(bio.get) > PROFILE_BIO_MAX)
            return format("The bio is too long, %d characters at most.", PROFILE_BIO_MAX);
        if (count(pronouns.get.strip) > PROFILE_PRONOUNS_MAX)
            return format("Pronouns are too long, %d characters at most.", PROFILE_PRONOUNS_MAX);
        foreach (Signal!string l; links)
            if (l.get.strip.length > 0 && isProfileLink(l.get.strip) == false)
                return "A link starts with http:// or https://.";
        return "";
    }
}

/// Editor standing in for the bio and links: the draft, SAVE PROFILE sending only what moved, and CANCEL
/// ending `editing`.
private Node profileEditor(Link link, ProfileDraft draft, Computed!ProfileLookup fetched, Signal!bool editing)
{
    ProfileEdit delegate() changes = () => draft.changes(fetched.get.profile);
    Node[] boxes;
    foreach (size_t i, Signal!string l; draft.links)
        boxes ~= textBox(l, placeholder: "https://", accessName: format("Link %d", i + 1));
    Label outcome = label(() => link.profileSaving.get ? "Saving" : link.profileError.get.length > 0
        ? "Failed: " ~ link.profileError.get : draft.problem(), wrap: true, live: Live.polite);
    effect(() { outcome.setVariant(link.profileSaving.get ? "muted" : "error"); });

    return panel("pane")(column(gap: 14)(
        label("EDIT PROFILE", "heading"),
        hrule(),
        editRow("Bio", column(gap: 4)(
            sized(h: 200)(textArea(draft.bio, placeholder: "Anything you want on your profile", wrap: true,
                accessName: "Bio")),
            label(() => format("%d/%d", count(draft.bio.get), PROFILE_BIO_MAX), "monoMuted"),
        )),
        editRow("Links", column(gap: 8)(boxes)),
        editRow("Pronouns", row(gap: 12)(
            expanded(textBox(draft.pronouns, placeholder: "they/them", accessName: "Pronouns")),
            sized(w: 72)(label(() => format("%d/%d", count(draft.pronouns.get.strip), PROFILE_PRONOUNS_MAX),
                "monoMuted")),
        )),
        editRow("Languages", languagePicker(draft)),
        hrule(),
        row(gap: 16)(
            button("SAVE PROFILE", onClick: () { link.saveProfile(changes()); }, variant: "primary",
                enabled: () => link.canEditProfile() && fetched.get.state == ProfileState.ready
                    && draft.problem().length == 0 && changes().empty == false),
            button("CANCEL", onClick: () { editing.set(false); }, enabled: () => link.profileSaving.get == false),
            expanded(outcome),
        ),
    ));
}

/// Name over to the left of `box`, both from the top.
private Node editRow(string name, Node box)
{
    return row(gap: 12, cross: CrossAlign.start)(
        sized(w: 160)(pad(y: 10)(label(name, "muted"))),
        expanded(box),
    );
}

/// Languages picked as chips a press takes out, and a list to add one from while VRChat takes more.
private Node languagePicker(ProfileDraft draft)
{
    Node chips = row(gap: 8)();
    effect(() {
        string[] held = draft.languages.get;
        untracked(() {
            Node[] cs;
            foreach (string code; held)
                cs ~= languageChip(draft, code);
            if (cs.length == 0)
                cs ~= pad(y: 10)(label("None set", "muted"));
            chips.setChildren(cs);
        });
    });
    // A pick moves into the chips and the list is ready for the next.
    effect(() {
        string code = draft.adding.get;
        if (code.length == 0)
            return;
        untracked(() {
            batch(() {
                if (draft.languages.peek.canFind(code) == false)
                    draft.languages.set(draft.languages.peek ~ code);
                draft.adding.set("");
            });
        });
    });
    return column(gap: 8)(
        chips,
        comboBox(() => offeredLanguages(draft.languages.get), draft.adding, label: (string c) => languageName(c),
            placeholder: "Add a language", enabled: () => draft.languages.get.length < PROFILE_LANGUAGES_MAX,
            accessName: "Add a language"),
    );
}

/// Chip for picked language `code`, taking it out of `draft` when pressed.
private Button languageChip(ProfileDraft draft, string code)
{
    return button(languageName(code), onClick: () {
        draft.languages.set(toggled(draft.languages.peek, code));
    }, variant: "chipOn", tooltip: "Take it out");
}

/// Codes of the named languages not in `held`, by name, one per name.
private string[] offeredLanguages(string[] held)
{
    import std.algorithm.sorting : sort;

    Language[] ls;
    foreach (ref immutable(Language) l; knownLanguages)
        if (held.canFind(l.code) == false && ls.canFind!((Language x) => x.name == l.name) == false)
            ls ~= l;
    ls.sort!((Language a, Language b) => a.name < b.name);
    string[] codes;
    foreach (ref Language l; ls)
        codes ~= l.code;
    return codes;
}

unittest
{
    string[] o = offeredLanguages(["eng"]);
    assert(o.canFind("eng") == false);
    assert(o.canFind("zho") && o.canFind("cmn") == false);
    assert(languageName(o[0]) == "Arabic");
}

/// Status rows and a message box, staged until SET STATUS. The band is what will be sent, CURRENT what VRChat
/// has. A change from VRChat restages both.
private Node statusPane(Link link)
{
    Signal!string staged = signal(link.selfStatus.peek);
    Signal!string message = signal(link.selfDescription.peek);
    effect(() { staged.set(link.selfStatus.get); });
    effect(() { message.set(link.selfDescription.get); });

    bool delegate() tooLong = () => count(message.get) > statusMessageMax;
    Node[] rows;
    foreach (string s; pickableStatuses)
        rows ~= statusRow(link, staged, s);
    Label outcome = label(() => link.statusPending.get ? "Sending" : link.statusError.get.length > 0
        ? "Failed: " ~ link.statusError.get : tooLong() ? "Too long" : "", wrap: true, live: Live.polite);
    effect(() { outcome.setVariant(link.statusError.get.length > 0 || tooLong() ? "error" : "muted"); });

    return panel("pane")(column(gap: 10)(
        label("STATUS", "heading"),
        hrule(),
        column(gap: 2)(rows),
        row(gap: 12)(
            expanded(label("Message", "muted")),
            label(() => format("%d/%d", count(message.get), statusMessageMax), "monoMuted"),
        ),
        row(gap: 8)(
            expanded(textBox(message, placeholder: "What you are up to", accessName: "Status message")),
            button("CLEAR", onClick: () { message.set(""); }, enabled: () => message.get.length > 0,
                variant: "field", tooltip: "Empty the message, sent with SET STATUS"),
        ),
        row(gap: 16)(
            button("SET STATUS", onClick: () { link.setStatus(staged.peek, message.peek); }, variant: "primary",
                enabled: () => link.connected.get && link.statusPending.get == false && tooLong() == false
                    && staged.get.length > 0
                    && (staged.get != link.selfStatus.get || message.get != link.selfDescription.get)),
            button("RESET", onClick: () {
                batch(() {
                    staged.set(link.selfStatus.peek);
                    message.set(link.selfDescription.peek);
                });
            }, enabled: () => staged.get != link.selfStatus.get || message.get != link.selfDescription.get),
        ),
        outcome,
    ));
}

/// Picker row for status `s`, banded while `staged` holds it.
private Node statusRow(Link link, Signal!string staged, string s)
{
    return listItem(onClick: () { staged.set(s); }, selected: () => staged.get == s)(row(gap: 12)(
        statusDot(statusVariant(s)),
        expanded(label(statusName(s), "strong")),
        label(() => link.selfStatus.get == s ? "CURRENT" : "", "muted"),
    ));
}

/// Name VRChat shows for status word `s`.
private string statusName(string s)
{
    switch (s)
    {
    case "join me": return "Join Me";
    case "active":  return "Online";
    case "ask me":  return "Ask Me";
    case "busy":    return "Busy";
    case "":        return "";
    default:        return "Offline";
    }
}

// Status

/// Link and database pane, with RECONNECT, and SIGN IN to bring back a prompt `putAside` hides.
private Node connectionPane(Link link, Signal!uint putAside)
{
    return panel("pane")(column(gap: 10)(
        label("CONNECTION", "heading"),
        hrule(),
        field("vrcd-server", () => link.serverStatus.get),
        field("VRChat", () => link.vrchatStatus.get),
        field("Rate limit", () => orDash(link.rateLimit.get)),
        field("Database", () => link.stats.get.length > 0 ? link.stats.get : "Not asked yet"),
        field("Sign-in", () => signInState(link.auth.get)),
        column()(
            row(gap: 16)(
                button("RECONNECT", onClick: () { link.reconnect(); }, variant: "primary"),
                button("REFRESH STATS", onClick: () { link.askStats(); }, enabled: () => link.connected.get),
            ),
            shownWhile(() => link.auth.get.kind != AuthKind.none && link.auth.get.serial == putAside.get,
                pad(y: 10)(row()(button("SIGN IN", onClick: () { putAside.set(0); }, variant: "primary")))),
        ),
    ));
}

/// What vrcd-server's sign-in waits for in `p`.
private string signInState(AuthPrompt p)
{
    final switch (p.kind)
    {
    case AuthKind.none:        return "Not needed";
    case AuthKind.credentials: return "Waiting for your VRChat account";
    case AuthKind.twoFactor:   return "Waiting for a two-factor code";
    }
}

/// Name and value on one line, the value wrapping.
private Node field(string name, string delegate() value)
{
    return row(gap: 12, cross: CrossAlign.start)(
        sized(w: 130)(label(name, "muted", wrap: true)),
        expanded(textLines(value)),
    );
}

/// How long a copy's control says it copied.
private enum Duration copiedShown = dur!"msecs"(1500);

/// `field` whose value a press copies, the caption saying so for a moment.
private Node copyField(string name, string delegate() value)
{
    Signal!bool copied = signal(false);
    Alarm back;
    ListItem item;
    item = listItem(onClick: () {
        Host h = item.tree ? cast(Host) item.tree.services : null;
        if (h is null)
            return;
        h.setClipboard(value());
        copied.set(true);
        if (back)
            back.cancel();
        back = h.after(copiedShown, () { copied.set(false); });
    }, variant: "fact")(row(gap: 12, cross: CrossAlign.start)(
        sized(w: 130)(label(() => copied.get ? "Copied" : name, "muted", wrap: true)),
        expanded(textLines(value)),
    ));
    return item;
}

/// `text` wrapped in label variant `variant`, a label per line since a label does not break at newlines.
private Node textLines(string delegate() text, string variant = null)
{
    Node lines = column(gap: 2)();
    effect(() {
        string t = text();
        Node[] ls;
        foreach (string l; t.lineSplitter)
            ls ~= label(l, variant, wrap: true);
        lines.setChildren(ls);
    });
    return lines;
}

/// `s`, or a dash when empty.
private string orDash(string s)
{
    return s.length > 0 ? s : "-";
}

// Settings

/// Fields of the profile being edited. Nothing reaches the link before CONNECT, a switch, or ADD.
private final class ProfileForm
{
    Signal!string name;       /// label, empty for the default
    Signal!bool local;        /// run vrcd-server as a child process
    Signal!string serverPath; /// server binary, empty to search beside the app
    Signal!string baseDir;    /// server data folder, empty for its default
    Signal!string listen;     /// extra listen address of a local server, empty for none
    Signal!string host;       /// remote server address
    Signal!string port;       /// remote server port, as typed
    Signal!string secret;     /// shared secret of the remote server
    Signal!bool tls;          /// connect over TLS
    Signal!bool skipVerify;   /// accept any server certificate
    Signal!string caCert;     /// CA file, empty for the system store
    Signal!string clientCert; /// client certificate for mutual TLS
    Signal!string clientKey;  /// key of the client certificate
    Signal!string error;      /// why the form was refused, or empty

    /// Empty form, seeded with `load`.
    this()
    {
        name = signal("");
        local = signal(false);
        serverPath = signal("");
        baseDir = signal("");
        listen = signal("");
        host = signal("");
        port = signal("");
        secret = signal("");
        tls = signal(false);
        skipVerify = signal(false);
        caCert = signal("");
        clientCert = signal("");
        clientKey = signal("");
        error = signal("");
    }

    /// Fills the fields from `p`.
    void load(Profile p)
    {
        batch(() {
            name.set(p.name);
            local.set(p.embeddedServer);
            serverPath.set(p.serverPath);
            baseDir.set(p.baseDir);
            listen.set(p.serverListen);
            host.set(p.host);
            port.set(p.port.to!string);
            secret.set(p.secret);
            tls.set(p.useTls);
            skipVerify.set(p.tlsSkipVerify);
            caCert.set(p.tlsCaCert);
            clientCert.set(p.tlsClientCert);
            clientKey.set(p.tlsClientKey);
            error.set("");
        });
    }

    /// Fields written over `p`. False with `error` set when the port is not a number.
    bool store(ref Profile p)
    {
        ushort n;
        try
            n = port.peek.to!ushort;
        catch (ConvException)
        {
            if (local.peek == false)
            {
                error.set("Port must be a number from 1 to 65535");
                return false;
            }
            n = p.port;
        }
        p.name = name.peek;
        p.embeddedServer = local.peek;
        p.serverPath = serverPath.peek;
        p.baseDir = baseDir.peek;
        p.serverListen = listen.peek;
        p.host = host.peek;
        p.port = n;
        p.secret = secret.peek;
        p.useTls = tls.peek;
        p.tlsSkipVerify = skipVerify.peek;
        p.tlsCaCert = caCert.peek;
        p.tlsClientCert = clientCert.peek;
        p.tlsClientKey = clientKey.peek;
        error.set("");
        return true;
    }
}

/// Saved connection in the profile list.
private struct ProfileEntry
{
    size_t index; /// place in the saved list
    string name;  /// shown name
}

/// Link state, connection profiles with a form for the active one and CONNECT, then preferences. SIGN IN
/// brings back a prompt `putAside` hides.
private Node settingsPage(Link link, Signal!uint putAside, Host host, FontPref fonts)
{
    ProfileForm form = new ProfileForm();
    effect(() {
        link.activeProfile.get;
        form.load(link.profile());
    });
    // A profile named from self while the form shows it blank.
    effect(() {
        link.profiles.get;
        string name = link.profile().name;
        if (name.length > 0 && form.name.peek.length == 0)
            form.name.set(name);
    });
    Signal!bool armed = signal(false);
    /// Edited active profile, or false when the form is refused.
    bool edited(out Profile p)
    {
        p = link.profile();
        return form.store(p);
    }

    /// Profile `i`'s row, lit while it is the active one. Pressing another connects to it.
    Node entryRow(ProfileEntry e)
    {
        return listItem(onClick: () {
            Profile p;
            if (e.index != link.activeProfile.peek && edited(p))
            {
                armed.set(false);
                link.switchProfile(e.index, p);
            }
        }, selected: () => link.activeProfile.get == e.index)(label(e.name, "strong"));
    }

    Node idle = row(gap: 16)(
        button("ADD", onClick: () {
            Profile p;
            if (edited(p))
                link.addProfile(p);
        }),
        button("REMOVE", onClick: () { armed.set(true); }, enabled: () => link.profiles.get.length > 1),
    );
    Node arming = row(gap: 16)(
        button("CANCEL", onClick: () { armed.set(false); }),
        button("REMOVE", onClick: () {
            armed.set(false);
            link.removeProfile();
        }, variant: "danger"),
        label("Removes the entry only, the server's files stay.", "muted"),
    );
    Node actions = pad()(idle);
    effect(() { actions.setChildren([armed.get ? arming : idle]); });

    Node localFields = localServerFields(form);
    Node remoteFields = remoteServerFields(form);
    Node where = pad()(localFields);
    effect(() { where.setChildren([form.local.get ? localFields : remoteFields]); });
    Label outcome = label(() => form.error.get.length > 0 ? form.error.get : "Saves the profile and connects with it.",
        live: Live.polite);
    effect(() { outcome.setVariant(form.error.get.length > 0 ? "error" : "muted"); });

    return scroll()(pagePad()(column(gap: 16)(
        connectionPane(link, putAside),
        panel("pane")(column(gap: 10)(
            label("CONNECTION PROFILES", "heading"),
            hrule(),
            keyedColumn(() => profileEntries(link.profiles.get), (ProfileEntry e) => e.index.to!string ~ e.name,
                &entryRow, gap: 2),
            actions,
        )),
        panel("pane")(column(gap: 10)(
            label(() => "PROFILE: " ~ link.profileName(), "heading"),
            hrule(),
            formRow("Name", textBox(form.name, placeholder: "Named after the account once signed in",
                accessName: "Name")),
            checkbox(form.local, "Run vrcd-server on this computer"),
            where,
            row(gap: 16)(
                button("CONNECT", onClick: () {
                    Profile p;
                    if (edited(p))
                        link.connectWith(p);
                }, variant: "primary"),
                outcome,
            ),
        )),
        prefsPane(link, host, fonts),
        buildPane(),
    )));
}

/// Version, build date, compiler, author and license of this app.
private Node buildPane()
{
    import desktop.config : VERSION;

    static immutable string compiler = format("%s %u.%03u", __VENDOR__, __VERSION__ / 1000, __VERSION__ % 1000);
    return panel("pane")(column(gap: 10)(
        label("ABOUT", "heading"),
        hrule(),
        field("Version", () => VERSION),
        field("Built", () => __TIMESTAMP__),
        field("Compiler", () => compiler),
        field("Author", () => "dd86k"),
        field("License", () => "BSD-3-Clause-Clear"),
    ));
}

/// `names` with their places.
private ProfileEntry[] profileEntries(string[] names)
{
    ProfileEntry[] e;
    foreach (size_t i, string n; names)
        e ~= ProfileEntry(i, n);
    return e;
}

/// Fields of a server run on this computer.
private Node localServerFields(ProfileForm form)
{
    return column(gap: 10)(
        formRow("Server path", textBox(form.serverPath, placeholder: "Beside this app",
            accessName: "Server path")),
        formRow("Server folder", textBox(form.baseDir, placeholder: "Server default", accessName: "Server folder")),
        formRow("Listen address", textBox(form.listen, placeholder: "None, only this app",
            accessName: "Listen address")),
    );
}

/// Fields of a server reached over the network.
private Node remoteServerFields(ProfileForm form)
{
    return column(gap: 10)(
        formRow("Host", textBox(form.host, accessName: "Host")),
        formRow("Port", textBox(form.port, accessName: "Port")),
        formRow("Secret", textBox(form.secret, accessName: "Secret", password: true)),
        checkbox(form.tls, tlsAvailable() ? "Connect over TLS" : "Connect over TLS (OpenSSL not found)",
            enabled: () => tlsAvailable()),
        formRow("CA certificate", textBox(form.caCert, placeholder: "System store", accessName: "CA certificate",
            enabled: () => form.tls.get)),
        formRow("Certificate", textBox(form.clientCert, placeholder: "None", accessName: "Client certificate",
            enabled: () => form.tls.get)),
        formRow("Key", textBox(form.clientKey, placeholder: "None", accessName: "Client key",
            enabled: () => form.tls.get)),
        checkbox(form.skipVerify, "Skip certificate check", enabled: () => form.tls.get),
    );
}

/// Narrowest a form row keeps its caption beside the box.
private enum float formRowWidth = 520;

/// Caption `name` beside `box`, or over it where narrow. `box` is made once for each.
private Node formRow(string name, lazy Node box)
{
    return squeeze()(
        fits(minW: formRowWidth)(row(gap: 12)(
            sized(w: 160)(label(name, "muted")),
            expanded(box),
        )),
        column(gap: 4)(label(name, "muted"), box),
    );
}

/// Notification, picture and window preferences. Edits apply at once and are saved by `link`.
private Node prefsPane(Link link, Host host, FontPref fonts)
{
    Signal!bool contrast = signal(link.settings.highContrast);
    effect(() {
        bool on = contrast.get;
        link.editPrefs((ref Settings s) { s.highContrast = on; });
        fonts.apply(link.settings);
    });
    Signal!bool mute = pref!"notifyMute"(link);
    bool delegate() live = () => mute.get == false;

    Node[] backends = [checkbox(pref!"notifyXSOverlay"(link), "XSOverlay / WayVR", enabled: live)];
    version (Windows)
        backends ~= checkbox(pref!"notifyOVRToolkit"(link), "OVR Toolkit", enabled: live);
    version (linux)
        backends ~= checkbox(pref!"notifyDesktop"(link), "Desktop (notify-send)", enabled: live);
    backends ~= checkbox(pref!"notifySound"(link), "Sound", enabled: live);

    Node[] events;
    foreach (size_t i; 0 .. notifyEventLabels.length)
        events ~= checkbox(eventPref(link, i), notifyEventLabels[i], enabled: live);

    return panel("pane")(column(gap: 10)(
        label("PREFERENCES", "heading"),
        hrule(),
        checkbox(pref!"insertPictureMetadata"(link), "Write metadata into VRChat pictures"),
        checkbox(pref!"tray"(link), "Tray icon, closing the window hides it"),
        prefSlider(pref!"feedPageSize"(link), "Feed page", 10, 100, 5, "%.0f rows", null),
        label("Appearance", "heading"),
        fontRow(link, host, fonts),
        prefSlider(pref!"uiScale"(link), "UI scale", minUiScale, maxUiScale, 25, "%.0f%%", null),
        label("The UI scale changes the next time vrcd starts.", "muted", wrap: true),
        checkbox(contrast, fonts.builtIn ? "High contrast" : "High contrast (not with --theme)",
            enabled: () => fonts.builtIn),
        checkbox(pref!"actionLabels"(link), "Names under the inbox action icons"),
        label("Notifications", "heading"),
        checkbox(mute, "Mute all"),
        grid(minCell: 260, gap: 4)(backends),
        prefSlider(pref!"notifyVolume"(link), "Volume", 0, 1, 0.1, "%.1f", live),
        prefSlider(pref!"notifyOpacity"(link), "Opacity", 0, 1, 0.1, "%.1f", live),
        prefSlider(pref!"notifyTimeout"(link), "Timeout", 1, 30, 1, "%.0f s", live),
        row(gap: 16)(
            button("TEST", onClick: () { link.testNotification(); },
                tooltip: "Send a test notification, even when muted"),
        ),
        label("Notify on", "heading"),
        grid(minCell: 200, gap: 4)(events),
    ));
}

/// Font and text size in use, CHANGE picking them in the font dialog over `host` and DEFAULT going back to the
/// built-in ones. `fonts` applies them at once.
private Node fontRow(Link link, Host host, FontPref fonts)
{
    /// Font and body text size of `s`, as shown.
    string describe(const Settings s)
    {
        string name = s.fontPath.length == 0 ? "Default font"
            : s.fontFamily.length > 0 ? s.fontFamily : baseName(s.fontPath);
        return format("%s, %.0f px", name, fonts.bodySize(s.fontSize));
    }

    Signal!string shown = signal(describe(link.settings));
    /// Saves `edit` to the font settings and applies them.
    void change(scope void delegate(ref Settings) edit)
    {
        link.editPrefs(edit);
        Settings s = link.settings;
        fonts.apply(s);
        shown.set(describe(s));
    }

    FontFamily[] known; /// families on offer, read on the first open
    /// Families on offer.
    FontFamily[] families()
    {
        if (known is null)
            known = pickableFamilies();
        return known;
    }

    FontDialog picker = fontDialog("Font", onPick: (FontChoice c) {
        change((ref Settings s) {
            s.fontPath = c.face.file.path;
            s.fontFace = c.face.file.face;
            s.fontFamily = c.family;
            s.fontSize = fonts.settingFor(c.size);
        });
    }, minSize: minBodySize, maxSize: maxBodySize, families: &families);
    string byDefault = describe(Settings.init);
    return formRow("Font", row(gap: 16, cross: CrossAlign.center)(
        expanded(label(() => shown.get, wrap: true)),
        button("CHANGE", onClick: () {
            Settings s = link.settings;
            FontChoice c = FontChoice(s.fontFamily, FontFace(fonts.bodyFont(s)), fonts.bodySize(s.fontSize));
            // The default font is a file, so its family is the one holding it.
            if (c.family.length == 0)
                foreach (ref FontFamily f; families())
                    foreach (ref FontFace x; f.faces)
                        if (x.file.path == c.face.file.path)
                            c.family = f.name;
            picker.open(host, c);
        }),
        button("DEFAULT", onClick: () {
            change((ref Settings s) {
                s.fontPath = null;
                s.fontFace = 0;
                s.fontFamily = null;
                s.fontSize = baseFontSize;
            });
        }, enabled: () => shown.get != byDefault),
    ));
}

/// Signal for preference `field` of the saved settings, written back through `link` as it changes.
private Signal!(typeof(__traits(getMember, Settings, field))) pref(string field)(Link link)
{
    alias T = typeof(__traits(getMember, Settings, field));
    Signal!T v = signal(__traits(getMember, link.settings, field));
    effect(() {
        T x = v.get;
        link.editPrefs((ref Settings s) { __traits(getMember, s, field) = x; });
    });
    return v;
}

/// Signal for notifying on event type `i` of `notifyEventLabels`, written back through `link` as it changes.
private Signal!bool eventPref(Link link, size_t i)
{
    Signal!bool v = signal(link.settings.notifyEventFilter[i]);
    effect(() {
        bool x = v.get;
        link.editPrefs((ref Settings s) { s.notifyEventFilter[i] = x; });
    });
    return v;
}

/// Slider captioned `name` over `v` from `lo` to `hi` in steps of `step`, the value shown with format `fmt`.
private Node prefSlider(Signal!float v, string name, float lo, float hi, float step, string fmt,
    bool delegate() enabled)
{
    return row(gap: 12)(
        sized(w: 160)(label(name, "muted")),
        expanded(slider(v, lo, hi, step, enabled: enabled, accessName: name)),
        sized(w: 64)(label(() => format(fmt, v.get), "mono")),
    );
}
