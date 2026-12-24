/// Profile pictures: the image cache the link fills, the circle they are cut to, and the initials disc drawn
/// until they land.
///
/// A friend with no picture and one whose picture is still on its way both get the disc. Hue and initials
/// follow the web front-end's.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.faces;

import std.algorithm.comparison : clamp, max, min;
import std.format : format;
import std.math : abs, fmod, sqrt;
import std.uni : toUpper;
import std.utf : byWchar, codeLength;

import dentrite.containers;
import dentrite.geom : Color, Point, Rect, Size;
import dentrite.image : Image;
import dentrite.node : Constraints, Node, PaintContext;
import dentrite.signals : effect;
import dentrite.widgets.image : Fit, imageView;
import dentrite.widgets.label : Label, label;

import desktop.access : Unspoken;

/// Thumbnail asked for behind a roster row.
enum int ROW_FACE_SIZE = 128;

/// Thumbnail asked for behind a pane header.
enum int PANE_FACE_SIZE = 256;

/// Cache key of a thumbnail: file, version and size, which never change what they point at.
string faceKey(string fileId, long fileVersion, int size)
{
    return format("%s.%d.%d", fileId, fileVersion, size);
}

/// Pictures by `faceKey`, cut to a circle as they land. Failures are kept, or a picture VRChat refuses would
/// be asked for on every redraw.
struct FaceCache
{
    private Image[string] ready;   /// cut pictures
    private bool[string] failed;   /// refused or undecodable
    private int[string] waiting;   /// asked for, by the side in pixels they are cut to

    /// Picture under `key`, or null with `fetch` set when it should be asked for, cut to `px` once it lands.
    Image lookup(string key, int px, out bool fetch)
    {
        if (Image* i = key in ready)
            return *i;
        if (key in failed || key in waiting)
            return null;
        waiting[key] = px;
        fetch = true;
        return null;
    }

    /// True if `key` was asked for and has no answer yet.
    bool isWaiting(string key) const
    {
        return (key in waiting) !is null;
    }

    /// Keeps `img` cut to the size `key` was asked at, or whole when that is 0, true if anything waited on it.
    bool store(string key, const Image img)
    {
        int* px = key in waiting;
        if (px is null)
            return false;
        ready[key] = *px > 0 ? faceCut(img, *px) : Image.fromPremultiplied(img.pixels, img.width, img.height);
        waiting.remove(key);
        return true;
    }

    /// Remembers that `key` cannot be had, true if anything waited on it.
    bool storeFailure(string key)
    {
        if (waiting.remove(key) == false)
            return false;
        failed[key] = true;
        return true;
    }

    /// Forgets that `key` was asked for, so it is asked for again.
    void forget(string key)
    {
        waiting.remove(key);
    }

    /// Forgets `key` whatever came of it, so the memory goes and it is asked for again.
    void evict(string key)
    {
        ready.remove(key);
        failed.remove(key);
        waiting.remove(key);
    }

    /// Forgets what was asked for and not answered, so it is asked for again.
    void dropUnresolved()
    {
        waiting = null;
    }

    /// Forgets the failures, which belong to the server that gave them.
    void dropFailures()
    {
        failed = null;
    }
}

// A picture is asked for once, lands cut to the size it was asked at or whole at 0, and a failure is not asked
// again.
unittest
{
    FaceCache c;
    bool fetch;
    assert(c.lookup("a", 8, fetch) is null && fetch);
    assert(c.lookup("a", 8, fetch) is null && fetch == false, "already asked");
    assert(c.store("b", new Image(4, 4)) == false, "nobody asked");
    assert(c.store("a", new Image(32, 16)));
    Image got = c.lookup("a", 8, fetch);
    assert(got && got.width == 8 && got.height == 8 && fetch == false);
    assert(c.lookup("w", 0, fetch) is null && c.store("w", new Image(6, 2)));
    assert(c.lookup("w", 0, fetch).width == 6, "kept whole");

    assert(c.lookup("x", 8, fetch) is null && fetch);
    assert(c.storeFailure("x"));
    assert(c.lookup("x", 8, fetch) is null && fetch == false, "failure kept");
    c.dropFailures();
    assert(c.lookup("x", 8, fetch) is null && fetch);
    c.dropUnresolved();
    assert(c.isWaiting("x") == false && c.store("x", new Image(4, 4)) == false);
}

