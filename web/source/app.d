/// vrcd web front-end.
///
/// Serves the online roster and the event feed over HTTP, reading state from
/// vrcd-server over the JSON-L API.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module app;

import core.thread : Thread;
import core.time : dur;
import std.algorithm.searching : canFind;
import std.conv : ConvException, to;
import std.getopt;
import std.json;
import std.stdio;
import std.string : lastIndexOf, strip, toStringz;

import ddhttpd;
import ddlogger;

import web.assets;
import web.auth;
import web.connection;
import web.hub;
import web.images;
import web.profiles;
import web.state;

import vrcd.badgeurl : isBadgeImageURL;
import vrcd.debugging;
import vrcd.promotions : PromotionRule, RULES_MAX, parseRule;

/// Web front-end version.
immutable string VERSION = import("VERSION");

/// Largest request body accepted, which in practice means the largest upload:
/// VRChat's 10 MB picture, plus base64 expansion and the JSON around it.
private enum size_t UPLOAD_MAX_BYTES = 16 * 1024 * 1024;

int main(string[] args)
{
    version (Posix)
    {
        // Phobos and ddhttpd both set MSG_NOSIGNAL on Linux, so this is
        // insurance rather than a fix: a browser hanging up mid-response is
        // ordinary, and it must never be able to take the front-end down on
        // a platform where a send goes out without that flag.
        import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;
        signal(SIGPIPE, SIG_IGN);
    }

    string listenAddr = "127.0.0.1";
    ushort listenPort = 8080;
    string serverHost = "127.0.0.1";
    ushort serverPort = 9700;
    string secret;
    string webSecret;
    string webRoot;
    string imageCache;
    bool noImageCache;
    bool verbose;
    bool showVersion;
    // Env var first so the flag can still win: a shell that exports this for a
    // working session should not be arguing with the command in front of it.
    bool debugTools = envFlag("VRCD_WEB_DEBUG");

    GetoptResult opts = void;
    try opts = getopt(args,
        std.getopt.config.caseSensitive,
        "listen|l",  "Address to serve HTTP on (default: 127.0.0.1:8080)",
            (string _, string value) {
                parseHostPort(value, listenAddr, listenPort);
            },
        "server|s",  "vrcd-server address as host:port (default: 127.0.0.1:9700)",
            (string _, string value) {
                parseHostPort(value, serverHost, serverPort);
            },
        "secret",    "Shared secret for vrcd-server auth", &secret,
        "web-secret", "Shared secret browsers must present to sign in", &webSecret,
        "web-root",  "Directory holding the front-end files (default: public/ beside the binary)", &webRoot,
        "image-cache", "vrcd-server's image cache directory, when it shares this host", &imageCache,
        "no-image-cache", "Never read vrcd-server's image cache, even on one host", &noImageCache,
        "verbose|v", "Enable verbose logging", &verbose,
        "debug",     "Enable the debugging tools, including fake notifications " ~
                     "(also VRCD_WEB_DEBUG=1)", &debugTools,
        "version",   "Show version and exit", &showVersion,
    );
    catch (Exception ex)
    {
        stderr.writeln("error: ", ex.msg);
        return 1;
    }

    if (opts.helpWanted)
    {
        defaultGetoptPrinter("vrcd web front-end", opts.options);
        return 0;
    }

    if (showVersion)
    {
        writeln(strip(VERSION));
        return 0;
    }

    ConsoleAppender appender = new ConsoleAppender();
    appender.setLogLevel(verbose ? LogLevel.trace : LogLevel.info);
    logAddAppender(appender);

    // Resolved before anything else starts: the front-end is on disk, so a
    // missing document root is a startup error rather than a broken page.
    webRoot = findWebRoot(webRoot);
    if (webRoot is null)
        return 1;

    AssetStore assets = new AssetStore(webRoot);
    logInfo("Serving front-end from %s", webRoot);

    SessionStore sessions = new SessionStore(webSecret);
    if (sessions.disabled)
        logWarn("No --web-secret set: every route is open to anyone who can " ~
            "reach %s:%u", listenAddr, listenPort);

    ServerLink link = new ServerLink(serverHost, serverPort, secret);

    // Said out loud, because it puts a route and a panel on the page that are
    // not there in a normal run, and an environment variable is easy to forget
    // you exported.
    if (debugTools)
    {
        link.setDebugFakes(true);
        logWarn("Debugging tools are on: the TOOLS tab can put fake " ~
            "notifications in the inbox");
    }

    // A shortcut for images vrcd-server has already downloaded, when it is on
    // this host. Everything still works without it, only slower: a miss goes
    // down the link the same as before.
    if (noImageCache == false)
        link.setImageCacheDir(findServerImageCache(imageCache));

    Hub hub = new Hub();

    // Every state change on the link becomes one broadcast. Publish once up
    // front so a browser connecting before the link is up still gets a
    // snapshot (showing the disconnected state) rather than a blank page.
    link.setChangeCallback(() { hub.publishState(buildStateJSON(link)); });
    link.setFeedCallback((FeedEntry[] entries, bool reset) {
        string[] encoded;
        encoded.reserve(entries.length);
        foreach (ref FeedEntry entry; entries)
            encoded ~= encodeFeedEntry(entry);
        hub.publishFeed(encoded, reset);
    });
    hub.publishState(buildStateJSON(link));
    link.start();

    /// True when the request carries a live session. Replies for itself when
    /// it does not, so handlers can simply return after a false.
    bool authorized(ref HTTPRequest req, bool isApi)
    {
        string token = sessionFromCookies(req.header("Cookie"));
        if (sessions.validSession(token))
        {
            // The session slides with use, and the cookie has to slide with
            // it. Otherwise a page open past the original term keeps its
            // WebSocket -- authorized once at the upgrade -- while every
            // request beside it starts arriving cookie-less and 401s.
            if (sessions.renew(token))
                req.addHeader("Set-Cookie", toStringz(sessionCookie(token)));
            return true;
        }

        if (isApi)
            req.replyJSON(401, `{"error":"not signed in"}`);
        else
            req.redirect(303, "/login");
        return false;
    }

    /// Reply with a file from the web root, or 404 when it is not there.
    void serveAsset(ref HTTPRequest req, string name)
    {
        Asset asset = assets.get(name);
        if (asset.found == false)
        {
            req.reply(HTTPStatus.notFound,
                HTTPReply.copyBuffer(HTTPMsg.notFound), ContentType.text_plain.ptr);
            return;
        }

        // The store re-reads a file as soon as its mtime moves, so let the
        // browser revalidate rather than sit on an edited stylesheet.
        req.addHeader("Cache-Control", "no-cache");
        req.reply(HTTPStatus.ok, HTTPReply.copyBuffer(asset.content), asset.contentType);
    }

    HTTPServer http = new HTTPServer()
        // Uploads are the only large bodies here. VRChat caps a picture at
        // 10 MB, base64 adds a third, and the JSON around it is noise; past
        // that a body is either a mistake or someone filling our memory.
        .maxUploadSize(UPLOAD_MAX_BYTES)
        .get(`/`, (ref HTTPRequest req)
        {
            if (authorized(req, false) == false)
                return REQUEST_OK;

            serveAsset(req, "index.html");
            return REQUEST_OK;
        })
        .get(`/login`, (ref HTTPRequest req)
        {
            serveAsset(req, "login.html");
            return REQUEST_OK;
        })
        // Left open: the stylesheets and scripts carry no state, and the login
        // page needs its own before there is a session to check.
        .get(`/static/:name`, (ref HTTPRequest req)
        {
            string *name = "name" in req.params;
            if (name is null)
            {
                req.reply(HTTPStatus.notFound,
                    HTTPReply.copyBuffer(HTTPMsg.notFound), ContentType.text_plain.ptr);
                return REQUEST_OK;
            }

            serveAsset(req, *name);
            return REQUEST_OK;
        })
        // Both live at the root rather than under /static/ because their paths
        // are load-bearing: a worker's scope is the directory it was served
        // from, so /static/sw.js could only ever control /static/, and the
        // manifest is fetched without cookies, which puts it outside a session
        // check either way. Same open reasoning as /static/: neither carries
        // state, and the install prompt has to work before signing in.
        .get(`/sw.js`, (ref HTTPRequest req)
        {
            serveAsset(req, "sw.js");
            return REQUEST_OK;
        })
        .get(`/manifest.webmanifest`, (ref HTTPRequest req)
        {
            serveAsset(req, "manifest.webmanifest");
            return REQUEST_OK;
        })
        .post(`/login`, (ref HTTPRequest req)
        {
            string token = sessions.login(formField(cast(const(char)[])req.payload, "secret"));
            if (token.length == 0)
            {
                logWarn("Rejected sign-in attempt");
                req.redirect(303, "/login?bad");
                return REQUEST_OK;
            }

            req.addHeader("Set-Cookie", toStringz(sessionCookie(token)));
            req.redirect(303, "/");
            return REQUEST_OK;
        })
        .get(`/api/state`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            req.replyJSON(HTTPStatus.ok, buildStateJSON(link));
            return REQUEST_OK;
        })
        .get(`/api/wsticket`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            req.replyJSON(HTTPStatus.ok, `{"ticket":"` ~ sessions.issueTicket() ~ `"}`);
            return REQUEST_OK;
        })
        .post(`/api/join`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string location = joinLocation(req.payload);
            if (location.length == 0)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"missing location"}`);
                return REQUEST_OK;
            }

            // Fire and forget: the outcome arrives as a join_instance_result
            // and reaches the page through the next broadcast.
            link.requestJoin(location);
            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/notification`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            NotifyRequest notify;
            if (notificationAction(req.payload, notify) == false)
            {
                req.replyJSON(HTTPStatus.badRequest,
                    `{"error":"missing notification_id or action"}`);
                return REQUEST_OK;
            }

            // Fire and forget, like /api/join: the outcome arrives as a
            // notification_action_result and reaches the page in the next
            // broadcast, which also drops the row.
            link.requestNotificationAction(notify.id, notify.action,
                notify.apiVersion, notify.responseType, notify.responseData,
                notify.userId, notify.emojiId, notify.emojiVersion, notify.itemId);
            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/status`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            StatusRequest status;
            if (statusRequest(req.payload, status) == false)
            {
                req.replyJSON(HTTPStatus.badRequest,
                    `{"error":"bad status or nothing to change"}`);
                return REQUEST_OK;
            }

            // Fire and forget, like /api/join: waiting for the answer here
            // would hold ddhttpd's poll thread, and the answer reaches every
            // browser anyway, as a set_status_result and a fresh self.
            link.requestStatus(status.status, status.description,
                status.hasDescription);
            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/profile`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            ProfileRequest profile;
            if (profileRequest(req.payload, profile) == false)
            {
                req.replyJSON(HTTPStatus.badRequest,
                    `{"error":"nothing to change"}`);
                return REQUEST_OK;
            }

            // Fire and forget, like /api/status: the outcome arrives as a
            // set_profile_result and reaches every browser in the next
            // snapshot, together with a fresh self.
            link.requestProfile(profile.fields, profile.bio, profile.pronouns,
                profile.links, profile.languages);
            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/note`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string userId, note;
            if (noteRequest(req.payload, userId, note) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad note"}`);
                return REQUEST_OK;
            }

            // Fire and forget, like /api/profile: the outcome reaches every
            // browser in the next snapshot, with the note change beside it.
            link.requestNote(userId, note);
            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .get(`/api/content/:section`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string *section = "section" in req.params;
            if (section is null || contentSectionIndex(*section) < 0)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"unknown section"}`);
                return REQUEST_OK;
            }

            // A first look starts the fetch and comes back with `loading`, so
            // the page has something to draw while vrcd-server asks VRChat.
            // `refresh=1` is the section's reload button, `more=1` its next
            // page.
            if (req.param("more") == "1")
                link.requestMoreContent(*section);
            else
                link.requestContent(*section, req.param("refresh") == "1");

            req.replyJSON(HTTPStatus.ok, buildContentJSON(link, *section));
            return REQUEST_OK;
        })
        .post(`/api/content`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string action, id, slot;
            if (contentAction(req.payload, action, id, slot) == false)
            {
                req.replyJSON(HTTPStatus.badRequest,
                    `{"error":"bad content action"}`);
                return REQUEST_OK;
            }

            // Fire and forget, like /api/join: the outcome arrives as the
            // matching result message, which also re-lists what it changed.
            if (action == "equip" || action == "unequip" || action == "consume")
                link.requestInventoryAction(action, id, slot);
            else
                link.requestContentAction(action, id);

            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/moderation`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string action, userId;
            if (moderationAction(req.payload, action, userId) == false)
            {
                req.replyJSON(HTTPStatus.badRequest,
                    `{"error":"bad moderation action"}`);
                return REQUEST_OK;
            }

            // Fire and forget, like /api/join: a moderation reaches every
            // browser as a fresh mute and block list, and an unfriend as a
            // fresh roster.
            if (action == "refresh")
                link.requestModerations(true);
            else
                link.requestModeration(action, userId);

            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/group`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string action, groupId, value;
            if (groupAction(req.payload, action, groupId, value) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad group action"}`);
                return REQUEST_OK;
            }

            // Fire and forget: the outcome and the moved list reach every
            // browser in the next snapshot.
            if (action == "refresh")
                link.requestGroups(true);
            else
                link.requestGroupAction(action, groupId, value);

            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/groupadmin`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            GroupAdminRequest admin;
            if (groupAdminAction(req.payload, admin) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad group admin action"}`);
                return REQUEST_OK;
            }

            // Fire and forget, on the same terms as /api/group.
            link.requestGroupAdmin(admin.action, admin.groupId, admin.userId, admin.roleId);
            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/groupadmin/page`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            // A POST only because the router takes no query string.
            GroupAdminRequest page;
            if (groupAdminPage(req.payload, page) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad group admin page"}`);
                return REQUEST_OK;
            }

            if (page.fresh)
                link.forgetGroupAdmin(page.groupId, page.list, page.offset, page.query);
            // Same terms as /api/group: 202 while it comes down the link.
            ProfileLookup found = link.groupAdmin(page.groupId, page.list, page.offset, page.query);
            final switch (found.state) with (ProfileState)
            {
            case ready:
                req.addHeader("Cache-Control", "no-store");
                req.replyJSON(HTTPStatus.ok, found.json);
                break;
            case pending:
                req.replyJSON(202, `{"pending":true}`);
                break;
            case failed:
                req.replyJSON(502,
                    JSONValue([ "error": JSONValue(found.error) ]).toString());
                break;
            }
            return REQUEST_OK;
        })
        .post(`/api/promotions`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            PromotionRule[] rules;
            string error = promotionRules(req.payload, rules);
            if (error)
            {
                req.replyJSON(HTTPStatus.badRequest,
                    JSONValue([ "error": JSONValue(error) ]).toString());
                return REQUEST_OK;
            }

            // Fire and forget: the saved set reaches every browser in the
            // next snapshot, and a refusal as its error.
            link.requestSetPromotions(rules);
            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .post(`/api/upload`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string tag, data, note;
            if (uploadRequest(req.payload, tag, data, note) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad upload"}`);
                return REQUEST_OK;
            }

            // The picture itself is only checked by vrcd-server, which is the
            // side that knows VRChat's rules (PNG, dimensions, square for
            // stickers and emoji) and has to answer for them anyway.
            link.requestUpload(tag, data, note);
            req.replyJSON(HTTPStatus.ok, `{"requested":true}`);
            return REQUEST_OK;
        })
        .get(`/api/user/:user_id`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string *userId = "user_id" in req.params;
            if (userId is null || isUserId(*userId) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad user id"}`);
                return REQUEST_OK;
            }

            // Not in the snapshot: a bio, links and a badge list per friend
            // would be fanned out to every browser on every friend movement,
            // and this is a page somebody opens one person at a time.
            ProfileLookup found = link.profile(*userId);
            final switch (found.state) with (ProfileState)
            {
            case ready:
                // No caching: a bio or a status changes with no event to say
                // so, and the two caches behind this already decide how often
                // VRChat is actually asked.
                req.addHeader("Cache-Control", "no-store");
                req.replyJSON(HTTPStatus.ok, found.json);
                break;

            case pending:
                // 202, like an image: it is on its way down the link, and the
                // page comes back for it rather than this handler blocking,
                // which in ddhttpd would stall every other request on the same
                // poll thread.
                req.replyJSON(202, `{"pending":true}`);
                break;

            case failed:
                req.replyJSON(502,
                    JSONValue([ "error": JSONValue(found.error) ]).toString());
                break;
            }
            return REQUEST_OK;
        })
        .get(`/api/group/:group_id`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string *groupId = "group_id" in req.params;
            if (groupId is null || isGroupId(*groupId) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad group id"}`);
                return REQUEST_OK;
            }

            // Same terms as /api/user: 202 while it comes down the link.
            ProfileLookup found = link.group(*groupId);
            final switch (found.state) with (ProfileState)
            {
            case ready:
                req.addHeader("Cache-Control", "no-store");
                req.replyJSON(HTTPStatus.ok, found.json);
                break;
            case pending:
                req.replyJSON(202, `{"pending":true}`);
                break;
            case failed:
                req.replyJSON(502,
                    JSONValue([ "error": JSONValue(found.error) ]).toString());
                break;
            }
            return REQUEST_OK;
        })
        .get(`/api/world/:world_id`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string *worldId = "world_id" in req.params;
            if (worldId is null || isWorldId(*worldId) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad world id"}`);
                return REQUEST_OK;
            }

            // Same terms as /api/group: 202 while it comes down the link.
            ProfileLookup found = link.world(*worldId);
            final switch (found.state) with (ProfileState)
            {
            case ready:
                req.addHeader("Cache-Control", "no-store");
                req.replyJSON(HTTPStatus.ok, found.json);
                break;
            case pending:
                req.replyJSON(202, `{"pending":true}`);
                break;
            case failed:
                req.replyJSON(502,
                    JSONValue([ "error": JSONValue(found.error) ]).toString());
                break;
            }
            return REQUEST_OK;
        })
        .get(`/api/announcement/:group_id`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string *groupId = "group_id" in req.params;
            if (groupId is null || isGroupId(*groupId) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad group id"}`);
                return REQUEST_OK;
            }

            // Same terms as /api/group, and `{}` when the group has none.
            ProfileLookup found = link.announcement(*groupId);
            final switch (found.state) with (ProfileState)
            {
            case ready:
                req.addHeader("Cache-Control", "no-store");
                req.replyJSON(HTTPStatus.ok, found.json);
                break;
            case pending:
                req.replyJSON(202, `{"pending":true}`);
                break;
            case failed:
                req.replyJSON(502,
                    JSONValue([ "error": JSONValue(found.error) ]).toString());
                break;
            }
            return REQUEST_OK;
        })
        .post(`/api/debug`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            // Registered either way, and refused here rather than left out of
            // the router: a page that somehow asks in a normal build should be
            // told no, not handed the 404 that a typo in a path also gets.
            if (debugTools == false)
            {
                req.replyJSON(403, `{"error":"debugging tools are off"}`);
                return REQUEST_OK;
            }

            string action;
            if (debugAction(req.payload, action) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad debug action"}`);
                return REQUEST_OK;
            }

            // Not fire and forget, unlike the actions that travel down the
            // link: this one is answered entirely on this side, so there is
            // nothing to wait for and the broadcast has already gone out.
            if (action == "clear")
                link.clearFakeNotifications();
            else if (link.addFakeNotification(action) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"unknown fake"}`);
                return REQUEST_OK;
            }

            req.replyJSON(HTTPStatus.ok, `{"ok":true}`);
            return REQUEST_OK;
        })
        .get(`/api/badge`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            // A URL rather than an ID: badge art is the one picture in a
            // profile that is not a VRChat file, so there is no file to name.
            // It is checked here as well as on the other side, because this is
            // the side that decides whether to put it on the link at all.
            string url = req.param("url");
            if (isBadgeImageURL(url) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad badge url"}`);
                return REQUEST_OK;
            }

            ImageLookup found = link.badgeImage(url);
            final switch (found.state) with (ImageState)
            {
            case ready:
                // A badge URL names one picture forever, the same way a file
                // and version do.
                req.addHeader("Cache-Control", "private, max-age=86400, immutable");
                req.reply(HTTPStatus.ok, HTTPReply.copyBuffer(found.data),
                    toStringz(found.mimeType));
                break;

            case pending:
                req.replyJSON(202, `{"pending":true}`);
                break;

            case failed:
                req.replyJSON(502,
                    JSONValue([ "error": JSONValue(found.error) ]).toString());
                break;
            }
            return REQUEST_OK;
        })
        .get(`/api/image/:file_id`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            string *fileId = "file_id" in req.params;
            if (fileId is null || isFileId(*fileId) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad file id"}`);
                return REQUEST_OK;
            }

            long fileVersion = imageNumber(req.param("v"), 1);
            int size = cast(int)imageNumber(req.param("size"), 0);
            if (fileVersion < 1 || isThumbnailSize(size) == false)
            {
                req.replyJSON(HTTPStatus.badRequest,
                    `{"error":"bad version or size"}`);
                return REQUEST_OK;
            }

            ImageLookup found = link.image(*fileId, fileVersion, size);
            final switch (found.state) with (ImageState)
            {
            case ready:
                // Content at a given file, version and size never changes, so
                // the browser can keep it for as long as it likes.
                req.addHeader("Cache-Control", "private, max-age=86400, immutable");
                req.reply(HTTPStatus.ok, HTTPReply.copyBuffer(found.data),
                    toStringz(found.mimeType));
                break;

            case pending:
                // 202: it is on its way down the link. The page comes back for
                // it rather than this handler blocking, which in ddhttpd would
                // stall every other request on the same poll thread.
                req.replyJSON(202, `{"pending":true}`);
                break;

            case failed:
                req.replyJSON(502,
                    JSONValue([ "error": JSONValue(found.error) ]).toString());
                break;
            }
            return REQUEST_OK;
        })
        .post(`/api/auth`, (ref HTTPRequest req)
        {
            if (authorized(req, true) == false)
                return REQUEST_OK;

            AuthAnswer answer;
            if (parseAuthAnswer(req.payload, answer) == false)
            {
                req.replyJSON(HTTPStatus.badRequest, `{"error":"bad sign-in answer"}`);
                return REQUEST_OK;
            }

            // Not fire and forget, unlike the two above: there is no result
            // message for a sign-in, so whether the answer reached the link is
            // the only thing the page can be told.
            bool sent;
            switch (answer.action)
            {
            case "credentials": sent = link.submitCredentials(answer.username, answer.password); break;
            case "two_factor":  sent = link.submitTwoFactor(answer.code); break;
            default:            sent = link.cancelAuth(); break; // "cancel"; nothing else parses.
            }

            if (sent == false)
            {
                // 503, spelled as a number: ddhttpd's HTTPStatus stops at 413.
                req.replyJSON(503, `{"error":"not connected to vrcd-server"}`);
                return REQUEST_OK;
            }

            req.replyJSON(HTTPStatus.ok, `{"sent":true}`);
            return REQUEST_OK;
        })
        .websocket(`/ws/:ticket`, (WebSocketConnection conn)
        {
            // The cookie cannot be read after ddhttpd has upgraded the
            // connection, so the page trades it for a single-use ticket first.
            string *ticket = "ticket" in conn.params;
            if (ticket is null || sessions.redeemTicket(*ticket) == false)
            {
                logWarn("Rejected WebSocket with a bad ticket");
                conn.close(1008, "unauthorized");
                return;
            }

            hub.serve(conn);
        })
    ;

    try http.start(listenAddr, listenPort);
    catch (Exception ex)
    {
        logError("Could not serve on %s:%u: %s", listenAddr, listenPort, ex.msg);
        return 1;
    }

    logInfo("Listening on http://%s:%u", listenAddr, listenPort);

    // MHD serves from its own polling thread, so park the main thread.
    while (true)
        Thread.sleep(dur!"hours"(1));
}

