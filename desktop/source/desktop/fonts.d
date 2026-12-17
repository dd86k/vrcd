/// Font files for the window: body, strong and mono, plus coverage and emoji
/// fallbacks.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.fonts;

import std.file : DirEntry, SpanMode, dirEntries, exists, isDir, thisExePath;
import std.path : baseName, buildPath, dirName;
import std.process : environment;
import std.uni : toLower;

/// Fonts for `WindowOptions`.
struct FontSet
{
    string[3] slots;    /// body, strong, mono, empty when none was found
    string[] fallbacks; /// coverage and emoji fonts found, in order
}

/// Family whose files fill the three slots, in order of preference.
private struct Family
{
    string regular; /// body text
    string strong;  /// buttons and headers
    string mono;    /// fixed pitch
}

/// Families tried for the slots. A fonts folder beside the binary is searched too, so Inter can be dropped in.
version (Windows)
{
    private static immutable Family[] families = [
        Family("Inter-Regular.otf", "Inter-SemiBold.otf", "JetBrainsMono-Regular.ttf"),
        Family("segoeui.ttf", "seguisb.ttf", "consola.ttf"),
        Family("arial.ttf", "arialbd.ttf", "cour.ttf"),
    ];
}
else
{
    private static immutable Family[] families = [
        Family("Inter-Regular.otf", "Inter-SemiBold.otf", "JetBrainsMono-Regular.ttf"),
        Family("LiberationSans-Regular.ttf", "LiberationSans-Bold.ttf", "LiberationMono-Regular.ttf"),
        Family("NotoSans-Regular.ttf", "NotoSans-SemiBold.ttf", "NotoSansMono-Regular.ttf"),
        Family("DejaVuSans.ttf", "DejaVuSans-Bold.ttf", "DejaVuSansMono.ttf"),
        Family("FreeSans.ttf", "FreeSansBold.ttf", "FreeMono.ttf"),
    ];
}

/// Fallbacks, every one found is used. Color emoji before monochrome.
private static immutable string[] fallbackNames = [
    "NotoSansCJK-Regular.ttc",
    "NotoSansThai-Regular.ttf",
    "NotoSansArabic-Regular.ttf",
    "NotoSansHebrew-Regular.ttf",
    "NotoSansDevanagari-Regular.ttf",
    "msyh.ttc",
    "meiryo.ttc",
    "malgun.ttf",
    "seguiemj.ttf",
    "NotoColorEmoji.ttf",
    "TwemojiMozilla.ttf",
    "NotoEmoji-Regular.ttf",
];

/// Fonts found on this system. `uiFont`, when it exists, replaces the body slot (the user's font setting).
FontSet findFonts(string uiFont)
{
    string[string] index = buildIndex();
    FontSet set;
    foreach (ref immutable Family f; families)
    {
        string* regular = toLower(f.regular) in index;
        if (regular is null)
            continue;
        set.slots[0] = *regular;
        string* strong = toLower(f.strong) in index;
        set.slots[1] = strong ? *strong : *regular;
        break;
    }
    foreach (ref immutable Family f; families)
    {
        if (string* mono = toLower(f.mono) in index)
        {
            set.slots[2] = *mono;
            break;
        }
    }
    if (uiFont.length > 0 && exists(uiFont))
        set.slots[0] = uiFont;
    if (set.slots[1].length == 0)
        set.slots[1] = set.slots[0];
    if (set.slots[2].length == 0)
        set.slots[2] = set.slots[0];
    foreach (string name; fallbackNames)
        if (string* p = toLower(name) in index)
            set.fallbacks ~= *p;
    return set;
}

/// Lowercased file name to path, the first directory holding a name wins.
private string[string] buildIndex()
{
    string[string] index;
    foreach (string dir; searchDirs())
    {
        try
        {
            if (exists(dir) == false || isDir(dir) == false)
                continue;
            foreach (DirEntry e; dirEntries(dir, SpanMode.breadth, true))
            {
                if (e.isFile == false)
                    continue;
                string key = toLower(baseName(e.name));
                if (key !in index)
                    index[key] = e.name;
            }
        }
        catch (Exception)
        {
        }
    }
    return index;
}

/// Fonts folders that come with vrcd: beside the binary, then in the working directory.
string[] appFontDirs()
{
    string[] dirs;
    try
        dirs ~= buildPath(dirName(thisExePath()), "fonts");
    catch (Exception)
    {
    }
    return dirs ~ "fonts";
}

/// Font directories in priority order: `appFontDirs`, then system and user ones.
private string[] searchDirs()
{
    import std.array : split;

    string[] dirs = appFontDirs();
    version (Windows)
    {
        dirs ~= buildPath(environment.get("WINDIR", `C:\Windows`), "Fonts");
        string local = environment.get("LOCALAPPDATA");
        if (local.length > 0)
            dirs ~= buildPath(local, "Microsoft", "Windows", "Fonts");
    }
    else
    {
        string data = environment.get("XDG_DATA_DIRS");
        if (data.length == 0)
            data = "/usr/local/share:/usr/share";
        foreach (string d; data.split(':'))
            if (d.length > 0)
                dirs ~= buildPath(d, "fonts");
        string home = environment.get("HOME");
        string dataHome = environment.get("XDG_DATA_HOME");
        if (dataHome.length > 0)
            dirs ~= buildPath(dataHome, "fonts");
        else if (home.length > 0)
            dirs ~= buildPath(home, ".local", "share", "fonts");
        if (home.length > 0)
            dirs ~= buildPath(home, ".fonts");
    }
    return dirs;
}
