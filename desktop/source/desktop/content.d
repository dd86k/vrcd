/// STUFF tab content: vrcd-server's listings parsed, uploads checked before they
/// go out, and pictures saved under a readable name.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.content;

import std.file : exists, mkdirRecurse, write;
import std.format : format;
import std.json;
import std.path : buildPath;

import desktop.state : ContentFile, INV_SECTIONS, InvSection, InventoryEntry, PrintEntry, invSectionExclusiveType;

/// Files asked for per page. A full page means more may follow.
enum int FILES_PAGE = 60;

/// One `files` reply.
struct FilesPage
{
    InvSection section;  /// section its tag names
    string error;        /// why the listing failed, or empty
    long offset;         /// where the page starts, 0 replaces the list
    ContentFile[] files; /// files with a usable version
    bool more;           /// page was full
}

/// `files` reply `msg` into `page`, false when its tag names no section.
bool parseFilesReply(ref const(JSONValue) msg, out FilesPage page)
{
    string tag;
    if (const(JSONValue)* v = "tag" in msg)
        tag = v.str;
    if (sectionOfTag(tag, page.section) == false)
        return false;
    if (const(JSONValue)* v = "error" in msg)
    {
        page.error = v.str;
        return true;
    }
    if (const(JSONValue)* v = "offset" in msg)
        page.offset = v.integer;
    long count;
    if (const(JSONValue)* v = "count" in msg)
        count = v.integer;
    page.more = count >= FILES_PAGE;
    if (const(JSONValue)* files = "files" in msg)
    {
        foreach (ref const(JSONValue) f; files.array)
        {
            ContentFile entry;
            if (const(JSONValue)* v = "id" in f)
                entry.fileId = v.str;
            if (const(JSONValue)* v = "name" in f)
                entry.name = v.str;
            if (const(JSONValue)* v = "version" in f)
                entry.fileVersion = v.integer;
            if (const(JSONValue)* v = "mimeType" in f)
                entry.mimeType = v.str;
            if (entry.fileId.length > 0 && entry.fileVersion > 0)
                page.files ~= entry;
        }
    }
    return true;
}

/// Prints in `prints` reply `msg`, or none with `error` set when the listing failed.
PrintEntry[] parsePrintsReply(ref const(JSONValue) msg, out string error)
{
    if (const(JSONValue)* v = "error" in msg)
    {
        error = v.str;
        return null;
    }
    PrintEntry[] list;
    if (const(JSONValue)* prints = "prints" in msg)
    {
        foreach (ref const(JSONValue) p; prints.array)
        {
            PrintEntry entry;
            if (const(JSONValue)* v = "id" in p)
                entry.printId = v.str;
            if (const(JSONValue)* v = "file_id" in p)
                entry.fileId = v.str;
            if (const(JSONValue)* v = "file_version" in p)
                entry.fileVersion = v.integer;
            if (const(JSONValue)* v = "note" in p)
                entry.note = v.str;
            if (const(JSONValue)* v = "worldName" in p)
                entry.worldName = v.str;
            if (const(JSONValue)* v = "timestamp" in p)
                entry.timestamp = v.str;
            else if (const(JSONValue)* v = "createdAt" in p)
                entry.timestamp = v.str;
            if (entry.printId.length > 0)
                list ~= entry;
        }
    }
    return list;
}

/// One `inventory` reply.
struct InventoryPage
{
    InvSection section;      /// items, or the sticker or emoji section whose second group it fills
    bool exclusive;          /// fills a second group rather than the items
    string error;            /// why the listing failed, or empty
    long total;              /// items VRChat counts
    InventoryEntry[] items;  /// entries listed
}