/// Pull the location out of a /api/join request body. Returns null when the
/// body is not an object with a non-empty "location" string.
private string joinLocation(ubyte[] payload)
{
    if (payload.length == 0)
        return null;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed join request: %s", ex.msg);
        return null;
    }

    if (body_.type != JSONType.object)
        return null;
    if (const(JSONValue) *v = "location" in body_)
        if (v.type == JSONType.string)
            return v.str;
    return null;
}

/// One answer to a notification, as the page sends it.
private struct NotifyRequest
{
    string id;
    string action;       /// "accept", "hide", "respond", or "boop".
    int apiVersion = 1;  /// Which notification system it belongs to.
    string responseType; /// Which button was pressed ("respond" only).
    string responseData; /// That button's opaque payload.
    string userId;       /// Who to boop back ("boop" only).
    string emojiId;      /// What to boop with; empty is a plain boop.
    long emojiVersion;
    string itemId;       /// Inventory emoji to boop with, over `emojiId`.
}

/// Pull a notification answer out of a /api/notification request body.
/// Returns false when the ID is missing or the action is not one the server
/// takes, so an unknown action is refused here rather than travelling down to
/// vrcd-server to be refused there.
private bool notificationAction(ubyte[] payload, out NotifyRequest notify)
{
    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed notification request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "notification_id" in body_)
        if (v.type == JSONType.string)
            notify.id = v.str;
    if (const(JSONValue) *v = "action" in body_)
        if (v.type == JSONType.string)
            notify.action = v.str;
    if (const(JSONValue) *v = "api_version" in body_)
        if (v.type == JSONType.integer)
            notify.apiVersion = cast(int)v.integer;
    if (const(JSONValue) *v = "response_type" in body_)
        if (v.type == JSONType.string)
            notify.responseType = v.str;
    if (const(JSONValue) *v = "response_data" in body_)
        if (v.type == JSONType.string)
            notify.responseData = v.str;
    if (const(JSONValue) *v = "user_id" in body_)
        if (v.type == JSONType.string)
            notify.userId = v.str;
    if (const(JSONValue) *v = "emoji_id" in body_)
        if (v.type == JSONType.string)
            notify.emojiId = v.str;
    if (const(JSONValue) *v = "emoji_version" in body_)
        if (v.type == JSONType.integer)
            notify.emojiVersion = v.integer;
    if (const(JSONValue) *v = "inventory_item_id" in body_)
        if (v.type == JSONType.string)
            notify.itemId = v.str;

    if (notify.id.length == 0)
        return false;
    // Which of these the notification actually offers is vrcd-server's call;
    // this only keeps a typo from becoming a round trip.
    if (notify.action == "respond")
        return notify.responseType.length > 0;
    if (notify.action == "boop")
        return notify.userId.length > 0;
    return notify.action == "accept" || notify.action == "hide";
}

