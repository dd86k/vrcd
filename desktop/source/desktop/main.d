/// Desktop app entry point: the window over the link to vrcd-server.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.main;

import core.time : Duration, MonoTime, dur;
import std.getopt;
import std.json;
import std.stdio : stderr;

import bindbc.sdl : SDL_HINT_APP_ID, SDL_HINT_APP_NAME, SDL_RegisterEvents, SDL_SetHint;
import bindbc.sdl : SDL_GetCurrentVideoDriver, SDL_GetDisplayContentScale, SDL_GetPrimaryDisplay, SDL_INIT_VIDEO,
    SDL_Init;
import ddlogger;
import dentrite.c.sdl : DtEvent = SDL_Event;
import dentrite.host : Alarm, LibraryStyles;
import dentrite.image : Image;
import dentrite.platform : RendererKind, WindowOptions, wakeUi;
import dentrite.script : runScript, scriptSteps, settle;
import dentrite.sdl3 : SdlPlatform;
import dentrite.sdlimage : decodeImage;
import dentrite.signals : Scope, effect, effectScope;
import dentrite.theme : Theme;
import dentrite.tray : Tray;
import dentrite.window : Window;

import desktop.bar : openingView, parsePins;
import desktop.fonts : FontSet, findFonts;
import desktop.fontpref : FontPref;
import desktop.link : Link;
import desktop.logring : LogRing;
import desktop.tray : startTray;
import desktop.views : AppStyles, PageSpec, parsePageSpec, shell;
import desktop.settings : Profile, Settings, defaultSettings, loadSettings, maxUiScale, minUiScale;
import desktop.stream : loadTLS;
import desktop.utils : fixedNow;

/// How often the database counts are asked for while connected.
private enum Duration STATS_EVERY = dur!"seconds"(30);

/// Log lines Diagnostics keeps.
private enum size_t LOG_LINES = 1000;

/// How long a screenshot run waits for the first catch-up.
private enum Duration SHOT_TIMEOUT = dur!"seconds"(30);

/// How often an OPEN waiting on VRChat is looked at.
private enum Duration OPEN_POLL = dur!"msecs"(100);

/// Command line, see `--help`.
private struct Options
{
    string host;
    ushort port;
    string secret;
    long since = -1;
    bool verbose;
    bool gl;
    bool tray;
    string theme;
    string mock;
    string replay;
    string screenshot;
    int screenshotDelay = 1500;
    string size;
    string page;
    string logFile;
    string script;
    bool fakes;
}

/// Parses `args`, runs the window, returns the exit code.
int main(string[] args)
{
    version (Posix)
    {
        // OpenSSL writes from inside SSL_read, a peer gone away must fail the write, not kill the process.
        import core.sys.posix.signal : SIG_IGN, SIGPIPE, signal;
        signal(SIGPIPE, SIG_IGN);
    }

    Options o;
    GetoptResult got = void;
    try got = getopt(args, config.caseSensitive,
        "host|h", "Server host", &o.host,
        "port|p", "Server port", &o.port,
        "secret|s", "API secret", &o.secret,
        "since", "Catch up from event ID (0 = all)", &o.since,
        "verbose|v", "Trace logging, on Windows to the console it was started from", &o.verbose,
        "log-file|L", "Append the log to this file instead of the day's file in vrcd's data folder", &o.logFile,
        "gl", "Draw with OpenGL 3.3 (default: software)", &o.gl,
        "tray", "Show a system tray icon, closing the window hides it", &o.tray,
        "theme", "Theme file to use instead of the built-in one, Ctrl+R reloads it", &o.theme,
        "mock", "Run the embedded server on a scenario file (vrcd_server --mock)", &o.mock,
        "log-replay", "Replay a VRChat log file instead of watching VRChat's logs", &o.replay,
        "screenshot", "Save one frame to a PNG file once caught up, then quit", &o.screenshot,
        "screenshot-delay", "Milliseconds between catching up and the screenshot (default 1500)", &o.screenshotDelay,
        "size", "Window size as WIDTHxHEIGHT", &o.size,
        "page", "View to open on instead of the first one pinned (online, inbox, " ~
            "friends, more...), a STUFF section (stuff:prints), user:ID, group:ID or announcement:ID", &o.page,
        "script", "Input to play before --screenshot, steps separated by ;: " ~ scriptSteps, &o.script,
        "debug", "Offer fake notifications under DIAGNOSTICS, for testing the inbox", &o.fakes,
    );
    catch (Exception ex)
    {
        stderr.writeln("error: ", ex.msg);
        return 1;
    }
    if (got.helpWanted)
    {
        defaultGetoptPrinter("vrcd desktop - VRChat event viewer\n\nOptions:", got.options);
        return 0;
    }

    LogLevel level = o.verbose ? LogLevel.trace : LogLevel.info;
    if (o.verbose ? attachConsole() : hasStderr())
    {
        ConsoleAppender console = new ConsoleAppender();
        console.setLevels(logUpTo(level));
        logAddAppender(console);
    }
    LogRing ring = new LogRing(LOG_LINES);
    ring.setLevels(logUpTo(level));
    logAddAppender(ring);
    // Mock runs leave your files alone, the log included, unless told where.
    if (o.mock.length == 0 || o.logFile.length > 0)
        logToFile(level, o.logFile);

    try return run(o, ring);
    catch (Exception ex)
    {
        logCritical("Fatal: %s", ex);
        return 2;
    }
}