/// The middle square of `src` scaled to `px` by `px`, averaged over each covered block, outside the inscribed
/// circle cleared with a smooth edge. Done once on landing, since the renderer samples bilinearly and a
/// 256 pixel picture drawn at 44 would shimmer.
Image faceCut(const Image src, int px)
{
    Image cut = new Image(px, px);
    int side = min(src.width, src.height);
    if (side <= 0 || px <= 0)
        return cut;
    int x0 = (src.width - side) / 2;
    int y0 = (src.height - side) / 2;
    float r = px / 2.0f;
    foreach (int y; 0 .. px)
    {
        int sy0 = y * side / px;
        int sy1 = max(sy0 + 1, (y + 1) * side / px);
        foreach (int x; 0 .. px)
        {
            float dx = x + 0.5f - r;
            float dy = y + 0.5f - r;
            float cover = clamp(r - sqrt(dx * dx + dy * dy) + 0.5f, 0.0f, 1.0f);
            if (cover <= 0)
                continue;
            int sx0 = x * side / px;
            int sx1 = max(sx0 + 1, (x + 1) * side / px);
            uint[4] sum;
            foreach (int sy; sy0 .. sy1)
                foreach (int sx; sx0 .. sx1)
                {
                    size_t i = (cast(size_t)(y0 + sy) * src.width + x0 + sx) * 4;
                    foreach (size_t ch; 0 .. 4)
                        sum[ch] += src.pixels[i + ch];
                }
            uint n = (sy1 - sy0) * (sx1 - sx0);
            size_t o = (cast(size_t) y * px + x) * 4;
            // Premultiplied, so every channel scales with the edge.
            foreach (size_t ch; 0 .. 4)
                cut.pixels[o + ch] = cast(ubyte)(sum[ch] * cover / n + 0.5f);
        }
    }
    return cut;
}

// The middle square is kept, averaged down, and the corners are cleared.
unittest
{
    Image src = new Image(6, 4);
    foreach (int y; 0 .. 4)
        foreach (int x; 0 .. 6)
        {
            ubyte v = x == 0 || x == 5 ? 0 : 200;
            src.pixels[(y * 6 + x) * 4 .. (y * 6 + x) * 4 + 4] = [v, v, v, 255];
        }
    Image c = faceCut(src, 2);
    assert(c.width == 2 && c.height == 2);
    Image big = faceCut(src, 20);
    ubyte[] mid = big.pixels[(10 * 20 + 10) * 4 .. (10 * 20 + 10) * 4 + 4];
    assert(mid == [200, 200, 200, 255], "the side columns are cropped off");
    assert(big.pixels[3] == 0, "corner cleared");
    assert(faceCut(new Image(0, 0), 4).pixels == new ubyte[64]);
}

/// Hash of `text` the way the web front-end takes it: FNV-1a over UTF-16 units, with JavaScript's signed XOR
/// and double multiply, so a friend wears the same colour in both.
uint faceHash(string text)
{
    uint h = 2_166_136_261;
    foreach (wchar c; text.byWchar)
    {
        int x = cast(int) h ^ c;
        double p = cast(double) x * 16_777_619.0;
        h = cast(uint) cast(long) p;
    }
    return h;
}

// Same numbers as app.js gives.
unittest
{
    assert(faceHash("a") == 3_826_002_220);
    assert(faceHash("Aster") == 4_061_351_776);
    assert(faceHash("Bramble") == 680_095_227);
    assert(faceHash("Zoë ✨") == 1_894_506_224);
}

