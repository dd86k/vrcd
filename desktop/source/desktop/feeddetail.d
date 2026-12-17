/// Feed entry detail: the world and user an event names, and its plain fields.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.feeddetail;

import std.algorithm.sorting : sort;
import std.json;
import std.string : indexOf, startsWith;

/// Content of event `msg` as kept with its feed entry, or empty when it carries none.
string eventContentText(ref const(JSONValue) msg)
{
    if (const(JSONValue)* c = "content" in msg)
        return c.type == JSONType.string ? c.str : c.toString();
    return null;
}

/// Kept content `raw` decoded, or a null value when it is not an object. Some events carry it JSON-encoded
/// inside a string.
JSONValue eventContent(string raw)
{
    if (raw.length == 0)
        return JSONValue.init;
    try
    {
        JSONValue c = parseJSON(raw);
        if (c.type == JSONType.string)
            c = parseJSON(c.str);
        return c.type == JSONType.object ? c : JSONValue.init;
    }
    catch (Exception)
        return JSONValue.init;
}

/// World ID content `c` names, without its instance part, or null.
string eventWorldId(ref const(JSONValue) c)
{
    /// World ID in string `v`, or null.
    static string fromValue(const(JSONValue)* v)
    {
        if (v is null || v.type != JSONType.string)
            return null;
        string s = v.str;
        ptrdiff_t colon = s.indexOf(':');
        if (colon >= 0)
            s = s[0 .. colon];
        return s.length > 5 && s.startsWith("wrld_") ? s : null;
    }

    if (c.type != JSONType.object)
        return null;
    if (string id = fromValue("worldId" in c))
        return id;
    if (const(JSONValue)* w = "world" in c)
        if (w.type == JSONType.object)
            if (string id = fromValue("id" in *w))
                return id;
    if (string id = fromValue("location" in c))
        return id;
    return fromValue("instanceId" in c);
}

/// User ID content `c` names, or null.
string eventUserId(ref const(JSONValue) c)
{
    /// User ID in string `v`, or null.
    static string fromValue(const(JSONValue)* v)
    {
        if (v is null || v.type != JSONType.string)
            return null;
        return v.str.length > 4 && v.str.startsWith("usr_") ? v.str : null;
    }

    if (c.type != JSONType.object)
        return null;
    if (string id = fromValue("userId" in c))
        return id;
    if (const(JSONValue)* u = "user" in c)
        if (u.type == JSONType.object)
            if (string id = fromValue("id" in *u))
                return id;
    return fromValue("senderUserId" in c);
}

/// Plain fields of content `c` as name and value, by name. Nested objects and arrays, nulls and empty strings
/// are left out.
string[2][] eventFields(ref const(JSONValue) c)
{
    string[2][] r;
    if (c.type != JSONType.object)
        return r;
    foreach (string key, ref const(JSONValue) v; c.object)
    {
        string s;
        switch (v.type)
        {
        case JSONType.object, JSONType.array, JSONType.null_:
            continue;
        case JSONType.string:
            s = v.str;
            break;
        default:
            s = v.toString();
        }
        if (s.length > 0)
            r ~= [key, s];
    }
    sort!((a, b) => a[0] < b[0])(r);
    return r;
}

/// VRChat website page of world `worldId`.
string worldPage(string worldId)
{
    return "https://vrchat.com/home/world/" ~ worldId ~ "/info";
}

/// VRChat website page of user `userId`.
string userPage(string userId)
{
    return "https://vrchat.com/home/user/" ~ userId;
}

// Content is decoded once or twice, IDs are found where events put them, and fields come out sorted and plain.
unittest
{
    JSONValue msg = parseJSON(`{"content":{"userId":"usr_a","location":"wrld_b:12~region(eu)"}}`);
    JSONValue c = eventContent(eventContentText(msg));
    assert(eventUserId(c) == "usr_a" && eventWorldId(c) == "wrld_b");

    msg = parseJSON(`{"content":"{\"user\":{\"id\":\"usr_c\"},\"world\":{\"id\":\"wrld_d\"}}"}`);
    c = eventContent(eventContentText(msg));
    assert(eventUserId(c) == "usr_c" && eventWorldId(c) == "wrld_d");

    c = eventContent(`{"location":"private","userId":5,"senderUserId":"usr_e"}`);
    assert(eventWorldId(c) is null && eventUserId(c) == "usr_e");

    c = eventContent(`{"b":"x","a":2,"n":null,"e":"","o":{},"l":[],"t":true}`);
    assert(eventFields(c) == [["a", "2"], ["b", "x"], ["t", "true"]]);

    assert(eventContent("").type == JSONType.null_);
    assert(eventContent("nope").type == JSONType.null_);
    assert(eventContent(`[1]`).type == JSONType.null_);
    JSONValue none = parseJSON(`{}`);
    assert(eventContentText(none) is null);
    assert(eventFields(none).length == 0);
}
