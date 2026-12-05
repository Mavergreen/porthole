# CLion live menus

The Porthole CLion preset builds the plugin against the downloaded IDE and
starts it by default. The viewer uses static menus if the plugin is unavailable.

To build the plugin separately, use a JDK that can read the IDE's bundled classes.

```sh
examples/clion.assets/jetbrains-menu/build.sh /path/to/extracted/clion /tmp/clion-menu-build
```

The build runs the wire contract test and writes the plugin directory at
`/tmp/clion-menu-build/PortholeNativeMenus`. Copy that directory to the
CLion user's plugins directory in the trial container. Set
`PORTHOLE_JETBRAINS_MENU_SOCKET=/run/user/1000/porthole-menu.sock` for the
CLion process and restart it. The Porthole viewer connects through its existing
menu relay. Run only one menu producer on that socket.

The Mac menu bar follows the JetBrains MainMenu action groups. Submenus refresh
from the current IDE context when opened. File → Open uses Command-O, Preferences
sits in the Mac application menu, and Close Editor uses Command-W when an editor
is available. The plugin hides recognized Linux menu controls after the viewer
acknowledges the menu and restores them on disconnect. Older viewers and
unsupported JetBrains layouts retain their fallback menus.

The CLion preset exposes the IDE’s bundled Mac keymap. When a compatible
viewer presents the live menus, the plugin switches a stock Linux keymap
to the Mac keymap and reports when it is active. A custom keymap stays
selected. A temporary switch is reverted when that viewer disconnects.
