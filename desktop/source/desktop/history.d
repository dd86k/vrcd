/// One person's history as vrcd-server reads it out of its event log (`user_history`), and how it is put in
/// words. Shapes follow `server.history`.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.history;

import std.format : format;
import std.json;

import desktop.groups : unixTime;
import desktop.profiles : CacheOf, LookupOf;

/// How long a fetched history is drawn before it is asked for again. It moves with every friend event and costs
/// vrcd-server no VRChat call, so this only spares the pane a query per roster change.
enum long HISTORY_TTL = 10;

/// One instance somebody was in, UNIX times.
struct HistoryPlace
{
    long at;          /// when they got there
    long until;       /// when they left or recording stopped, 0 while they are still there
    bool cut;         /// recording stopped before they left, so `until` is a lower bound
    string location;  /// full instance location
    string worldId;   /// wrld_...
    string worldName; /// or empty when nothing named it
}

/// What the event log says about one person. Times are UNIX, 0 when absent.
struct UserHistory
{
    long since;        /// first event on record, 0 when nothing is
    long lastOnline;
    long lastOffline;
    bool partial;      /// some of it was cut by a gap in recording
    HistoryPlace[] places; /// newest first
    bool together;     /// the time-together block is there (never for yourself)
    long togetherSeconds;
    long togetherSessions;
    long togetherLast;  /// last time you were in the same instance, or 0
    long togetherSince; /// first move of yours on record, or 0
}

/// Cache of fetched histories, by user ID.
alias HistoryCache = CacheOf!(UserHistory, HISTORY_TTL);

/// ditto
alias HistoryLookup = LookupOf!UserHistory;

/// UNIX time of string field `name` of `j`, or 0.
private long timeOf(ref const(JSONValue) j, string name)
{
    if (const(JSONValue)* v = name in j)
        return v.type == JSONType.string ? unixTime(v.str) : 0;
    return 0;
}

/// String field `name` of `j`, or empty.
private string textOf(ref const(JSONValue) j, string name)
{
    if (const(JSONValue)* v = name in j)
        return v.type == JSONType.string ? v.str : null;
    return null;
}

/// Integer field `name` of `j`, or 0.
private long numberOf(ref const(JSONValue) j, string name)
{
    if (const(JSONValue)* v = name in j)
        return v.type == JSONType.integer ? v.integer : v.type == JSONType.uinteger ? cast(long) v.uinteger : 0;
    return 0;
}

/// Parse a `user_history.history` object. Anything that is not an object reads as nothing recorded.
UserHistory parseUserHistory(ref const(JSONValue) j)
{
    UserHistory h;
    if (j.type != JSONType.object)
        return h;
    h.since = timeOf(j, "since");
    h.lastOnline = timeOf(j, "lastOnline");
    h.lastOffline = timeOf(j, "lastOffline");
    if (const(JSONValue)* v = "partial" in j)
        h.partial = v.type == JSONType.true_;
    if (const(JSONValue)* list = "places" in j)
        if (list.type == JSONType.array)
            foreach (ref const(JSONValue) p; list.array)
            {
                if (p.type != JSONType.object)
                    continue;
                HistoryPlace place;
                place.at = timeOf(p, "at");
                if (place.at == 0)
                    continue;
                place.until = timeOf(p, "until");
                place.location = textOf(p, "location");
                place.worldId = textOf(p, "worldId");
                place.worldName = textOf(p, "worldName");
                if (const(JSONValue)* c = "cut" in p)
                    place.cut = c.type == JSONType.true_;
                h.places ~= place;
            }
    if (const(JSONValue)* t = "together" in j)
        if (t.type == JSONType.object)
        {
            h.together = true;
            h.togetherSeconds = numberOf(*t, "seconds");
            h.togetherSessions = numberOf(*t, "sessions");
            h.togetherLast = timeOf(*t, "last");
            h.togetherSince = timeOf(*t, "since");
        }
    return h;
}

/// `seconds` in words: "under a minute", "40m", "2h 5m" or "3d 4h".
string durationText(long seconds)
{
    if (seconds < 60)
        return "under a minute";
    long minutes = seconds / 60;
    if (minutes < 60)
        return format("%dm", minutes);
    long hours = minutes / 60;
    if (hours < 24)
        return format("%dh %dm", hours, minutes % 60);
    return format("%dd %dh", hours / 24, hours % 24);
}

/// How long `p` lasted as of UNIX time `now`: "now, for 1h 2m" while they are there, "at least 40m" when
/// recording stopped first, or "not recorded" when that left under a minute.
string stayText(ref const(HistoryPlace) p, long now)
{
    if (p.until == 0)
        return "now, for " ~ durationText(now > p.at ? now - p.at : 0);
    long seconds = p.until > p.at ? p.until - p.at : 0;
    if (p.cut == false)
        return durationText(seconds);
    return seconds < 60 ? "not recorded" : "at least " ~ durationText(seconds);
}

/// "N visits", singular for one.
string visitsText(long sessions)
{
    return format(sessions == 1 ? "%d visit" : "%d visits", sessions);
}

unittest
{
    JSONValue j = parseJSON(`{
        "since": "2026-08-01T10:00:00.000Z",
        "lastOnline": "2026-08-02T12:00:00.000Z", "lastOffline": "2026-08-02T09:00:00.000Z",
        "partial": true,
        "places": [
            {"at": "2026-08-02T12:00:00.000Z", "location": "wrld_a:1", "worldId": "wrld_a", "worldName": "A"},
            {"at": "2026-08-02T10:00:00.000Z", "until": "2026-08-02T10:40:00.000Z", "cut": true,
             "location": "wrld_b:2", "worldId": "wrld_b"},
            {"at": "nonsense"},
            "nonsense"
        ],
        "together": {"seconds": 3300, "sessions": 3, "last": "2026-08-02T12:30:00.000Z"}
    }`);
    UserHistory h = parseUserHistory(j);
    assert(h.since == 1_785_578_400);
    assert(h.lastOnline > h.lastOffline);
    assert(h.partial);
    // A place with no time to place it at is not a place.
    assert(h.places.length == 2);
    assert(h.places[0].worldName == "A");
    assert(h.places[0].until == 0);
    assert(h.places[1].cut);
    assert(h.places[1].worldName.length == 0);
    assert(h.together);
    assert(h.togetherSeconds == 3300);
    assert(h.togetherSessions == 3);
    assert(h.togetherSince == 0);

    // Yourself: no together block. Not an object: nothing recorded.
    JSONValue self = parseJSON(`{"partial":false,"places":[]}`);
    assert(parseUserHistory(self).together == false);
    JSONValue bad = JSONValue("nonsense");
    assert(parseUserHistory(bad) == UserHistory.init);
}

unittest
{
    assert(durationText(59) == "under a minute");
    assert(durationText(40 * 60) == "40m");
    assert(durationText(2 * 3600 + 5 * 60) == "2h 5m");
    assert(durationText(3 * 86_400 + 4 * 3600) == "3d 4h");

    HistoryPlace here = HistoryPlace(1000);
    assert(stayText(here, 1000 + 3720) == "now, for 1h 2m");
    HistoryPlace left = HistoryPlace(1000, 1000 + 2400);
    assert(stayText(left, 0) == "40m");
    HistoryPlace cut = HistoryPlace(1000, 1000 + 2400, true);
    assert(stayText(cut, 0) == "at least 40m");
    HistoryPlace blank = HistoryPlace(1000, 1000, true);
    assert(stayText(blank, 0) == "not recorded");

    assert(visitsText(1) == "1 visit");
    assert(visitsText(3) == "3 visits");
}