/// Opens the window and runs until it closes. Exit code.
private int run(Options o, LogRing ring)
{
    import std.format : formattedRead;
    import std.path : absolutePath;

    int width = 1100, height = 700;
    if (o.size.length > 0)
    {
        string s = o.size;
        if (formattedRead(s, "%dx%d", width, height) != 2 || width <= 0 || height <= 0)
        {
            logError("--size: expected WIDTHxHEIGHT");
            return 1;
        }
    }
    PageSpec first;
    try
    {
        if (o.page.length > 0)
            first = parsePageSpec(o.page);
    }
    catch (Exception ex)
    {
        logError("--page %s: %s", o.page, ex.msg);
        return 1;
    }

    // A mock run starts from defaults, and the link never saves either way.
    Settings saved;
    if (o.mock.length > 0)
    {
        o.mock = absolutePath(o.mock);
        saved = defaultSettings();
        loadScenarioClock(o.mock);
    }
    else
        saved = loadSettings();
    if (o.page.length == 0)
        first.view = openingView(parsePins(saved.pins));
    Profile* p = &saved.active();
    if (o.host.length > 0)
        p.host = o.host;
    if (o.port != 0)
        p.port = o.port;
    if (o.secret.length > 0)
        p.secret = o.secret;
    long since = o.since >= 0 ? o.since : p.lastEventId;

    loadTLS();
    SDL_SetHint(SDL_HINT_APP_ID, "io.github.dd86k.vrcd");
    SDL_SetHint(SDL_HINT_APP_NAME, "vrcd");

    FontSet fonts = findFonts(saved.fontPath);
    if (fonts.slots[0].length == 0)
    {
        logError("No usable font, put one in a fonts folder beside vrcd");
        return 1;
    }
    logInfo("Fonts: %s, fallbacks: %s", fonts.slots, fonts.fallbacks);

    bool shooting = o.screenshot.length > 0;
    WindowOptions wo;
    wo.title = "vrcd";
    wo.width = width;
    wo.height = height;
    wo.minWidth = 600;
    wo.minHeight = 400;
    wo.renderer = o.gl ? RendererKind.gl33 : RendererKind.software;
    wo.fonts = fonts.slots;
    wo.fallbackFonts = fonts.fallbacks;
    wo.themePath = o.theme;
    wo.checkTheme = (Theme t) { t.check!(LibraryStyles, AppStyles)(); };
    // A screenshot is drawn hidden and at scale 1, so it is the size asked for on any display.
    wo.hidden = shooting;
    wo.scale = shooting ? 1 : windowScale(saved.uiScale);
    wo.accessibility = shooting == false;
    version (linux)
        findAccessKit();
    scope Window w = new Window(wo);

    // A theme file keeps the sizes it sets.
    FontPref fontPref = new FontPref(w, o.theme.length == 0 ? import("vrcd.theme") : null);
    fontPref.apply(saved);
    Image icon;
    try
    {
        icon = decodeImage(cast(const(ubyte)[]) import("res/vrcd-logo.png"));
        w.icon(icon);
    }
    catch (Exception ex)
        logWarning("No window icon: %s", ex.msg);

    // The network and log threads wake the loop with this event, passed on as a dentrite wake so the hooks run
    // even while the window is hidden and alerts still go out from the tray.
    uint wake = SDL_RegisterEvents(1);
    Link link = new Link(saved, wake, o.mock, o.replay, o.fakes);
    link.logs = ring;
    ring.wakeWith(wake);
    SdlPlatform platform = cast(SdlPlatform) w.platform;
    platform.onSdlEvent = (ref const DtEvent e) {
        if (e.type == wake)
            wakeUi();
    };
    w.beforeFrame ~= &link.pump;

    MonoTime nextStats = MonoTime.currTime + STATS_EVERY;
    w.beforeFrame ~= () {
        MonoTime now = MonoTime.currTime;
        if (now >= nextStats)
        {
            link.askStats();
            nextStats = now + STATS_EVERY;
        }
        w.requestFrameAt(nextStats);
        if (link.joining.peek)
            w.requestFrameAt(now + OPEN_POLL);
    };

    // A screenshot waits for the first catch-up, then the delay, and gives up after SHOT_TIMEOUT. Alarms, since
    // the window is hidden and draws no frames. The shot is taken after the loop.
    bool shotFailed;
    bool shoot; /// caught up and waited, the script and the screenshot are next
    scope Scope shotTimers = effectScope(() {
        if (shooting == false)
            return;
        Alarm giveUp = w.after(SHOT_TIMEOUT, () {
            logError("Screenshot: never caught up");
            shotFailed = true;
            w.running = false;
        });
        Alarm shootAt;
        effect(() {
            if (link.caughtUp.get == false || shootAt)
                return;
            giveUp.cancel();
            shootAt = w.after(dur!"msecs"(o.screenshotDelay), () {
                shoot = true;
                w.running = false;
            });
        });
    });

    scope Scope root = effectScope(() { w.setRoot(shell(link, first, w, fontPref)); });

    // --tray turns it on for this run, the setting for good. Unticked, closing the window quits again. A
    // screenshot run has no use for it.
    Tray icons;
    scope Scope trayIcon = effectScope(() {
        effect(() {
            bool on = (o.tray || link.tray.get) && shooting == false;
            if (on && icons is null)
                icons = startTray(w, icon);
            else if (on == false && icons)
            {
                icons.close();
                icons = null;
                w.onCloseRequest = null;
            }
        });
    });

    link.start(since);
    w.run();
    if (shoot)
    {
        try
        {
            // Played here and not in the loop, since a script draws its own frames.
            if (o.script.length > 0)
                runScript(w, o.script);
            settle(w, 2);
            w.screenshotPath = o.screenshot;
            w.requestFrame();
            w.frame();
        }
        catch (Exception ex)
        {
            logError("--script: %s", ex.msg);
            shotFailed = true;
        }
    }
    // Runs the pages' cleanups, which save what they lay out.
    root.dispose();
    trayIcon.dispose();
    link.stop();
    if (icons)
        icons.close();
    return shotFailed ? 3 : 0;
}