/// The four statuses VRChat accepts. "offline" is not one of them: it is a
/// state, not a choice.
private immutable string[4] VRCHAT_STATUSES =
    [ "active", "join me", "ask me", "busy" ];

/// How many code points VRChat keeps of a custom status message. Anything past
/// this is cut here rather than refused: the page limits its box to the same
/// number, so a longer one is a client that did not.
private enum size_t STATUS_MESSAGE_MAX = 32;

/// One status change, as the page sends it.
private struct StatusRequest
{
    string status;         /// One of VRCHAT_STATUSES. Empty leaves it alone.
    string description;    /// Custom message. Only read with `hasDescription`.
    bool hasDescription;   /// Whether the body carried one at all.
}

/// Pull a status change out of a /api/status request body. Returns false when
/// the body changes nothing, or names a status VRChat does not have.
///
/// An absent `status_description` leaves the message as it is and an empty one
/// clears it, which is the distinction `hasDescription` carries: the two cannot
/// both be an empty string by the time this reaches vrcd-server.
private bool statusRequest(ubyte[] payload, out StatusRequest status)
{
    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed status request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "status" in body_)
        if (v.type == JSONType.string)
            status.status = v.str;
    if (const(JSONValue) *v = "status_description" in body_)
        if (v.type == JSONType.string)
        {
            status.description = trimCodePoints(v.str.strip, STATUS_MESSAGE_MAX);
            status.hasDescription = true;
        }

    // vrcd-server checks the status too, being the one that answers to VRChat;
    // this only keeps a typo from becoming a round trip.
    if (status.status.length > 0 && canFind(VRCHAT_STATUSES[], status.status) == false)
        return false;

    return status.status.length > 0 || status.hasDescription;
}

