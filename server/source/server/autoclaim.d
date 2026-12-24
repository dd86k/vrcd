/// Auto-claim: open inventory bundles (drops, gifts) as they arrive.
///
/// A claim is VRChat's consume call on a bundle. A bundle whose claim failed
/// is kept in server_state and never claimed automatically again, restart
/// included, so a refusal costs one call and not one per sweep. A front-end
/// can still claim it by hand with `inventory_action`.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module server.autoclaim;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration, dur;

import std.algorithm.sorting : sort;
import std.json;

import ddlogger;

import server.content;
import server.database;
import server.events;
import server.ratelimit;

/// server_state key holding the IDs of bundles whose claim failed.
private enum string FAILED_KEY = "autoclaim_failed";

/// Most claims made in one sweep. The rest wait for the next one.
private enum size_t SWEEP_MAX_CLAIMS = 20;

/// Spacing between two claims of a sweep.
private immutable Duration CLAIM_INTERVAL = dur!"seconds"(1);

/// Bundle ready to be claimed.
struct Bundle
{
    string id;
    string name;
}

/// Worker thread claiming inventory bundles when asked to.
class AutoClaimer
{
    private ContentService content;
    private RateLimitTracker rateLimiter;
    private Database store;
    private Thread thread;
    private Mutex signalMutex;
    private Condition signalCond;
    private bool requested;
    /// Bundle IDs whose claim failed. Worker thread only, after construction.
    private bool[string] failed;

    /// Make a claimer over `content`. `rateLimiter` and `store` may be null.
    this(ContentService content, RateLimitTracker rateLimiter, Database store)
    {
        this.content = content;
        this.rateLimiter = rateLimiter;
        this.store = store;
        this.signalMutex = new Mutex();
        this.signalCond = new Condition(signalMutex);
        if (store)
            failed = parseFailed(store.getState(FAILED_KEY));
    }

    /// Start the worker thread.
    void start()
    {
        thread = new Thread(&loop);
        thread.isDaemon = true;
        thread.start();
    }

    /// Ask for a sweep without waiting on it. Requests made during a sweep
    /// fold into one more.
    void request()
    {
        signalMutex.lock();
        scope(exit) signalMutex.unlock();
        requested = true;
        signalCond.notify();
    }

    /// Run a sweep each time one is requested.
    private void loop()
    {
        while (true)
        {
            signalMutex.lock();
            while (requested == false)
                signalCond.wait();
            requested = false;
            signalMutex.unlock();

            try sweep();
            catch (Exception e)
                logWarning("Auto-claim: sweep failed: %s", e.msg);
        }
    }

    /// List bundles and claim the ones never refused. Stop at the first
    /// failure, since whatever refused that one is likely to refuse the next.
    private void sweep()
    {
        if (rateLimiter && rateLimiter.isBlocked())
        {
            logInfo("Auto-claim: rate limited, sweep skipped");
            return;
        }

        long totalCount;
        JSONValue items = content.listInventory(InventoryFilter("bundle"), totalCount);

        // A partial listing cannot tell a claimed bundle from an unlisted one.
        if (totalCount <= cast(long) items.array.length && pruneFailed(failed, items))
            saveFailed();

        Bundle[] bundles = claimable(items, failed);
        if (bundles.length == 0)
            return;
        if (bundles.length > SWEEP_MAX_CLAIMS)
        {
            logInfo("Auto-claim: %d bundles, claiming %d this sweep",
                bundles.length, SWEEP_MAX_CLAIMS);
            bundles = bundles[0 .. SWEEP_MAX_CLAIMS];
        }

        foreach (size_t i, ref Bundle bundle; bundles)
        {
            if (i > 0)
                Thread.sleep(CLAIM_INTERVAL);

            string error = claimError(
                content.inventoryAction("consume", bundle.id, null));
            if (error.length == 0)
            {
                logInfo("Auto-claim: claimed %s (%s)", bundle.name, bundle.id);
                continue;
            }

            logWarning("Auto-claim: claiming %s (%s) failed, will not retry: %s",
                bundle.name, bundle.id, error);
            failed[bundle.id] = true;
            saveFailed();
            return;
        }
    }

    /// Write the failed set to server_state.
    private void saveFailed()
    {
        if (store is null)
            return;
        string[] ids = failed.keys;
        ids.sort();
        store.setState(FAILED_KEY, JSONValue(ids).toString());
    }
}

/// Whether `event` announces something new in the inventory that may be a
/// bundle. An add without an item type counts, since a missed bundle waits
/// until the next re-seed.
bool isBundleArrival(ref const(VRCEvent) event)
{
    if (event.type != EventType.contentRefresh)
        return false;
    if (event.content.type != JSONType.object)
        return false;
    if (stringField(event.content, "contentType") != "inventory")
        return false;
    if (stringField(event.content, "actionType") != "add")
        return false;
    string itemType = stringField(event.content, "itemType");
    return itemType.length == 0 || itemType == "bundle";
}

/// Consumable bundles in trimmed inventory `items` not in `failed`.
Bundle[] claimable(ref const(JSONValue) items, const(bool[string]) failed)
{
    Bundle[] bundles;
    if (items.type != JSONType.array)
        return bundles;
    foreach (ref const(JSONValue) item; items.array)
    {
        if (item.type != JSONType.object)
            continue;
        if (stringField(item, "itemType") != "bundle")
            continue;
        if (hasFlag(item, "consumable") == false)
            continue;
        string id = stringField(item, "id");
        if (id.length == 0 || id in failed)
            continue;
        bundles ~= Bundle(id, stringField(item, "name"));
    }
    return bundles;
}

