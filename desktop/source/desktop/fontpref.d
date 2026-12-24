/// The font setting on the windows: the picked face for body text, the same family's semibold for buttons and
/// headings, and the built-in theme's text sizes scaled to the picked size.
///
/// `Settings.fontSize` 16, the default settings files already hold, keeps the theme as written, so the picked
/// body size is stored relative to it.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.fontpref;

import std.algorithm.comparison : clamp;
import std.algorithm.sorting : sort;
import std.conv : ConvException, to;
import std.format : format;
import std.math : isNaN;
import std.string : indexOf, lineSplitter, strip;
import std.uni : sicmp, toLower;

import ddlogger;
import dentrite.fontfind : FontFamily, FontWeight, findFont, fontFamilies, fontFamiliesIn;
import dentrite.host : Host;
import dentrite.text : FontFile, FontKind;
import dentrite.theme : Theme;

import desktop.fonts : FontSet, appFontDirs, findFonts;
import desktop.settings : Settings;

/// `Settings.fontSize` that keeps the theme's sizes as written.
enum float baseFontSize = 16;

/// Smallest and largest body text size offered, in logical pixels.
enum float minBodySize = 10, maxBodySize = 40;

/// Fonts and text size of the windows of `host`, as the settings name them.
final class FontPref
{
    private Host host;
    private string theme;          /// built-in theme, empty when a theme file is in use and keeps its sizes
    private float themeBody = 17;  /// body text size of the theme as written
    private string fontsShown;     /// path, face and family of the fonts in the slots, empty for the defaults
    private float sizeShown;       /// `Settings.fontSize` the theme was last scaled to, NaN before

    /// Applies to the windows of `host`, scaling `theme`, the built-in theme text, or no theme when empty. The
    /// windows start with the default fonts.
    this(Host host, string theme)
    {
        this.host = host;
        this.theme = theme;
        if (theme.length > 0)
            themeBody = bodySizeOf(theme, themeBody);
    }

    /// Body text size in logical pixels for `Settings.fontSize` `fontSize`.
    float bodySize(float fontSize)
    {
        return themeBody * factorOf(fontSize);
    }

    /// `Settings.fontSize` for body text size `px`.
    float settingFor(float px)
    {
        return clamp(px, minBodySize, maxBodySize) * baseFontSize / themeBody;
    }

    /// Body text font file of `s`, the default one when it names none.
    FontFile bodyFont(const Settings s)
    {
        if (s.fontPath.length > 0)
            return FontFile(s.fontPath, face: s.fontFace);
        return FontFile(findFonts(null).slots[0]);
    }

    /// Applies the font and the size of `s` where they changed.
    void apply(const Settings s)
    {
        string fonts = s.fontPath.length > 0 ? format("%s|%d|%s", s.fontPath, s.fontFace, s.fontFamily) : "";
        if (fonts != fontsShown)
        {
            fontsShown = fonts;
            setFonts(s);
        }
        if (theme.length > 0 && s.fontSize != sizeShown)
        {
            sizeShown = s.fontSize;
            host.setTheme(new Theme(scaleSizes(theme, factorOf(s.fontSize)), "vrcd.theme"));
        }
    }

    /// Puts the font of `s` in the body and bold slots, or the defaults when it has none.
    private void setFonts(const Settings s)
    {
        try
        {
            if (s.fontPath.length == 0)
            {
                FontSet d = findFonts(null);
                host.setFont(FontKind.ui, d.slots[0]);
                host.setFont(FontKind.uiStrong, d.slots[1]);
                return;
            }
            FontFile body = FontFile(s.fontPath, face: s.fontFace);
            FontFile strong = semiboldOf(s.fontFamily);
            host.setFont(FontKind.ui, body);
            host.setFont(FontKind.uiStrong, strong.path.length > 0 ? strong : body);
            logTrace("fonts: %s (%d), bold %s", s.fontPath, s.fontFace, strong.path);
        }
        catch (Exception ex)
            logWarning("fonts: %s: %s", s.fontPath, ex.msg);
    }
}

/// Families for the font dialog: those in vrcd's fonts folders, then the installed ones of other names.
FontFamily[] pickableFamilies()
{
    FontFamily[] all = fontFamiliesIn(appFontDirs());
    bool[string] seen;
    foreach (ref FontFamily f; all)
        seen[f.name.toLower] = true;
    foreach (FontFamily f; fontFamilies())
        if ((f.name.toLower in seen) is null)
            all ~= f;
    sort!((a, b) => sicmp(a.name, b.name) < 0)(all);
    return all;
}

/// Semibold face of `family`, from vrcd's fonts folders first, or `FontFile.init` when there is none.
private FontFile semiboldOf(string family)
{
    if (family.length == 0)
        return FontFile.init;
    foreach (FontFamily f; fontFamiliesIn(appFontDirs()))
        if (sicmp(f.name, family) == 0)
            return f.closest(FontWeight.semiBold).file;
    return findFont(family, FontWeight.semiBold);
}

/// Scale of the theme's sizes for `Settings.fontSize` `fontSize`, a bad one counting as the default.
private float factorOf(float fontSize)
{
    if (isNaN(fontSize) || fontSize <= 0)
        return 1;
    return clamp(fontSize, 8, 40) / baseFontSize;
}

/// Theme `text` with every `size = N` entry times `factor`.
string scaleSizes(string text, float factor)
{
    string r;
    foreach (string line; text.lineSplitter)
    {
        ptrdiff_t eq = line.indexOf('=');
        if (eq > 0 && line[0 .. eq].strip == "size")
        {
            try
            {
                float v = line[eq + 1 .. $].strip.to!float;
                line = format("size = %g", v * factor);
            }
            catch (ConvException)
            {
            }
        }
        r ~= line ~ "\n";
    }
    return r;
}

/// Size of the `[text]` section of theme `text`, or `fallback` when it sets none.
private float bodySizeOf(string text, float fallback)
{
    bool inText;
    foreach (string line; text.lineSplitter)
    {
        string l = line.strip;
        if (l.length > 0 && l[0] == '[')
        {
            inText = l == "[text]";
            continue;
        }
        ptrdiff_t eq = l.indexOf('=');
        if (inText && eq > 0 && l[0 .. eq].strip == "size")
        {
            try
                return l[eq + 1 .. $].strip.to!float;
            catch (ConvException)
                return fallback;
        }
    }
    return fallback;
}

// Every text size scales and nothing else moves, and the body size is read from `[text]`.
unittest
{
    string t = "[text]\nsize = 17\n[text.title]\nsize = 22\n[checkbox]\nboxSize = 24\nsize=10\n";
    assert(scaleSizes(t, 2) == "[text]\nsize = 34\n[text.title]\nsize = 44\n[checkbox]\nboxSize = 24\nsize = 20\n");
    assert(bodySizeOf(t, 1) == 17);
    assert(bodySizeOf("[text.title]\nsize = 22\n", 9) == 9);
    assert(factorOf(16) == 1 && factorOf(0) == 1 && factorOf(float.nan) == 1 && factorOf(80) == 2.5f);
}