/// One profile edit, as the page sends it. `fields` says which of them the
/// body carried, since an empty bio is one somebody cleared and an absent one
/// is a field the editor did not touch.
private struct ProfileRequest
{
    ProfileFields fields;
    string bio;
    string pronouns;
    string[] links;
    string[] languages;
}

/// Pull a profile edit out of a /api/profile request body. Returns false when
/// the body changes nothing.
///
/// The values themselves are not checked here beyond their shape: VRChat's
/// limits are vrcd-server's to enforce, being the side that answers to VRChat,
/// and its refusal carries VRChat's own words back to the box they came from.
private bool profileRequest(ubyte[] payload, out ProfileRequest profile)
{
    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed profile request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "bio" in body_)
        if (v.type == JSONType.string)
        {
            profile.bio = v.str;
            profile.fields.bio = true;
        }

    if (const(JSONValue) *v = "pronouns" in body_)
        if (v.type == JSONType.string)
        {
            profile.pronouns = v.str.strip;
            profile.fields.pronouns = true;
        }

    if (const(JSONValue) *v = "bio_links" in body_)
        if (v.type == JSONType.array)
        {
            profile.fields.links = true;
            foreach (const(JSONValue) link; v.array)
            {
                // A row left blank is a row not filled in, not a link.
                if (link.type == JSONType.string && link.str.strip.length > 0)
                    profile.links ~= link.str.strip;
            }
        }

    if (const(JSONValue) *v = "languages" in body_)
        if (v.type == JSONType.array)
        {
            profile.fields.languages = true;
            foreach (const(JSONValue) code; v.array)
            {
                if (code.type == JSONType.string && code.str.length > 0)
                    profile.languages ~= code.str;
            }
        }

    return profile.fields.any();
}