/// Why a consume call did not claim, or null when it did. A 200 carrying
/// errors counts as a failure.
string claimError(ActionResult result)
{
    if (result.success == false)
        return result.error.length ? result.error : "unknown error";
    if (result.data.type == JSONType.object)
        if (const(JSONValue)* v = "errors" in result.data)
            if (v.type == JSONType.array && v.array.length > 0)
                return "VRChat reported " ~ v.toString();
    return null;
}

/// Failed set stored as `text`, a JSON array of IDs. Empty when unreadable.
bool[string] parseFailed(string text)
{
    bool[string] set;
    if (text.length == 0)
        return set;
    try
    {
        JSONValue j = parseJSON(text);
        if (j.type != JSONType.array)
            return set;
        foreach (ref const(JSONValue) v; j.array)
            if (v.type == JSONType.string)
                set[v.str] = true;
    }
    catch (Exception e)
        logWarning("Auto-claim: unreadable %s, ignored: %s", FAILED_KEY, e.msg);
    return set;
}

/// Drop IDs from `failed` that `items` no longer lists. True if any went.
bool pruneFailed(ref bool[string] failed, ref const(JSONValue) items)
{
    if (failed.length == 0 || items.type != JSONType.array)
        return false;
    bool[string] listed;
    foreach (ref const(JSONValue) item; items.array)
        if (item.type == JSONType.object)
            listed[stringField(item, "id")] = true;

    string[] gone;
    foreach (string id; failed.byKey)
        if ((id in listed) is null)
            gone ~= id;
    foreach (string id; gone)
        failed.remove(id);
    return gone.length > 0;
}

/// String field `key` of object `j`, or null.
private string stringField(ref const(JSONValue) j, string key)
{
    if (const(JSONValue)* v = key in j)
        if (v.type == JSONType.string)
            return v.str;
    return null;
}

/// Whether `item` carries `flag` in its flags.
private bool hasFlag(ref const(JSONValue) item, string flag)
{
    if (const(JSONValue)* v = "flags" in item)
        if (v.type == JSONType.array)
            foreach (ref const(JSONValue) f; v.array)
                if (f.type == JSONType.string && f.str == flag)
                    return true;
    return false;
}

unittest
{
    JSONValue items = parseJSON(`[
        {"id":"inv_a","name":"A","itemType":"bundle","flags":["consumable"]},
        {"id":"inv_b","name":"B","itemType":"bundle","flags":["consumable"]},
        {"id":"inv_c","name":"C","itemType":"bundle","flags":[]},
        {"id":"inv_d","name":"D","itemType":"prop","flags":["consumable"]},
        {"name":"E","itemType":"bundle","flags":["consumable"]},
        "garbage"
    ]`);
    bool[string] failed = ["inv_b": true];
    Bundle[] bundles = claimable(items, failed);
    assert(bundles.length == 1);
    assert(bundles[0].id == "inv_a");
    assert(bundles[0].name == "A");

    JSONValue notArray = parseJSON(`{}`);
    assert(claimable(notArray, failed).length == 0);
}

unittest
{
    assert(claimError(ActionResult(true)) is null);
    assert(claimError(ActionResult(false, "HTTP 400")) == "HTTP 400");
    assert(claimError(ActionResult(false)) == "unknown error");

    ActionResult ok = ActionResult(true, null,
        parseJSON(`{"errors":[],"inventoryItems":[],"inventoryItemsCreated":1}`));
    assert(claimError(ok) is null);
    ActionResult partial = ActionResult(true, null,
        parseJSON(`{"errors":["nope"],"inventoryItems":[],"inventoryItemsCreated":0}`));
    assert(claimError(partial).length > 0);
}

unittest
{
    bool[string] failed = parseFailed(`["inv_a","inv_b",3]`);
    assert(failed.length == 2);
    assert(parseFailed("").length == 0);
    assert(parseFailed("not json").length == 0);
    assert(parseFailed(`{"inv_a":1}`).length == 0);

    JSONValue items = parseJSON(`[{"id":"inv_a"}]`);
    assert(pruneFailed(failed, items));
    assert(failed.length == 1);
    assert("inv_a" in failed);
    assert(pruneFailed(failed, items) == false);
}

unittest
{
    VRCEvent event;
    event.type = EventType.contentRefresh;
    event.content = parseJSON(`{"contentType":"inventory","actionType":"add","itemType":"bundle"}`);
    assert(isBundleArrival(event));
    event.content = parseJSON(`{"contentType":"inventory","actionType":"add"}`);
    assert(isBundleArrival(event));
    event.content = parseJSON(`{"contentType":"inventory","actionType":"add","itemType":"prop"}`);
    assert(isBundleArrival(event) == false);
    event.content = parseJSON(`{"contentType":"inventory","actionType":"delete","itemType":"bundle"}`);
    assert(isBundleArrival(event) == false);
    event.content = parseJSON(`{"contentType":"gallery","actionType":"add"}`);
    assert(isBundleArrival(event) == false);
    event.content = JSONValue("not an object");
    assert(isBundleArrival(event) == false);
    event.type = EventType.userUpdate;
    event.content = parseJSON(`{"contentType":"inventory","actionType":"add"}`);
    assert(isBundleArrival(event) == false);
}
