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
| GTK 4 | Modal `GtkAlertDialog` and public popup calls on flat `GtkMenuButton` action models. Opt-in `GtkColorDialog`. | Custom `GtkDialog`, custom popovers, and internally bound pointer-driven popup paths. |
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
Font and print setup remain separate operations. Font forwarding needs a face
that the Linux renderer resolves exactly. Print setup still needs an AppKit
settings exchange before the app generates the job.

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
