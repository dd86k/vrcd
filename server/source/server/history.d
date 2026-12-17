/// One person's history read off the event log: where they went, when they
/// were last on, and how long you spent in the same instance.
///
/// A place is held from the event that put someone there until the next one
/// that moved them, but only as long as the log was recording: past the end
/// of a recording the server would not have seen them leave, so a stint is
/// cut there rather than stretched across the gap.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module server.history;

import std.algorithm.comparison : max, min;
import std.datetime.systime : SysTime;
import std.json;
import std.string : indexOf, startsWith;

import server.database : EventRow;
import vrcd.timerange : TimeRange, findRange;

/// Event types read for the person asked about.
immutable string[] HISTORY_TYPES = [
    "friend-online", "friend-offline", "friend-active", "friend-location",
    "friend-add", "friend-delete",
];

/// Event types read for you, to compare against theirs.
immutable string[] SELF_HISTORY_TYPES = [ "user-location" ];

/// Most places listed.
enum size_t HISTORY_PLACES = 20;

/// Build a `user_history` body from `theirs` and `mine`, both oldest first.
///
/// Params:
///   theirs = The person's rows, `HISTORY_TYPES`.
///   mine = Your rows, `SELF_HISTORY_TYPES`.
///   theirCovered = Merged spans the log vouches for their events.
///   myCovered = Same for yours. Imports carry none of your moves, so live
///     recordings only.
///   now = Current time in the stored format.
///   worldName = Name of a world ID the rows did not name, or empty.
JSONValue buildHistory(const(EventRow)[] theirs, const(EventRow)[] mine,
    const(TimeRange)[] theirCovered, const(TimeRange)[] myCovered, string now,
    scope string delegate(string worldId) worldName)
{
    JSONValue history = JSONValue.emptyObject;
    if (theirs.length)
        history["since"] = JSONValue(theirs[0].receivedAt);

    string lastOnline;
    string lastOffline;
    foreach (ref const(EventRow) row; theirs)
    {
        if (row.eventType == "friend-online")
            lastOnline = row.receivedAt;
        else if (row.eventType == "friend-offline")
            lastOffline = row.receivedAt;
    }
    if (lastOnline.length)
        history["lastOnline"] = JSONValue(lastOnline);
    if (lastOffline.length)
        history["lastOffline"] = JSONValue(lastOffline);

    Stint[] their = stints(theirs, theirCovered, now);

    bool partial;
    foreach (ref const(Stint) s; their)
        if (s.location.length && s.seen < s.to)
            partial = true;
    history["partial"] = JSONValue(partial);

    JSONValue[] places;
    foreach_reverse (size_t i, ref const(Stint) s; their)
    {
        if (places.length == HISTORY_PLACES)
            break;
        if (s.location.startsWith("wrld_") == false)
            continue;
        string worldId = worldIdOf(s.location);
        JSONValue place = JSONValue([
            "at":       JSONValue(s.from),
            "location": JSONValue(s.location),
            "worldId":  JSONValue(worldId),
        ]);
        string name = s.worldName.length ? s.worldName : worldName(worldId);
        if (name.length)
            place["worldName"] = JSONValue(name);
        // No `until` on the last stint, uncut: it is where they are now.
        // A cut one ends where the log stopped, so they stayed at least that long.
        if (i + 1 < their.length || s.seen < s.to)
            place["until"] = JSONValue(s.seen);
        if (s.seen < s.to)
            place["cut"] = JSONValue(true);
        places ~= place;
    }
    history["places"] = JSONValue(places);

    Overlap shared_ = overlap(their, stints(mine, myCovered, now));
    JSONValue together = JSONValue([
        "seconds":  JSONValue(shared_.seconds),
        "sessions": JSONValue(shared_.sessions),
    ]);
    if (shared_.last.length)
        together["last"] = JSONValue(shared_.last);
    if (mine.length)
        together["since"] = JSONValue(mine[0].receivedAt);
    history["together"] = together;
    return history;
}

private:

/// One stay in one place.
struct Stint
{
    string from;
    /// Where the next stint starts, or now.
    string to;
    /// End as far as the log vouches for it, at most `to`.
    string seen;
    /// Instance, "offline", or empty when unknown.
    string location;
    /// World name the event carried, if any.
    string worldName;
}

/// Time two people spent in the same instance.
struct Overlap
{
    long seconds;
    long sessions;
    /// End of the most recent one.
    string last;
}

