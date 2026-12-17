/// Recent log lines kept in memory, for TOOLS > DIAGNOSTICS.
module desktop.logring;

import core.sync.mutex : Mutex;
import core.thread : Thread, ThreadID;
import std.format : format;
import std.algorithm.searching : startsWith;
import std.string : indexOf, stripLeft;

import bindbc.sdl : SDL_Event, SDL_PushEvent;
import ddlogger;

/// One log line.
struct LogLine
{
    ulong seq;       /// counts lines, unique
    LogLevel level;  /// severity
    string time;     /// "HH:MM:SS"
    string text;     /// message
    string origin;   /// "module:line"
}

/// Appender keeping the last `capacity` lines. ddlogger calls appenders from any thread at once.
final class LogRing : Appender
{
    private Mutex lock;
    private LogLine[] lines; /// ring, `next` is the oldest once full
    private size_t capacity; /// lines kept
    private size_t next;     /// slot the next line goes in once full
    private ulong written;   /// lines ever logged
    private uint wakeType;   /// SDL event waking the UI, 0 until SDL is loaded
    private ThreadID ui;     /// UI thread, not woken for its own lines

    /// Keeps the last `capacity` lines.
    this(size_t capacity)
    {
        lock = new Mutex();
        lines.reserve(capacity);
        this.capacity = capacity;
        ui = Thread.getThis().id;
    }

    /// Wakes the UI with SDL event `type` on lines from other threads.
    void wakeWith(uint type)
    {
        lock.lock();
        scope (exit) lock.unlock();
        wakeType = type;
    }

    /// Keeps line `m`, dropping the oldest when full, and wakes the UI.
    override void log(ref LogMessage m)
    {
        LogLine l = relayed(LogLine(0, m.level, format("%02d:%02d:%02d", m.time.hour, m.time.minute, m.time.second),
            m.text.idup, format("%s:%d", m.mod, m.line)));
        uint wake;
        {
            lock.lock();
            scope (exit) lock.unlock();
            l.seq = ++written;
            if (lines.length < capacity)
                lines ~= l;
            else
            {
                lines[next] = l;
                next = (next + 1) % capacity;
            }
            wake = wakeType;
        }
        if (wake && Thread.getThis().id != ui)
        {
            SDL_Event ev = void;
            ev.type = wake;
            SDL_PushEvent(&ev);
        }
    }

    /// Kept lines oldest first into `into` when any arrived since `seen`, which moves up. False otherwise.
    bool takeIfNewer(ref ulong seen, out LogLine[] into)
    {
        lock.lock();
        scope (exit) lock.unlock();
        if (written == seen)
            return false;
        seen = written;
        into = lines[next .. $] ~ lines[0 .. next];
        return true;
    }
}

unittest
{
    import std.datetime.systime : Clock;

    LogRing r = new LogRing(3);
    LogMessage m;
    m.time = Clock.currTime();
    foreach (string t; ["a", "b", "c", "d"])
    {
        m.text = t;
        r.log(m);
    }
    ulong seen;
    LogLine[] got;
    assert(r.takeIfNewer(seen, got));
    assert(got.length == 3 && got[0].text == "b" && got[2].text == "d" && got[2].seq == 4);
    assert(r.takeIfNewer(seen, got) == false);
}

/// `l` with a line the local server relayed cut to its message, taking the server's own level and origin.
/// The server writes "[secs] LEVEL [module:line] message", see ddlogger's ConsoleAppender.
private LogLine relayed(LogLine l)
{
    enum string tag = "[server] [";
    if (l.text.startsWith(tag) == false)
        return l;
    string s = l.text[tag.length .. $];
    ptrdiff_t end = s.indexOf("] ");
    if (end < 0)
        return l;
    s = s[end + 2 .. $];
    ptrdiff_t gap = s.indexOf(' ');
    if (gap < 0)
        return l;
    LogLevel level = levelNamed(s[0 .. gap]);
    s = s[gap .. $].stripLeft;
    end = s.indexOf("] ");
    if (level == LogLevel.none || s.startsWith("[") == false || end < 0)
        return l;
    l.level = level;
    l.origin = s[1 .. end];
    l.text = "[server] " ~ s[end + 2 .. $];
    return l;
}

/// Level named `name` as ddlogger prints it, or none.
private LogLevel levelNamed(string name)
{
    foreach (LogLevel v; [LogLevel.critical, LogLevel.error, LogLevel.warning, LogLevel.info, LogLevel.debugging,
        LogLevel.trace])
        if (logLevelName(v) == name)
            return v;
    return LogLevel.none;
}

unittest
{
    LogLine l;
    l.text = "[server] [     0.008549] WARNING  [server.main:236] Mock: serving [x]";
    l.level = LogLevel.info;
    LogLine r = relayed(l);
    assert(r.level == LogLevel.warning && r.origin == "server.main:236" && r.text == "[server] Mock: serving [x]");
    l.text = "[server] unformatted";
    assert(relayed(l).text == l.text);
}