/// First `max` code points of `text`, whole: cutting UTF-8 by the byte would
/// leave a partial sequence, and VRChat counts characters, not bytes.
private string trimCodePoints(string text, size_t max)
{
    size_t seen;
    foreach (size_t offset, dchar _; text)
    {
        if (seen >= max)
            return text[0 .. offset];
        ++seen;
    }
    return text;
}

/// Pull a content action out of a /api/content request body. Returns false
/// when the action is not one this front-end offers, or when the fields that
/// action needs are missing. vrcd-server checks these again (it is the one
/// talking to VRChat), but a typo is worth refusing before it costs a round
/// trip.
private bool contentAction(ubyte[] payload, out string action, out string id,
    out string slot)
{
    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed content request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "action" in body_)
        if (v.type == JSONType.string)
            action = v.str;
    if (const(JSONValue) *v = "id" in body_)
        if (v.type == JSONType.string)
            id = v.str;
    if (const(JSONValue) *v = "slot" in body_)
        if (v.type == JSONType.string)
            slot = v.str;

    switch (action)
    {
    // Unequip addresses the slot rather than the item, so the ID is optional
    // there and required for the rest.
    case "equip":                        return id.length > 0 && slot.length > 0;
    case "unequip":                      return slot.length > 0;
    case "consume", "delete_file",
         "delete_print":                 return id.length > 0;
    // An empty ID is how the profile icon is cleared, so this one takes it.
    case "set_icon":                     return true;
    default:                             return false;
    }
}