/// Stints `rows` describe, consecutive repeats of a place folded together.
Stint[] stints(const(EventRow)[] rows, const(TimeRange)[] covered, string now)
{
    Stint[] list;
    foreach (ref const(EventRow) row; rows)
    {
        JSONValue content = rowContent(row.data);
        string location;
        if (movesTo(row.eventType, content, location) == false)
            continue;
        if (list.length && list[$ - 1].location == location)
            continue;
        if (list.length)
            list[$ - 1].to = row.receivedAt;
        list ~= Stint(row.receivedAt, null, null, location, worldNameIn(content));
    }
    if (list.length)
        list[$ - 1].to = max(now, list[$ - 1].from);
    foreach (ref Stint s; list)
        s.seen = vouchedUntil(s.from, s.to, covered);
    return list;
}

/// Set `location` to where an event of `type` puts its person. False when
/// it says nothing about that.
bool movesTo(string type, ref const(JSONValue) content, out string location)
{
    switch (type)
    {
    case "friend-offline", "friend-active":
        location = "offline";
        return true;
    // Nothing is heard about somebody after unfriending them.
    case "friend-delete":
        return true;
    // Online with no location is somewhere unknown.
    case "friend-online":
        location = stringIn(content, "location");
        return location != "traveling";
    case "friend-location", "user-location":
        location = stringIn(content, "location");
        return location.length && location != "traveling";
    default:
        return false;
    }
}

/// End of `[from, to)` as far as `covered` vouches for it: `to`, where the
/// recording holding `from` stopped, or `from` when none held it.
string vouchedUntil(string from, string to, const(TimeRange)[] covered)
{
    ptrdiff_t i = findRange(covered, from);
    if (i < 0)
        return from;
    return min(covered[i].to, to);
}

/// Time `a` and `b` spent in the same instance. Both tile time in order,
/// so one pass walks them together.
Overlap overlap(const(Stint)[] a, const(Stint)[] b)
{
    Overlap o;
    size_t i;
    size_t j;
    while (i < a.length && j < b.length)
    {
        string from = max(a[i].from, b[j].from);
        string to = min(a[i].seen, b[j].seen);
        if (from < to && a[i].location == b[j].location && isInstance(a[i].location))
        {
            o.seconds += secondsBetween(from, to);
            // Touching the last one is the same visit, cut by a fold.
            if (from != o.last)
                ++o.sessions;
            o.last = to;
        }
        if (a[i].to < b[j].to)
            ++i;
        else
            ++j;
    }
    return o;
}

/// Whether `location` names an instance and not just a world.
bool isInstance(string location)
{
    return location.startsWith("wrld_") && location.indexOf(':') > 0;
}

/// World ID at the head of `location`.
string worldIdOf(string location)
{
    ptrdiff_t colon = location.indexOf(':');
    return colon > 0 ? location[0 .. colon] : location;
}

/// Whole seconds from `from` to `to`, or 0 when either is not a timestamp.
long secondsBetween(string from, string to)
{
    try
        return (SysTime.fromISOExtString(to) - SysTime.fromISOExtString(from)).total!"seconds";
    catch (Exception)
        return 0;
}

/// The `content` object inside a stored envelope, or a null JSON value.
JSONValue rowContent(string data)
{
    try
    {
        JSONValue envelope = parseJSON(data);
        if (const(JSONValue)* c = "content" in envelope)
        {
            if (c.type == JSONType.string)
                return parseJSON(c.str);
            if (c.type == JSONType.object)
                return *c;
        }
    }
    catch (Exception) {}
    return JSONValue.init;
}

/// String member `key` of `j`, or empty.
string stringIn(ref const(JSONValue) j, string key)
{
    if (j.type != JSONType.object)
        return null;
    if (const(JSONValue)* v = key in j)
        if (v.type == JSONType.string)
            return v.str;
    return null;
}

/// World name an event carried, flat or under `world`.
string worldNameIn(ref const(JSONValue) content)
{
    string name = stringIn(content, "worldName");
    if (name.length)
        return name;
    if (content.type == JSONType.object)
        if (const(JSONValue)* w = "world" in content)
            return stringIn(*w, "name");
    return null;
}

/// Stored envelope for an event of `type` with `content`.
version (unittest)
EventRow row(string at, string type, JSONValue content)
{
    return EventRow(at, type, JSONValue([
        "type":    JSONValue(type),
        "content": JSONValue(content.toString()),
    ]).toString());
}

