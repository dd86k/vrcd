/// Pictures kept on disk as VRChat sent them, by cache key, so a restart does not fetch them again through
/// vrcd-server.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.imagedisk;

import std.algorithm.searching : all;
import std.ascii : isAlphaNum;
import std.file : exists, mkdirRecurse, read, rename, write;
import std.path : buildPath;

import ddlogger;

/// Folder of kept pictures. Keeps nothing until opened.
struct ImageDisk
{
    private string dir; /// folder, empty when nothing is kept

    /// Keeps pictures under `folder`, created when missing. Keeps nothing when it cannot be.
    void open(string folder)
    {
        try
        {
            mkdirRecurse(folder);
            dir = folder;
        }
        catch (Exception ex)
            logWarning("images: cache %s: %s", folder, ex.msg);
    }

    /// Bytes kept under `key`, or null.
    ubyte[] load(string key)
    {
        string path = pathOf(key);
        if (path is null || exists(path) == false)
            return null;
        try
            return cast(ubyte[]) read(path);
        catch (Exception ex)
        {
            logWarning("images: cache %s: %s", key, ex.msg);
            return null;
        }
    }

    /// Keeps `data` under `key`, written beside it and moved into place so a reader never sees half a file.
    void store(string key, const(ubyte)[] data)
    {
        string path = pathOf(key);
        if (path is null)
            return;
        string tmp = path ~ ".tmp";
        try
        {
            write(tmp, data);
            rename(tmp, path);
        }
        catch (Exception ex)
            logWarning("images: cache %s: %s", key, ex.msg);
    }

    /// File of `key`, or null when nothing is kept or the key is not a plain file name.
    private string pathOf(string key)
    {
        if (dir.length == 0 || key.length == 0 || key[0] == '.')
            return null;
        // Keys come from what vrcd-server names, so nothing that could leave the folder.
        if (key.all!(c => c.isAlphaNum || c == '_' || c == '-' || c == '.') == false)
            return null;
        return buildPath(dir, key);
    }
}

// Kept bytes come back, odd keys are refused, and a closed store keeps nothing.
unittest
{
    import std.file : rmdirRecurse, tempDir;
    import std.process : thisProcessID;
    import std.conv : to;

    string folder = buildPath(tempDir, "vrcd-imagedisk-" ~ thisProcessID.to!string);
    scope (exit)
        if (exists(folder))
            rmdirRecurse(folder);

    ImageDisk closed;
    closed.store("file_a.1.128", [1, 2]);
    assert(closed.load("file_a.1.128") is null);

    ImageDisk d;
    d.open(folder);
    assert(d.load("file_a.1.128") is null);
    d.store("file_a.1.128", [1, 2, 3]);
    assert(d.load("file_a.1.128") == [1, 2, 3]);
    assert(exists(buildPath(folder, "file_a.1.128.tmp")) == false);
    d.store("../x.1.0", [1]);
    d.store(".hidden", [1]);
    d.store("a/b", [1]);
    assert(d.load("../x.1.0") is null && d.load(".hidden") is null && d.load("a/b") is null);
}