/// Parse a /api/promotions body into a rule set. Returns an error, or null.
/// Checked here so a bad set is refused before it costs a round trip.
private string promotionRules(ubyte[] payload, out PromotionRule[] rules)
{
    if (payload.length == 0)
        return "empty body";

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
        return "malformed JSON";

    if (body_.type != JSONType.object)
        return "body must be an object";
    const(JSONValue)* jrules = "rules" in body_;
    if (jrules is null || jrules.type != JSONType.array)
        return "rules must be an array";
    if (jrules.array.length > RULES_MAX)
        return "Too many rules";

    foreach (const(JSONValue) jrule; jrules.array)
    {
        PromotionRule rule;
        if (string error = parseRule(jrule, rule))
            return error;
        foreach (ref PromotionRule other; rules)
            if (other.id == rule.id)
                return "Duplicate rule id: " ~ rule.id;
        rules ~= rule;
    }
    return null;
}

/// Pull a note edit out of a /api/note request body. False unless it names a
/// user and carries a note no longer than VRChat takes.
private bool noteRequest(ubyte[] payload, out string userId, out string note)
{
    import std.range : walkLength;
    import vrcd.profilefields : PROFILE_NOTE_MAX;

    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed note request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "user_id" in body_)
        if (v.type == JSONType.string)
            userId = v.str;
    const(JSONValue) *jnote = "note" in body_;
    if (jnote is null || jnote.type != JSONType.string)
        return false;
    note = strip(jnote.str);

    return isUserId(userId) && walkLength(note) <= PROFILE_NOTE_MAX;
}

