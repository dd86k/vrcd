/// Tray icon: show the window, quit.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.tray;

import ddlogger;
import dentrite.host : Host;
import dentrite.image : Image;
import dentrite.tray : Tray, tray;
import dentrite.widgets.menu : menuItem, menuSeparator;

/// Tray icon on `h` showing `icon`, its menu showing the window and quitting. While it shows, closing the window
/// hides it. Null when the system has no tray.
Tray startTray(Host h, Image icon)
{
    // NOTE: A fixed label, the tray only follows a changed one in a frame and none is drawn while hidden.
    Tray t = h.tray(icon: icon, tooltip: "vrcd")(menuItem("&Show vrcd", () { h.visible = true; }), menuSeparator(),
        menuItem("&Quit", () { h.running = false; }));
    if (t is null)
    {
        logWarning("Tray icon unavailable, closing the window quits");
        return null;
    }
    h.onCloseRequest = () {
        h.visible = false;
        return false;
    };
    logInfo("Tray icon created");
    return t;
}

// Closing hides to the tray, the first entry brings the window back, the last quits.
unittest
{
    import dentrite.backend.software : SoftwareRenderer;
    import dentrite.headless : HeadlessPlatform, HeadlessTray;
    import dentrite.platform : Event, EventKind, WindowOptions;
    import desktop.fonts : findFonts;

    WindowOptions o;
    o.fonts = findFonts(null).slots;
    HeadlessPlatform p = new HeadlessPlatform(200, 100);
    Host h = new Host(p, new SoftwareRenderer, o);
    scope (exit)
        h.close();
    assert(startTray(h, null) !is null);
    HeadlessTray t = p.trays[0];
    assert(t.entries[0].label == "Show vrcd");

    Event close = Event(EventKind.close);
    h.handle(close);
    assert(h.running && h.visible == false);

    t.press(0);
    h.pump();
    assert(h.visible);

    t.press(2);
    h.pump();
    assert(h.running == false);
}
