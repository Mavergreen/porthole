# Native controls on Mavericks

Porthole presents supported Linux dialogs and menus with AppKit. An adapter
describes the operation, controls, and stable action IDs, then applies the result
using the original toolkit API. The viewer or carrier can decline an operation
before showing it. Once delivery is uncertain, the request ends as a cancellation.
File choosers and Finder reveal continue to use the separate file bridge.

## Runtime coverage

The routes below describe the measured entry points. Stock paths include custom
widgets and any arguments the adapter cannot reproduce faithfully.

| Toolkit | Native route | Stock route observed |
| --- | --- | --- |
| GTK 2.24 and GTK 3 | Standard modal `GtkMessageDialog`. Public GTK 3 `GtkComboBoxText` popup calls. | Custom dialog content. Internally bound GTK popup paths can bypass the hook. |
| GTK 4 | Modal `GtkAlertDialog` and public popup calls on flat `GtkMenuButton` action models. Opt-in `GtkColorDialog` and exact-face `GtkFontDialog` selection. | Custom `GtkDialog`, custom popovers, modeless font dialogs, and internally bound pointer-driven popup paths. |
| wxGTK 3.2 | `wxMessageDialog` through GTK 3. | `wxSingleChoiceDialog` uses wx's custom dialog and list control. |
| Qt Widgets 4.8, 5.15 and 6.8 | Standard static `QMessageBox` and supported `QInputDialog` methods. Tested direct widget execution on Qt 4 and 6. Opt-in Qt 6 `QColorDialog::getColor`. | Direct calls through the tested Qt 5 distribution's internally bound vtables, asynchronous `open()`, custom subclasses, and Qt 5 color. |
| Qt Quick 5.15 and 6.8 | The separate Open/Save bridge still supports standard file and folder dialogs. | Stock `MessageDialog` and custom QML controls use their own presentation. |
| KDE Frameworks 5 and 6 | The separate chooser bridge still covers supported KIO file widgets. | `KMessageBox` builds a custom QDialog, including its suppression checkbox. |
| Electron 43.8 and 45.4 | Basic sync and async message boxes, including asynchronous checkbox results. Flat normal and checkbox context menus with an explicit owner. Signal has a checked preset loader. | Styled or custom message boxes, menus with roles or nested items, and presets without a compatible loader. |
| Firefox ESR | The separate portal still handles the standard file chooser. | Web prompts and contextual XUL menus are rendered by Gecko. |
| Swing and IntelliJ API fixture | Stock `JOptionPane` option and input dialogs. Component-owned IntelliJ `Messages.showDialog` API fixture. | Custom AWT and Swing dialogs. A real IDE trial still remains. |
| JavaFX 11 | Standard unowned, application-modal `Alert`, `ChoiceDialog` and `TextInputDialog`. | Custom content, owner-specific dialogs, and application-installed lifecycle handlers. |
| SWT 4.29 | GTK 3 `MessageBox` through the GTK adapter. | GTK 4 uses SWT's own synchronous dialog utility. Selection controls use their original UI. |
| Tk 8.6 and FLTK 1.3 | `tk_messageBox`, FLTK's standard choice and plain-text input APIs. | Other Tk widgets, FLTK passwords, one-shot custom title or icon, and calls that need a distinct close result. |
| Zenity and KDialog | Representable alerts, questions, text, choices, and checklists using existing command return conventions. | Arguments with custom semantics and the vendor command when a native operation is unavailable. |

Set `PORTHOLE_NATIVE_UI=0` in a preset's application environment to bypass
the semantic adapters. Color forwarding additionally requires
`PORTHOLE_NATIVE_UI_COLOR=1`. The AppKit color sheet uses explicit acceptance,
returns sRGB and alpha, and restores the picker's previous state on cancellation.
### Font and print pilots

Enable font forwarding with `PORTHOLE_NATIVE_UI_FONT=1`. If the initial face
is missing from either renderer, GTK keeps its chooser. For a useful shared
set, point `PORTHOLE_NATIVE_UI_FONT_DIR` at an absolute Mac directory containing
font files you can use on both systems. The viewer registers those fonts in
its own process. Linux fontconfig reads the same directory through the managed
Mac share. The sheet shows compatible PostScript faces and previews at the
selected point size. A dedicated directory of shared fonts also adds those
faces to the app's Fontconfig search path for that session. Signal's bundled
typography remains unchanged.

Enable prepared printing with `PORTHOLE_NATIVE_UI_PRINT=1`. A compatible
portal client opens the Mac Print sheet and renders the chosen pages and paper
size. A single-use token pairs its PDF with the Mac's selected printer and
copies. Cancelling the sheet creates no job. The prepared PDF route accepts
jobs up to 8 MiB. The Mac owns copies and collation. Print-to-file, modeless
requests, noncontiguous page ranges, and explicit Linux printer, color or duplex
settings require the stock portal. Once the PDF has been transferred for
printing, a missing acknowledgement cannot safely be retried. Existing Xpra completed-job forwarding is available.

Pass the pilot environment variables to the viewer when launching a freshly
materialized test app with its own container. The print backend is selected
at container creation. Use a fresh test container with the flag unset to
return to GTK. When relaunching a font trial, use the same environment and a
flat directory of shared font files. A launch through Finder need not inherit
environment variables from an earlier terminal launch.

## Carrier and window ownership

The AppKit presenter accepts an opaque owner resolved to an `NSWindow` by
the caller. The direct Mavericks fixture resolves that owner with a local map
and needs no Linux process or server. The current carrier resolves X11 and Xpra
identities at the edge and exchanges requests over D-Bus and Xpra. A native
Linux ABI host can supply a local carrier, a resolver for its managed windows
and an implementation of `PortholePathMapper` for file results. Each toolkit
adapter still needs a supported entry point under that host.

## Verification and release

`build/build-base-image.sh` runs the Xpra carrier, GTK export and GTK 3 alert
cases with isolated runtime state. `tests/base/native_ui_matrix.sh` also accepts
a probe image and a toolkit-specific row. The AppKit tests use Mavericks and the
pinned SDK. Test the viewer and its matching base together before publishing.
Publish the matching Porthole viewer and shared base before updating a dependent
preset such as Signal. Validate legacy Open/Save with the same pair and exercise
an older peer's unavailable path. A Signal trial requires an isolated profile
until the installed app is explicitly selected for testing.

### Application trials

- Signal Desktop 8.37.0 reached its main window with a new unlinked profile.
  A renderer IPC fixture using the packaged Signal timer bridge returned the
  same four-week selection over the generic form protocol and over the legacy
  chooser protocol. Notification Center actions and messaging require a
  linked-profile trial. Signal Desktop 8.37.0 upgraded the test database from
  schema 1870 to 1890, and 8.36.0 rejected the upgraded profile. Signal
  8.36.0 started successfully with the preserved pre-upgrade copy. Quit
  Signal and preserve its entire profile before an upgrade trial.
- Thunderbird 140.16 ESR exported its menu bar and populated the File submenu
  over AT-SPI in an offline profile. After a snapshot refresh, the existing
  View menu ID still opened View. Switching between the main and compose
  windows published the active window's menu. The producer relayed changes
  to Return Receipt and Undo, and replay of those messages through the
  Mavericks AppKit controller updated both native menu items in place.
  The test profile retained Thunderbird's in-window menu.