/// Pull a moderation out of a /api/moderation request body. Returns false when
/// the action is not one this front-end offers, or when it names nobody and is
/// not the refresh.
///
/// The user ID lands in a path vrcd-server builds (`/auth/user/friends/<id>`),
/// so its shape is checked here. Only the characters are checked, not the
/// `usr_` prefix: VRChat accounts old enough predate it and can still be
/// muted.
private bool moderationAction(ubyte[] payload, out string action, out string userId)
{
    import std.ascii : isAlphaNum;

    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed moderation request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "action" in body_)
        if (v.type == JSONType.string)
            action = v.str;
    if (const(JSONValue) *v = "user_id" in body_)
        if (v.type == JSONType.string)
            userId = v.str;

    switch (action)
    {
    // Re-listing is aimed at nobody, so it carries no ID.
    case "refresh":
        return true;

    case "mute", "unmute", "block", "unblock", "unfriend",
        "friend_request", "cancel_friend_request":
        break;

    default:
        return false;
    }

    if (userId.length < 3 || userId.length > 64)
        return false;

    foreach (char c; userId)
    {
        if (isAlphaNum(c) == false && c != '-' && c != '_')
            return false;
    }
    return true;
}

/// Pull an upload out of a /api/upload request body. The picture itself is
/// only looked at by vrcd-server: it knows VRChat's rules and has to answer
/// for them anyway.
private bool uploadRequest(ubyte[] payload, out string tag, out string data,
    out string note)
{
    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed upload request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "tag" in body_)
        if (v.type == JSONType.string)
            tag = v.str;
    if (const(JSONValue) *v = "data_base64" in body_)
        if (v.type == JSONType.string)
            data = v.str;
    if (const(JSONValue) *v = "note" in body_)
        if (v.type == JSONType.string)
            note = v.str;

    if (data.length == 0)
        return false;

    switch (tag)
    {
    case "gallery", "icon", "sticker", "emoji", "print": return true;
    default:                                            return false;
    }
}

/// Whether this looks like a VRChat file ID. The value lands in a path
/// vrcd-server builds, so anything else is refused here.
private bool isFileId(string value)
{
    import std.ascii : isAlphaNum;

    if (value.length <= 5 || value.length > 64)
        return false;
    if (value[0 .. 5] != "file_")
        return false;

    foreach (char c; value[5 .. $])
    {
        if (isAlphaNum(c) == false && c != '-' && c != '_')
            return false;
    }
    return true;
}

/// Pull a debugging action out of a `/api/debug` request body. Returns false
/// when there is nothing usable in it.
private bool debugAction(ubyte[] payload, out string action)
{
    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed debug request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "action" in body_)
        if (v.type == JSONType.string)
            action = v.str;

    // "clear" takes every fake back out; the rest name one to add, and the
    // catalogue is what says which those are.
    return action == "clear" || isDebugFake(action);
}

/// Whether an environment variable is set to something that reads as on.
///
/// Anything set but empty is off, so `VRCD_WEB_DEBUG=` in a shell profile
/// turns the tools off rather than on -- which is what somebody clearing it
/// that way meant.
private bool envFlag(string name)
{
    import std.process : environment;
    import std.uni : toLower;

    string value = environment.get(name, "");
    switch (toLower(value))
    {
    case "1", "true", "yes", "on": return true;
    default:                       return false;
    }
}

/// Pull a group action out of a /api/group request body. False when the action
/// is unknown, the group ID is malformed, or a visibility is missing.
private bool groupAction(ubyte[] payload, out string action, out string groupId,
    out string value)
{
    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException ex)
    {
        logWarn("Malformed group request: %s", ex.msg);
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "action" in body_)
        if (v.type == JSONType.string)
            action = v.str;
    if (const(JSONValue) *v = "group_id" in body_)
        if (v.type == JSONType.string)
            groupId = v.str;
    if (const(JSONValue) *v = "value" in body_)
        if (v.type == JSONType.string)
            value = v.str;

    switch (action)
    {
    case "refresh":
        return true;
    case "represent", "unrepresent", "subscribe", "unsubscribe", "join",
         "cancel_request", "leave":
        value = null;
        break;
    case "visibility":
        if (value != "visible" && value != "friends" && value != "hidden")
            return false;
        break;
    default:
        return false;
    }

    return isGroupId(groupId);
}

/// A /api/groupadmin request or page, by whichever fields it uses.
private struct GroupAdminRequest
{
    string action;  /// accept, reject, block, kick, ban, unban, add_role or remove_role
    string groupId; /// grp_...
    string userId;  /// member, requester or banned user
    string roleId;  /// grol_..., role actions only
    string list;    /// members, bans, requests or audit
    long offset;    /// first entry of the page
    string query;   /// member search, 3 characters or more
    bool fresh;     /// drop the held page and ask again
}

/// Fields of a JSON object request body, or JSONValue.init when it is not one.
private JSONValue requestObject(ubyte[] payload)
{
    if (payload.length == 0)
        return JSONValue.init;
    try
    {
        JSONValue body_ = parseJSON(cast(const(char)[])payload);
        if (body_.type == JSONType.object)
            return body_;
    }
    catch (JSONException ex)
        logWarn("Malformed group admin request: %s", ex.msg);
    return JSONValue.init;
}

/// Pull an admin action out of a /api/groupadmin body into `into`. False when
/// the action is unknown or an ID is malformed.
private bool groupAdminAction(ubyte[] payload, out GroupAdminRequest into)
{
    import std.ascii : isAlphaNum;

    JSONValue body_ = requestObject(payload);
    if (body_.type != JSONType.object)
        return false;
    into.action = jsonText(body_, "action");
    into.groupId = jsonText(body_, "group_id");
    into.userId = jsonText(body_, "user_id");
    into.roleId = jsonText(body_, "role_id");

    switch (into.action)
    {
    case "accept", "reject", "block", "kick", "ban", "unban":
        into.roleId = null;
        break;
    case "add_role", "remove_role":
        if (into.roleId.length < 6 || into.roleId.length > 64 || into.roleId[0 .. 5] != "grol_")
            return false;
        foreach (char c; into.roleId)
            if (isAlphaNum(c) == false && c != '-' && c != '_')
                return false;
        break;
    default:
        return false;
    }
    return isGroupId(into.groupId) && isUserId(into.userId);
}

