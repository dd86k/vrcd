/// What a person may write about themselves on a VRChat profile, and how it
/// is checked. Shared so the front-ends' editors refuse what vrcd-server would.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module vrcd.profilefields;

import std.string : toUpper;

/// VRChat's limits on the fields a person writes about themselves. Checked
/// before the call rather than after, so a bio one character too long costs no
/// VRChat call and comes back as a sentence rather than an HTTP code. Counted
/// in code points: VRChat counts characters.
enum size_t PROFILE_BIO_MAX = 512;
/// ditto
enum size_t PROFILE_PRONOUNS_MAX = 32;
/// ditto
enum size_t PROFILE_LINKS_MAX = 3;
/// ditto
enum size_t PROFILE_LANGUAGES_MAX = 3;

/// Longest private note on another user VRChat takes, in code points.
enum size_t PROFILE_NOTE_MAX = 256;

/// Whether this is a language code VRChat would take as a `language_` tag.
///
/// The shape is checked, not the membership. VRChat's list is ISO 639-3 plus a
/// few of its own, it grows, and a hard-coded copy of it here would refuse a
/// language the game itself offers -- while a code VRChat does not know comes
/// back from the tag call with VRChat's own words for it, which is a better
/// answer than this file could invent.
bool isLanguageCode(string code)
{
    if (code.length < 2 || code.length > 8)
        return false;

    foreach (char c; code)
    {
        if (c < 'a' || c > 'z')
            return false;
    }
    return true;
}

/// Whether this may be pinned under a bio as a link.
///
/// The front-ends put these in an anchor, so the scheme is the check that
/// matters: `javascript:` in an `href` is script, not a link, and a profile is
/// read by other people. VRChat shows anything it was given, so this is one of
/// those rules each side has to apply for itself.
bool isProfileLink(string url)
{
    import std.string : icmp;

    // Long enough to hold a real one; past this it is not a link somebody
    // typed. VRChat's own editor stops at a thousand characters.
    if (url.length < 8 || url.length > 1000)
        return false;

    foreach (char c; url)
    {
        // A control character in an href is either a mistake or an attempt to
        // hide the scheme from a check like this one.
        if (c < 0x20 || c == 0x7f)
            return false;
    }

    return icmp(url[0 .. 7], "http://") == 0 || icmp(url[0 .. 8], "https://") == 0;
}

unittest
{
    assert(isLanguageCode("eng"));
    assert(isLanguageCode("tok"));
    // Two letters is a real shape (VRChat carries a few), eight is the ceiling.
    assert(isLanguageCode("zh"));
    assert(isLanguageCode("e") == false);
    assert(isLanguageCode("") == false);
    // Nothing that could add a second tag or climb out of the tag name.
    assert(isLanguageCode("ENG") == false);
    assert(isLanguageCode("en g") == false);
    assert(isLanguageCode("system_trust_veteran") == false);
}

unittest
{
    assert(isProfileLink("https://example.invalid/x"));
    assert(isProfileLink("HTTP://example.invalid"));
    // The one this exists for: an href that is script rather than a link.
    assert(isProfileLink("javascript:alert(1)") == false);
    assert(isProfileLink("data:text/html,<script>") == false);
    // And the same thing with the scheme broken up to get past the check.
    assert(isProfileLink("java\nscript:alert(1)") == false);
    assert(isProfileLink("example.invalid") == false);
    assert(isProfileLink("") == false);
}


/// A language VRChat tags a profile with, by ISO 639-3 code.
struct Language
{
    string code; /// tag suffix, `eng` for `language_eng`
    string name; /// English name
}

/// Languages named by the front-ends, the same list the web front-end has. Others keep their code.
immutable Language[] knownLanguages = [
    Language("eng", "English"), Language("jpn", "Japanese"), Language("kor", "Korean"),
    Language("zho", "Chinese"), Language("cmn", "Chinese"), Language("spa", "Spanish"),
    Language("por", "Portuguese"), Language("fra", "French"), Language("deu", "German"),
    Language("rus", "Russian"), Language("ita", "Italian"), Language("nld", "Dutch"),
    Language("pol", "Polish"), Language("swe", "Swedish"), Language("dan", "Danish"),
    Language("nor", "Norwegian"), Language("fin", "Finnish"), Language("ces", "Czech"),
    Language("tur", "Turkish"), Language("ara", "Arabic"), Language("tha", "Thai"),
    Language("vie", "Vietnamese"), Language("ind", "Indonesian"), Language("ukr", "Ukrainian"),
    Language("hun", "Hungarian"), Language("ron", "Romanian"), Language("heb", "Hebrew"),
    Language("hin", "Hindi"), Language("fil", "Filipino"), Language("ell", "Greek"),
    Language("tok", "Toki Pona"),
];

/// Name of language `code`, or the code in capitals when it is not known.
string languageName(string code)
{
    foreach (ref immutable(Language) l; knownLanguages)
        if (l.code == code)
            return l.name;
    return toUpper(code);
}

unittest
{
    assert(languageName("eng") == "English");
    assert(languageName("xyz") == "XYZ");
    foreach (ref immutable(Language) l; knownLanguages)
        assert(isLanguageCode(l.code));
}