/// Disc colour for `name`: its hue at the web front-end's saturation and lightness.
Color faceColor(string name)
{
    return hsl(faceHash(name) % 360, 0.55f, 0.62f);
}

/// Opaque colour of hue `h` in degrees, saturation `s` and lightness `l` from 0 to 1.
private Color hsl(float h, float s, float l)
{
    float c = (1 - abs(2 * l - 1)) * s;
    float hp = h / 60;
    float x = c * (1 - abs(fmod(hp, 2) - 1));
    float[3] rgb;
    final switch (cast(int) hp % 6)
    {
    case 0: rgb = [c, x, 0]; break;
    case 1: rgb = [x, c, 0]; break;
    case 2: rgb = [0, c, x]; break;
    case 3: rgb = [0, x, c]; break;
    case 4: rgb = [x, 0, c]; break;
    case 5: rgb = [c, 0, x]; break;
    }
    float m = l - c / 2;
    ubyte at(size_t i)
    {
        return cast(ubyte) clamp((rgb[i] + m) * 255 + 0.5f, 0, 255);
    }
    return Color(at(0), at(1), at(2), 255);
}

// Primaries land where they should.
unittest
{
    assert(hsl(0, 1, 0.5f) == Color(255, 0, 0, 255));
    assert(hsl(120, 1, 0.5f) == Color(0, 255, 0, 255));
    assert(hsl(240, 1, 0.5f) == Color(0, 0, 255, 255));
    assert(hsl(0, 0, 1) == Color(255, 255, 255, 255));
}

/// First two characters of `name`, upper-cased.
string initials(string name)
{
    size_t end;
    size_t n;
    foreach (size_t i, dchar c; name)
    {
        if (n++ == 2)
            break;
        end = i + codeLength!char(c);
    }
    return toUpper(name[0 .. end]);
}

// Two characters, whatever their width.
unittest
{
    assert(initials("aster") == "AS");
    assert(initials("é") == "É");
    assert(initials("zoë") == "ZO");
    assert(initials("ëx✨") == "ËX");
    assert(initials("") == "");
}

/// Filled circle as large as it is laid out.
private final class Disc : Node
{
    Color fill; /// circle colour

    /// The size it is given, nothing when loose.
    protected override Size performLayout(Constraints c)
    {
        return c.constrain(Size(0, 0));
    }

    /// The circle.
    override void paint(ref PaintContext ctx, Point origin)
    {
        float d = min(size.w, size.h);
        ctx.list.rect(Rect(origin.x, origin.y, d, d), fill, d / 2);
    }
}

/// What a face shows.
struct FaceLook
{
    bool shown;  /// false leaves the slot empty, as wide as a face
    string name; /// whose initials and colour
    Image image; /// picture over the disc, or null
}

/// Face of side `side` following `look`: the picture, or an initials disc in text style `variant` until it lands.
Node faceView(float side, string variant, FaceLook delegate() look)
{
    Disc disc = new Disc;
    Label letters = label(() => look().image ? "" : initials(look().name), variant);
    Node face = sized(w: side, h: side)(stack(x: CrossAlign.center, y: CrossAlign.center)(
        sized(w: side, h: side)(disc),
        letters,
        sized(w: side, h: side)(imageView(() => look().image, Fit.fill)),
    ));
    Node slot = column()();
    bool showing;
    effect(() {
        FaceLook l = look();
        // Gone once the picture lands, or its soft edge shows a ring of it.
        Color c = l.image ? Color.init : faceColor(l.name);
        if (c != disc.fill)
        {
            disc.fill = c;
            disc.markNeedsPaint();
        }
        if (l.shown != showing)
        {
            showing = l.shown;
            slot.setChildren(showing ? [face] : null);
        }
    });
    // The name is beside a face, and its initials would be read out before it.
    return new Unspoken(sized(w: side)(slot));
}
