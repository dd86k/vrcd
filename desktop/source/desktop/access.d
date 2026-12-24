/// Nodes for what the views say without words: status shapes, and what only a screen reader hears.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.access;

import std.algorithm.comparison : min;
import std.format : format;

import dentrite.access : AccessInfo, Live, Role;
import dentrite.containers : PanelStyle;
import dentrite.geom : Color, Point, Rect;
import dentrite.node : Constraints, Node, PaintContext, Size;

import desktop.inbox : arrivalText;
import desktop.link : InboxEntry;

/// Status mark, a shape per status so it reads without its colour.
final class StatusMark : Node
{
    private float side;     /// width and height
    private string variant; /// panel variant giving the colour and shape, null for blank
    private string spoken;  /// status name for screen readers, empty where a label beside it has it

    /// Mark `side` across, blank until `show`.
    this(float side)
    {
        this.side = side;
    }

    /// Shows panel variant `variant`, read out as `spoken`.
    void show(string variant, string spoken)
    {
        if (variant == this.variant && spoken == this.spoken)
            return;
        this.variant = variant;
        this.spoken = spoken;
        markNeedsPaint();
    }

    /// Text when it has something to say, so rows named by their content take it in.
    override void describe(ref AccessInfo a)
    {
        a.role = spoken.length > 0 ? Role.label : Role.none;
        a.label = spoken;
    }

    /// Its side, both ways.
    protected override Size performLayout(Constraints c)
    {
        return c.constrain(Size(side, side));
    }

    /// Disc when online, triangle for Join Me, diamond for Ask Me, square when busy, ring when offline.
    override void paint(ref PaintContext ctx, Point origin)
    {
        if (variant.length == 0)
            return;
        Color fill = ctx.style!PanelStyle(variant).fill;
        float d = min(size.w, size.h);
        float x = origin.x;
        float y = origin.y;
        switch (variant)
        {
        case "joinMe":
            float h = d * 0.866f; // equilateral
            float top = y + (d - h) / 2;
            ctx.list.polygon([Point(x + d / 2, top), Point(x + d, top + h), Point(x, top + h)], fill);
            break;
        case "active":
            ctx.list.rect(Rect(x, y, d, d), fill, d / 2);
            break;
        case "askMe":
            ctx.list.polygon([Point(x + d / 2, y), Point(x + d, y + d / 2), Point(x + d / 2, y + d),
                Point(x, y + d / 2)], fill);
            break;
        case "busy":
            float gap = d * 0.08f;
            ctx.list.rect(Rect(x + gap, y + gap, d - gap * 2, d - gap * 2), fill, d * 0.1f);
            break;
        default:
            float line = d * 0.2f;
            ctx.list.rect(Rect(x, y, d, d), Color.init, d / 2, fill, line);
        }
    }
}

/// Child kept from screen readers, for pictures of what a label beside them says.
final class Unspoken : Node
{
    /// Wraps `child`.
    this(Node child)
    {
        add(child);
    }

    /// Hidden, with everything in it.
    override void describe(ref AccessInfo a)
    {
        a.hidden = true;
    }

    /// The child's size.
    protected override Size performLayout(Constraints c)
    {
        children[0].offset = Point.init;
        return children[0].layout(c);
    }
}

/// Line only screen readers get, read out as it changes. Takes no room.
final class Announcer : Node
{
    private string text; /// last announcement

    /// Reads out `message` once the reader is idle.
    void say(string message)
    {
        if (message.length == 0)
            return;
        // HACK: only a changed text is read out, so a repeat gets a trailing space.
        text = message == text ? message ~ " " : message;
        markNeedsPaint();
    }

    /// Live text.
    override void describe(ref AccessInfo a)
    {
        a.role = text.length > 0 ? Role.label : Role.none;
        a.label = text;
        a.live = Live.polite;
    }

    /// Nothing.
    protected override Size performLayout(Constraints c)
    {
        return c.constrain(Size(0, 0));
    }
}

/// Picks out the inbox entries worth announcing.
struct Arrivals
{
    long since;               /// UNIX time, entries from before it are old news
    private bool[string] met; /// IDs of the entries seen so far

    /// Announcement for what `inbox` holds that it did not before, or empty.
    string take(InboxEntry[] inbox)
    {
        size_t n;
        string last;
        foreach (ref InboxEntry e; inbox)
        {
            if (e.info.id in met)
                continue;
            met[e.info.id] = true;
            // 0 when VRChat gave no time.
            if (e.info.receivedAtUnix != 0 && e.info.receivedAtUnix < since)
                continue;
            n++;
            last = arrivalText(e.info);
        }
        return n > 1 ? format("%d new notifications", n) : last;
    }
}

// Each entry once, old ones never, and also after the inbox was emptied and filled again.
unittest
{
    import vrcd.notifications : NotificationInfo;

    InboxEntry entry(string id, long at)
    {
        NotificationInfo info;
        info.id = id;
        info.notificationType = "friendRequest";
        info.senderName = "Aster";
        info.receivedAtUnix = at;
        return InboxEntry(info);
    }

    Arrivals a = Arrivals(100);
    InboxEntry old = entry("a", 50);
    InboxEntry fresh = entry("b", 150);
    assert(a.take([old]) == "");
    assert(a.take([old, fresh]) == arrivalText(fresh.info));
    assert(a.take([old, fresh]) == "");
    assert(a.take(null) == "");
    assert(a.take([old, fresh]) == "");
    assert(a.take([entry("c", 160), entry("d", 0)]) == "2 new notifications");
}

// A mark speaks only when told to, and a repeated announcement still changes the text.
unittest
{
    StatusMark m = new StatusMark(20);
    AccessInfo a;
    m.show("busy", null);
    m.describe(a);
    assert(a.role == Role.none);
    m.show("busy", "Busy");
    m.describe(a);
    assert(a.role == Role.label && a.label == "Busy");

    Announcer n = new Announcer;
    n.say("Connected");
    string first = n.text;
    n.say("Connected");
    assert(n.text != first);
    n.say("Connected");
    assert(n.text == first);
}
