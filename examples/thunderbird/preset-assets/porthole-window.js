// The Porthole viewer supplies the window chrome.
pref("mail.tabs.drawInTitlebar", false, locked);

pref("general.config.obscure_value", 0);
pref("general.config.filename", "porthole-thunderbird.cfg");
pref("general.config.sandbox_enabled", false);

// Command is Thunderbird's accelerator, as on a Mac: the viewer sends Command as Meta, and
// Ctrl reaches the app as Control. Menus and hints then name Command shortcuts.
pref("ui.key.accelKey", 224);