/// `inventory` reply `msg`. The filter it echoes says which section asked.
InventoryPage parseInventoryReply(ref const(JSONValue) msg)
{
    InventoryPage page;
    page.section = InvSection.items;
    string types;
    if (const(JSONValue)* v = "types" in msg)
        if (v.type == JSONType.string)
            types = v.str;
    foreach (InvSection s; [InvSection.stickers, InvSection.emoji])
        if (types.length > 0 && types == invSectionExclusiveType(s))
        {
            page.section = s;
            page.exclusive = true;
        }
    if (const(JSONValue)* v = "error" in msg)
    {
        page.error = v.str;
        return page;
    }
    if (const(JSONValue)* v = "total_count" in msg)
        page.total = v.integer;
    if (const(JSONValue)* items = "items" in msg)
    {
        foreach (ref const(JSONValue) it; items.array)
        {
            InventoryEntry entry;
            if (const(JSONValue)* v = "id" in it)
                entry.id = v.str;
            if (const(JSONValue)* v = "name" in it)
                entry.name = v.str;
            if (const(JSONValue)* v = "description" in it)
                entry.description = v.str;
            if (const(JSONValue)* v = "itemType" in it)
                entry.itemType = v.str;
            if (const(JSONValue)* v = "itemTypeLabel" in it)
                entry.itemTypeLabel = v.str;
            if (const(JSONValue)* v = "equipSlot" in it)
                entry.equipSlot = v.str;
            if (const(JSONValue)* v = "flags" in it)
                if (v.type == JSONType.array)
                    foreach (ref const(JSONValue) f; v.array)
                        if (f.type == JSONType.string)
                            entry.flags ~= f.str;
            if (const(JSONValue)* v = "isArchived" in it)
                entry.archived = v.type == JSONType.true_;
            if (const(JSONValue)* v = "image_file_id" in it)
                entry.imageFileId = v.str;
            if (const(JSONValue)* v = "image_version" in it)
                entry.imageVersion = v.integer;
            if (entry.id.length > 0)
                page.items ~= entry;
        }
    }
    return page;
}

// The echoed filter picks the section, and an error leaves the list empty.
unittest
{
    JSONValue m = parseJSON(`{"types":"emoji","total_count":1,"items":[{"id":"inv_a","name":"A",
        "flags":["equippable",3],"image_file_id":"file_a","image_version":2}]}`);
    InventoryPage p = parseInventoryReply(m);
    assert(p.exclusive && p.section == InvSection.emoji && p.items.length == 1);
    assert(p.items[0].flags == ["equippable"] && p.items[0].imageVersion == 2);
    m = parseJSON(`{"error":"nope"}`);
    p = parseInventoryReply(m);
    assert(p.exclusive == false && p.section == InvSection.items && p.error == "nope" && p.items is null);

    FilesPage f;
    m = parseJSON(`{"tag":"icon","count":1,"files":[{"id":"file_a","version":1},{"id":"file_b","version":0}]}`);
    assert(parseFilesReply(m, f) && f.section == InvSection.icons && f.files.length == 1 && f.more == false);
    m = parseJSON(`{"tag":"hats"}`);
    assert(parseFilesReply(m, f) == false);
}

/// Section of files-API tag `tag` into `section`, false for none.
private bool sectionOfTag(string tag, out InvSection section)
{
    switch (tag)
    {
    case "gallery": section = InvSection.gallery; return true;
    case "icon":    section = InvSection.icons;   return true;
    case "sticker": section = InvSection.stickers; return true;
    case "emoji":   section = InvSection.emoji;   return true;
    default:        return false;
    }
}

/// Section a `content-refresh` event `msg` says changed into `section`, false for none. An inventory refresh
/// naming a sticker or emoji is about the ones VRChat gave out.
bool refreshedSection(ref const(JSONValue) msg, out InvSection section)
{
    string contentType;
    string itemType;
    if (const(JSONValue)* content = "content" in msg)
        if (content.type == JSONType.object)
        {
            if (const(JSONValue)* v = "contentType" in *content)
                if (v.type == JSONType.string)
                    contentType = v.str;
            if (const(JSONValue)* v = "itemType" in *content)
                if (v.type == JSONType.string)
                    itemType = v.str;
        }
    switch (contentType)
    {
    case "print", "prints":
        section = InvSection.prints;
        return true;
    case "inventory":
        switch (itemType)
        {
        case "sticker": section = InvSection.stickers; break;
        case "emoji":   section = InvSection.emoji; break;
        default:        section = InvSection.items;
        }
        return true;
    default:
        return sectionOfTag(contentType, section);
    }
}

// Each kind of refresh lands on its section.
unittest
{
    InvSection s;
    JSONValue m = parseJSON(`{"content":{"contentType":"inventory","itemType":"emoji"}}`);
    assert(refreshedSection(m, s) && s == InvSection.emoji);
    m = parseJSON(`{"content":{"contentType":"inventory","itemType":"drone"}}`);
    assert(refreshedSection(m, s) && s == InvSection.items);
    m = parseJSON(`{"content":{"contentType":"gallery"}}`);
    assert(refreshedSection(m, s) && s == InvSection.gallery);
    m = parseJSON(`{"content":{"contentType":"avatar"}}`);
    assert(refreshedSection(m, s) == false);
}