/// `HH:MM` on a fixed day, in the stored format.
version (unittest)
string t(string hhmm)
{
    return "2026-01-01T" ~ hhmm ~ ":00.000Z";
}

// They are at A then B, go offline, come back to A. You follow them around
// a little behind. Every overlap counts, in order, with names from the event
// or the cache.
unittest
{
    enum string A = "wrld_a:1~region(eu)";
    enum string B = "wrld_b:2~region(eu)";
    JSONValue at(string location)
    {
        return JSONValue([ "userId": JSONValue("usr_f"), "location": JSONValue(location) ]);
    }

    JSONValue named = at(A);
    named["worldName"] = JSONValue("Home");
    EventRow[] theirs = [
        row(t("10:00"), "friend-online", named),
        row(t("10:30"), "friend-location", at(B)),
        row(t("10:45"), "friend-location", at(B)),
        row(t("11:00"), "friend-offline", JSONValue([ "userId": JSONValue("usr_f") ])),
        row(t("12:00"), "friend-online", at(A)),
        EventRow(t("12:10"), "friend-location", "not json"),
    ];
    EventRow[] mine = [
        row(t("10:10"), "user-location", at(A)),
        row(t("10:40"), "user-location", at(B)),
        row(t("10:50"), "user-location", at("offline")),
        row(t("12:05"), "user-location", at(A)),
    ];
    TimeRange[] all = [ TimeRange(t("09:00"), t("13:00")) ];
    string cached(string worldId)
    {
        return worldId == "wrld_b" ? "Bar" : null;
    }

    JSONValue h = buildHistory(theirs, mine, all, all, t("12:30"), &cached);
    assert(h["since"].str == t("10:00"));
    assert(h["lastOnline"].str == t("12:00"));
    assert(h["lastOffline"].str == t("11:00"));
    assert(h["partial"].boolean == false);

    JSONValue[] places = h["places"].array;
    assert(places.length == 3);
    assert(places[0]["at"].str == t("12:00"));
    assert("until" !in places[0]);
    assert("worldName" !in places[0]);
    assert(places[1]["location"].str == B);
    assert(places[1]["worldName"].str == "Bar");
    assert(places[1]["until"].str == t("11:00"));
    assert("cut" !in places[1]);
    assert(places[2]["worldId"].str == "wrld_a");
    assert(places[2]["worldName"].str == "Home");
    assert(places[2]["until"].str == t("10:30"));

    // 20 at A, 10 at B, 25 at A again.
    assert(h["together"]["seconds"].integer == 55 * 60);
    assert(h["together"]["sessions"].integer == 3);
    assert(h["together"]["last"].str == t("12:30"));
    assert(h["together"]["since"].str == t("10:10"));

    // A recording gap: B is cut where it stopped, your B is never vouched
    // for, and the second A starts again once it resumed.
    TimeRange[] gappy = [
        TimeRange(t("09:00"), t("10:35")),
        TimeRange(t("11:55"), t("13:00")),
    ];
    JSONValue g = buildHistory(theirs, mine, gappy, gappy, t("12:30"), &cached);
    assert(g["partial"].boolean);
    assert(g["places"][1]["until"].str == t("10:35"));
    assert(g["places"][1]["cut"].boolean);
    assert(g["together"]["seconds"].integer == 45 * 60);
    assert(g["together"]["sessions"].integer == 2);

    // Nothing recorded.
    JSONValue none = buildHistory(null, [], all, all, t("12:30"), &cached);
    assert("since" !in none);
    assert(none["places"].array.length == 0);
    assert(none["together"]["seconds"].integer == 0);
    assert("last" !in none["together"]);
}

// A private instance never matches, even when both of you are in one.
unittest
{
    JSONValue at(string location)
    {
        return JSONValue([ "userId": JSONValue("usr_f"), "location": JSONValue(location) ]);
    }
    string cached(string worldId)
    {
        return null;
    }

    EventRow[] theirs = [ row(t("10:00"), "friend-location", at("private")) ];
    EventRow[] mine = [ row(t("10:00"), "user-location", at("private")) ];
    TimeRange[] all = [ TimeRange(t("09:00"), t("13:00")) ];
    JSONValue h = buildHistory(theirs, mine, all, all, t("11:00"),
        &cached);
    assert(h["together"]["seconds"].integer == 0);
    assert(h["places"].array.length == 0);
}
