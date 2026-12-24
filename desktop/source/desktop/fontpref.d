/// The font setting on the windows: the picked face for body text, the same family's semibold for buttons and
/// headings, and the built-in theme's text sizes scaled to the picked size. The high contrast setting too, since it
/// edits the same theme.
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
    private bool contrastShown;    /// the theme was last set in high contrast

    /// Applies to the windows of `host`, scaling `theme`, the built-in theme text, or no theme when empty. The
    /// windows start with the default fonts.
    this(Host host, string theme)
    {
        this.host = host;
        this.theme = theme;
        if (theme.length > 0)
            themeBody = bodySizeOf(theme, themeBody);
    }

    /// True while the built-in theme is in use, a theme file having its own colours.
    bool builtIn()
    {
        return theme.length > 0;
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

    /// Applies the font, the size and the contrast of `s` where they changed.
    void apply(const Settings s)
    {
        string fonts = s.fontPath.length > 0 ? format("%s|%d|%s", s.fontPath, s.fontFace, s.fontFamily) : "";
        if (fonts != fontsShown)
        {
            fontsShown = fonts;
            setFonts(s);
        }
        if (theme.length > 0 && (s.fontSize != sizeShown || s.highContrast != contrastShown))
        {
            sizeShown = s.fontSize;
            contrastShown = s.highContrast;
            string text = s.highContrast ? highContrast(theme) : theme;
            host.setTheme(new Theme(scaleSizes(text, factorOf(s.fontSize)), "vrcd.theme"));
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

/// Palette of the high contrast setting, over the entries of the same names.
private immutable string[string] contrastPalette;

shared static this()
{
    contrastPalette = [
        "gray.950": "#000000", "gray.900": "#000000", "gray.850": "#0c0c0e", "gray.800": "#18181b",
        "gray.750": "#5c5c66", "gray.700": "#3a3a42", "gray.600": "#70707a", "gray.500": "#a8a8b2", "gray.450": "#8a8a94",
        "gray.400": "#dcdce2", "gray.300": "#ececf0", "gray.200": "#ffffff", "gray.100": "#ffffff",
        "blue.400": "#8fbcff", "red.400": "#ffa0a0",
    ];
}

/// Theme `text` with the high contrast palette.
string highContrast(string text)
{
    string r;
    foreach (string line; text.lineSplitter)
    {
        ptrdiff_t eq = line.indexOf('=');
        if (eq > 0)
            if (const(string) *color = line[0 .. eq].strip in contrastPalette)
                line = line[0 .. eq].strip ~ " = " ~ *color;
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

// Text stays readable on every background it is drawn on: 4.5 to 1 by WCAG AA, 7 to 1 by AAA in high contrast.
unittest
{
    import std.algorithm.comparison : max, min;
    import std.math : pow;

    /// Colour `name` in the palette of `theme`, as "#rrggbb".
    string named(string theme, string name)
    {
        foreach (string line; theme.lineSplitter)
        {
            ptrdiff_t eq = line.indexOf('=');
            if (eq > 0 && line[0 .. eq].strip == name)
                return line[eq + 1 .. $].strip;
        }
        assert(false, name);
    }
    /// Relative luminance of `color`.
    double luminance(string color)
    {
        double part(size_t at)
        {
            double v = color[at .. at + 2].to!int(16) / 255.0;
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4);
        }
        return 0.2126 * part(1) + 0.7152 * part(3) + 0.0722 * part(5);
    }

    /// Contrast of palette colours `one` and `other` in `theme`.
    double contrast(string theme, string one, string other)
    {
        double a = luminance(named(theme, one)), b = luminance(named(theme, other));
        return (max(a, b) + 0.05) / (min(a, b) + 0.05);
    }

    string plain = import("vrcd.theme");
    foreach (bool high; [false, true])
    {
        string theme = high ? highContrast(plain) : plain;
        foreach (string text; ["gray.400", "gray.300", "gray.200", "gray.100", "blue.400", "red.400"])
            foreach (string under; ["gray.950", "gray.900", "gray.850", "gray.800"])
            {
                double ratio = contrast(theme, text, under);
                assert(ratio >= (high ? 7 : 4.5), format("%s on %s: %.2f", text, under, ratio));
            }
        // Blue buttons, at rest, hovered and pressed.
        foreach (string fill; ["blue.600", "blue.650", "blue.700"])
            assert(contrast(theme, "white", fill) >= 4.5, fill);
        // Outlines of text boxes, 3 to 1 as graphics.
        foreach (string under; ["gray.950", "gray.900", "gray.850", "gray.800"])
            assert(contrast(theme, "gray.450", under) >= 3, under);
    }
}
