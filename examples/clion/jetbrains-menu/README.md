# CLion live menu trial

Build the plugin against the IDE version in the trial with a JDK that can read
its bundled classes.

```sh
examples/clion/jetbrains-menu/build.sh /path/to/extracted/clion /tmp/clion-menu-build
```

The build runs the wire contract test and writes the plugin directory at
`/tmp/clion-menu-build/PortholeNativeMenus`. Copy that directory to the
CLion user's plugins directory in the trial container. Set
`PORTHOLE_JETBRAINS_MENU_SOCKET=/run/user/1000/porthole-menu.sock` for the
CLion process and restart it. The Porthole viewer connects through its existing
menu relay. Run only one menu producer on that socket.

Use one project window in the trial. File → Open uses Command-O,
Preferences is in the Mac application menu, and Close Editor uses Command-W
when an editor is available. Tools → Power Save Mode should reflect the
IDE's checkmark. The trial exposes these four actions as a live menu, with the
regular static menu as a fallback until the plugin connects.