/// Pull a page request out of a /api/groupadmin/page body into `into`. False
/// when the list is unknown, the group ID malformed or the offset out of range.
private bool groupAdminPage(ubyte[] payload, out GroupAdminRequest into)
{
    JSONValue body_ = requestObject(payload);
    if (body_.type != JSONType.object)
        return false;
    into.groupId = jsonText(body_, "group_id");
    into.list = jsonText(body_, "list");
    into.query = jsonText(body_, "query");
    if (const(JSONValue) *v = "fresh" in body_)
        into.fresh = v.type == JSONType.true_;
    if (const(JSONValue) *v = "offset" in body_)
        if (v.type == JSONType.integer)
            into.offset = v.integer;

    switch (into.list)
    {
    case "members", "bans", "requests", "audit":
        break;
    default:
        return false;
    }
    if (into.offset < 0 || into.offset > 100_000 || into.query.length > 64)
        return false;
    return isGroupId(into.groupId);
}

/// String field of a JSON object, or null.
private string jsonText(ref JSONValue obj, string key)
{
    if (const(JSONValue) *v = key in obj)
        if (v.type == JSONType.string)
            return v.str;
    return null;
}

/// Whether this looks like a VRChat group ID. vrcd-server builds a path out of it.
private bool isGroupId(string value)
{
    import std.ascii : isAlphaNum;
    import std.string : startsWith;

    if (value.length < 5 || value.length > 64 || startsWith(value, "grp_") == false)
        return false;

    foreach (char c; value)
    {
        if (isAlphaNum(c) == false && c != '-' && c != '_')
            return false;
    }
    return true;
}

/// Whether this looks like a VRChat world ID. vrcd-server builds a path out of it.
private bool isWorldId(string value)
{
    import std.ascii : isAlphaNum;
    import std.string : startsWith;

    if (value.length < 6 || value.length > 64 || startsWith(value, "wrld_") == false)
        return false;

    foreach (char c; value)
    {
        if (isAlphaNum(c) == false && c != '-' && c != '_')
            return false;
    }
    return true;
}

/// Whether this looks like a VRChat user ID. Checked here for the same reason
/// as a file ID: vrcd-server builds a path out of it.
///
/// The `usr_` prefix is not required, on the same terms as `/api/moderation`:
/// accounts old enough predate it. What is refused is an ID that visibly
/// belongs to something else -- a group ID above all, which is what a v2 group
/// notification puts where a sender's user ID goes.
private bool isUserId(string value)
{
    import std.ascii : isAlphaNum;
    import std.string : startsWith;

    if (value.length < 3 || value.length > 64)
        return false;

    foreach (string prefix; [ "grp_", "wrld_", "avtr_", "file_", "inst_",
                              "prnt_", "inv_", "not_" ])
    {
        if (startsWith(value, prefix))
            return false;
    }

    foreach (char c; value)
    {
        if (isAlphaNum(c) == false && c != '-' && c != '_')
            return false;
    }
    return true;
}

/// One of the thumbnail edges VRChat serves, or 0 for the original file.
private bool isThumbnailSize(long size)
{
    switch (size)
    {
    case 0, 128, 256, 512, 1024: return true;
    default:                     return false;
    }
}

/// Read a query argument as a number, falling back when it is absent or not
/// one. A negative answer is left to the caller to refuse.
private long imageNumber(string value, long fallback)
{
    if (value.length == 0)
        return fallback;

    try return value.to!long();
    catch (ConvException)
        return -1;
}

/// One answer to the VRChat sign-in prompt vrcd-server delegates to us.
private struct AuthAnswer
{
    /// "credentials", "two_factor", or "cancel".
    string action;
    string username;
    string password;
    string code;
}

/// Pull a sign-in answer out of a /api/auth request body. Returns false when
/// the action is not one of the three, or when the fields that action needs
/// are missing: a blank password is worth refusing here rather than spending
/// one of VRChat's login attempts on it.
///
/// Nothing here is logged. The body carries a VRChat password.
private bool parseAuthAnswer(ubyte[] payload, out AuthAnswer answer)
{
    if (payload.length == 0)
        return false;

    JSONValue body_;
    try body_ = parseJSON(cast(const(char)[])payload);
    catch (JSONException)
    {
        logWarn("Malformed sign-in answer");
        return false;
    }

    if (body_.type != JSONType.object)
        return false;

    if (const(JSONValue) *v = "action" in body_)
        if (v.type == JSONType.string)
            answer.action = v.str;
    if (const(JSONValue) *v = "username" in body_)
        if (v.type == JSONType.string)
            answer.username = v.str;
    if (const(JSONValue) *v = "password" in body_)
        if (v.type == JSONType.string)
            answer.password = v.str;
    if (const(JSONValue) *v = "code" in body_)
        if (v.type == JSONType.string)
            answer.code = v.str;

    switch (answer.action)
    {
    case "credentials": return answer.username.length > 0 && answer.password.length > 0;
    case "two_factor":  return answer.code.length > 0;
    case "cancel":      return true;
    default:            return false;
    }
}

/// Split a "host:port" argument. A bare host leaves the port untouched.
/// Note this takes the last colon, so bare IPv6 literals need brackets.
private void parseHostPort(string value, ref string host, ref ushort port)
{
    ptrdiff_t colon = value.lastIndexOf(':');
    if (colon < 0)
    {
        host = value;
        return;
    }

    host = value[0 .. colon];
    port = value[colon + 1 .. $].to!ushort();
}