/// Also logs at `level` to file `path`, or when empty to the day's file in
/// vrcd's data folder, the one this app writes.
private void logToFile(LogLevel level, string path)
{
    import std.datetime.systime : Clock, SysTime;
    import std.file : mkdirRecurse;
    import std.format : format;
    import std.path : dirName;
    import desktop.directories : vrcdAppDataPath;

    SysTime now = Clock.currTime();
    if (path.length == 0)
        path = vrcdAppDataPath(format("vrcd_%04d%02d%02d.log", now.year, now.month, now.day));
    try
    {
        mkdirRecurse(dirName(path));
        FileAppender file = new FileAppender(path);
        file.setLevels(logUpTo(level));
        logAddAppender(file);
        logInfo("New launch of vrcd desktop, logging to %s", path);
    }
    catch (Exception ex)
        logWarning("No log file at %s: %s", path, ex.msg);
}

/// Pins the clock to the scenario's "now", so times in a mock run do not drift.
private void loadScenarioClock(string path)
{
    import std.datetime.systime : SysTime;
    import std.file : readText;

    try
    {
        JSONValue root = parseJSON(readText(path));
        if (root.type != JSONType.object)
            return;
        if (const(JSONValue)* v = "now" in root)
            if (v.type == JSONType.string)
                fixedNow = SysTime.fromISOExtString(v.str);
    }
    catch (Exception ex)
        logWarning("Mock scenario %s: %s", path, ex.msg);
}

/// Whether stderr goes anywhere. On Windows a GUI-subsystem process only has one when it was redirected.
private bool hasStderr()
{
    version (Windows)
    {
        import core.sys.windows.windows : FILE_TYPE_UNKNOWN, GetFileType, GetStdHandle, HANDLE,
            INVALID_HANDLE_VALUE, STD_ERROR_HANDLE;
        HANDLE h = GetStdHandle(STD_ERROR_HANDLE);
        return h && h != INVALID_HANDLE_VALUE && GetFileType(h) != FILE_TYPE_UNKNOWN;
    }
    else
        return true;
}

/// Whether stderr goes anywhere, on Windows borrowing the console of the process that started this one.
private bool attachConsole()
{
    if (hasStderr())
        return true;
    version (Windows)
    {
        import core.sys.windows.windows : ATTACH_PARENT_PROCESS, AttachConsole;
        if (AttachConsole(ATTACH_PARENT_PROCESS) == 0)
            return false;
        try
            stderr.reopen("CONOUT$", "w");
        catch (Exception)
            return false;
        return true;
    }
    else
        return false;
}

/// Scale for a window drawn at `percent` of the display's own, or 0 for just the display's.
private float windowScale(float percent)
{
    import std.algorithm.comparison : clamp;
    import std.math : isNaN;
    import std.string : fromStringz;

    if (isNaN(percent) || percent == 100)
        return 0;
    float factor = clamp(percent, minUiScale, maxUiScale) / 100;
    if (SDL_Init(SDL_INIT_VIDEO) == false)
        return factor;
    // A window of a set scale is not high density, so a Wayland compositor applies the display's on top.
    if (SDL_GetCurrentVideoDriver().fromStringz == "wayland")
        return factor;
    float display = SDL_GetDisplayContentScale(SDL_GetPrimaryDisplay());
    return display > 0 ? factor * display : factor;
}

/// Points dentrite at the AccessKit the .deb carries, unless the environment names one.
version (linux)
private void findAccessKit()
{
    import std.file : exists, thisExePath;
    import std.path : buildNormalizedPath, dirName;
    import std.process : environment;

    enum string variable = "DENTRITE_ACCESSKIT";
    string path = buildNormalizedPath(thisExePath.dirName, "../lib/vrcd-desktop/libaccesskit.so");
    if (environment.get(variable).length == 0 && path.exists)
        environment[variable] = path;
}
