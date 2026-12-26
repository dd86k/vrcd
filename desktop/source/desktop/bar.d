/// What the side bar holds: the views, and the ones and the friends pinned to it.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.bar;

import std.algorithm.searching : canFind, countUntil, startsWith;
import std.traits : EnumMembers;

/// Views of the app. The names are saved in the settings and taken by `--page`.
enum View : size_t
{
    online,
    inbox,
    feed,
    friends,
    groups,
    stuff,
    profile,
    rules,
    muted,
    blocked,
    pictures,
    tools,
    diagnostics,
    settings,
    more, /// lists the others, always on the bar
}

/// Entry of the bar: a view, or a friend when `userId` is set.
struct Pin
{
    View view;     /// view opened, unused for a friend
    string userId; /// friend whose pane opens, or empty

    /// Pin of friend `id`.
    static Pin friend(string id)
    {
        Pin p;
        p.userId = id;
        return p;
    }
}

/// Pins saved as `names`, view names and user IDs. Unknown ones and repeats are left out.
/// NOTE: v0.7.0 saved TOOLS as "other".
Pin[] parsePins(const(string)[] names)
{
    Pin[] pins;
    foreach (string name; names)
    {
        Pin p;
        bool known;
        if (name.startsWith("usr_"))
        {
            p = Pin.friend(name);
            known = true;
        }
        else
            foreach (View v; EnumMembers!View)
                if (v != View.more && viewName(v) == (name == "other" ? "tools" : name))
                {
                    p = Pin(v);
                    known = true;
                }
        if (known && pins.canFind(p) == false)
            pins ~= p;
    }
    return pins;
}

/// `pins` as the settings save them.
string[] pinNames(const(Pin)[] pins)
{
    string[] names;
    foreach (ref const(Pin) p; pins)
        names ~= p.userId.length > 0 ? p.userId : viewName(p.view);
    return names;
}

/// Saved name of `v`.
private string viewName(View v)
{
    import std.conv : to;

    return v.to!string;
}

/// View the app opens on: the first one pinned, MORE when none is.
View openingView(const(Pin)[] pins)
{
    foreach (ref const(Pin) p; pins)
        if (p.userId.length == 0)
            return p.view;
    return View.more;
}

/// `pins` with `p` added at the end, or taken out when already there.
Pin[] togglePin(Pin[] pins, Pin p)
{
    Pin[] r;
    foreach (Pin x; pins)
        if (x != p)
            r ~= x;
    return r.length == pins.length ? r ~ p : r;
}

/// `pins` with `p` moved or added to slot `at`, slots counted between the pins as they stand.
Pin[] placePin(Pin[] pins, Pin p, size_t at)
{
    ptrdiff_t was = pins.countUntil(p);
    Pin[] r;
    foreach (Pin x; pins)
        if (x != p)
            r ~= x;
    // Taking it out moves the slots after it up one.
    if (was >= 0 && was < at)
        at--;
    if (at > r.length)
        at = r.length;
    return r[0 .. at] ~ p ~ r[at .. $];
}

/// `pins` with `p` one place up, or down when `down`. The same at either end.
Pin[] stepPin(Pin[] pins, Pin p, bool down)
{
    ptrdiff_t was = pins.countUntil(p);
    if (was < 0 || (down == false && was == 0))
        return pins;
    return placePin(pins, p, down ? was + 2 : was - 1);
}

unittest
{
    Pin[] pins = parsePins(["inbox", "usr_a", "nope", "more", "inbox", "feed"]);
    assert(pins == [Pin(View.inbox), Pin.friend("usr_a"), Pin(View.feed)]);
    assert(pinNames(pins) == ["inbox", "usr_a", "feed"]);
    assert(openingView(pins) == View.inbox);
    assert(openingView([Pin.friend("usr_a")]) == View.more);
    assert(parsePins(["other", "tools"]) == [Pin(View.tools)]);

    assert(togglePin(pins, Pin(View.feed)) == pins[0 .. 2]);
    assert(togglePin(pins, Pin(View.stuff)) == pins ~ Pin(View.stuff));
}

// Dropped on either side of itself a pin stays put.
unittest
{
    Pin a = Pin(View.inbox), b = Pin(View.feed), c = Pin(View.stuff);
    assert(placePin([a, b, c], b, 1) == [a, b, c]);
    assert(placePin([a, b, c], b, 2) == [a, b, c]);
    assert(placePin([a, b, c], a, 3) == [b, c, a]);
    assert(placePin([a, b, c], c, 0) == [c, a, b]);
    assert(placePin([a, b], c, 1) == [a, c, b]);
    assert(placePin([], c, 4) == [c]);
}

// One place at a time, stopping at the ends.
unittest
{
    Pin a = Pin(View.inbox), b = Pin(View.feed), c = Pin(View.stuff);
    assert(stepPin([a, b, c], b, false) == [b, a, c]);
    assert(stepPin([a, b, c], b, true) == [a, c, b]);
    assert(stepPin([a, b, c], a, false) == [a, b, c]);
    assert(stepPin([a, b, c], c, true) == [a, b, c]);
    assert(stepPin([a, b], c, true) == [a, b]);
}