/// Why VRChat would refuse `data` as an upload to `section`, or null. PNG only, 10MB and 2000x2000 at most,
/// square for stickers and emoji. The server checks the same, this only spares sending megabytes to be refused.
string uploadProblem(const(ubyte)[] data, InvSection section)
{
    static immutable ubyte[8] pngSignature = [0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A];

    if (data.length > 10 * 1024 * 1024)
        return "File too large (max 10MB)";
    if (data.length < 24 || data[0 .. 8] != pngSignature)
        return "Not a PNG file (VRChat only accepts PNG)";
    // IHDR is always the first chunk.
    uint width = (data[16] << 24) | (data[17] << 16) | (data[18] << 8) | data[19];
    uint height = (data[20] << 24) | (data[21] << 16) | (data[22] << 8) | data[23];
    if (width == 0 || height == 0 || width > 2000 || height > 2000)
        return format("Image is %dx%d (max 2000x2000)", width, height);
    if ((section == InvSection.stickers || section == InvSection.emoji) && width != height)
        return "Stickers and emoji must be square";
    return null;
}

// Size and shape follow the section.
unittest
{
    ubyte[24] png = [0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 'I', 'H', 'D', 'R',
        0, 0, 1, 0, 0, 0, 0, 128];
    assert(uploadProblem(png, InvSection.gallery) is null);
    assert(uploadProblem(png, InvSection.emoji) == "Stickers and emoji must be square");
    assert(uploadProblem(png[0 .. 8], InvSection.gallery) !is null);
}

/// Writes `data` into `dir` named after `name`, or `fallback` when nothing of it is usable, returning the path
/// written. Saving the same picture twice keeps both copies. Throws when it cannot be written.
string saveImageAs(const(ubyte)[] data, const(char)[] name, string fallback, string dir)
{
    mkdirRecurse(dir);
    string base = safeFileName(name, fallback);
    string ext = imageExtension(data);
    string path = buildPath(dir, base ~ ext);
    for (int n = 2; exists(path) && n < 1000; ++n)
        path = buildPath(dir, format("%s-%d%s", base, n, ext));
    write(path, data);
    return path;
}

/// File extension for encoded image bytes, dot included, ".bin" when they are no known format.
private string imageExtension(const(ubyte)[] data)
{
    static immutable ubyte[8] pngMagic = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    if (data.length >= 8 && data[0 .. 8] == pngMagic)
        return ".png";
    if (data.length >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF)
        return ".jpg";
    if (data.length >= 4 && data[0 .. 4] == cast(const(ubyte)[]) "GIF8")
        return ".gif";
    if (data.length >= 12 && data[0 .. 4] == cast(const(ubyte)[]) "RIFF"
        && data[8 .. 12] == cast(const(ubyte)[]) "WEBP")
        return ".webp";
    return ".bin";
}

/// `name` as a file name: anything but letters, digits, dots, dashes and underscores collapsed into one
/// underscore, trimmed and cut to 64, or `fallback` when nothing usable is left. A display name can hold a
/// slash, and on Windows a colon or a quote.
private string safeFileName(const(char)[] name, string fallback)
{
    import std.ascii : isAlphaNum;

    char[] buf;
    foreach (char c; name)
    {
        if (buf.length >= 64)
            break;
        if (isAlphaNum(c) || c == '.' || c == '-' || c == '_')
            buf ~= c;
        else if (buf.length > 0 && buf[$ - 1] != '_')
            buf ~= '_';
    }
    while (buf.length > 0 && (buf[0] == '.' || buf[0] == '_'))
        buf = buf[1 .. $];
    while (buf.length > 0 && (buf[$ - 1] == '.' || buf[$ - 1] == '_'))
        buf = buf[0 .. $ - 1];

    return buf.length > 0 ? buf.idup : fallback;
}

unittest
{
    assert(imageExtension(cast(const(ubyte)[])"\x89PNG\r\n\x1a\n....") == ".png");
    assert(imageExtension(cast(const(ubyte)[])"\xff\xd8\xff\xe0") == ".jpg");
    assert(imageExtension(cast(const(ubyte)[])"GIF89a") == ".gif");
    assert(imageExtension(cast(const(ubyte)[])"RIFF____WEBPVP8 ") == ".webp");
    assert(imageExtension(cast(const(ubyte)[])"nope") == ".bin");
    assert(imageExtension(null) == ".bin");

    assert(safeFileName("My Sticker", "fb") == "My_Sticker");
    assert(safeFileName("a/b:c", "fb") == "a_b_c");
    assert(safeFileName("...", "fb") == "fb");
    assert(safeFileName("", "fb") == "fb");
    assert(safeFileName("ふわふわ", "fb") == "fb");
}
