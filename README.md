# Porthole for Mavericks

When there's a modern app you want to run on Mavericks, but the source code is unavailable and the macOS binary is too far gone for [Drydock](https://github.com/Mavergreen/drydock), what can you do?

Run the Linux version in Docker, that's what!

If you love Mac OS X enough to still be running Mavericks, yuck. That's not the UX you're looking for.

So wrap it up in a little purpose-specific Mac app that makes it feel as native as possible. Kinda like site-specific browsers, but for Linux apps instead of websites. "App-specific viewers", let's say.

Porthole makes those Mac apps for you.

## Example apps

Use the presets in [examples](examples/) to try these apps with the matching
Porthole viewer and Linux base.

| Preset | What to try |
| --- | --- |
| [Thunderbird](examples/thunderbird.conf) | Native menus in the main and Compose windows. Press Option-F to reach the Linux File menu. Fresh Compose profiles start with the Linux menu bar collapsed. |
| [Helium](examples/helium.conf) | Browser shortcuts and menus, explicit web link handoff, and Mac Downloads. |
| [LibreOffice Writer](examples/libreoffice-writer.conf) | The GTK Writer backend, Open and Save panels, and printing. The prepared Mac Print panel is a [pilot](docs/native-ui-coverage.md#font-and-print-pilots). |
| [CLion](examples/clion.conf) | Live JetBrains menus in the Mac menu bar, with supported in-window menus hidden while the bridge is active. Supported Swing and IntelliJ dialogs open on the Mac. |

From the checkout, run the installed engine's materializer and open the
resulting app. For example:

```sh
mkdir -p "$HOME/Applications"
porthole materialize examples/helium.conf --apps-dir "$HOME/Applications"
open "$HOME/Applications/Linux Helium.app"
```

CLion downloads JetBrains' Linux archive on first launch. Its extracted IDE
needs several gigabytes of free Docker VM storage.

## Developing a Porthole preset

The developer commands work with an ELF binary, a Debian package, or an
extracted Linux vendor bundle. They use Python 3.8 or later and LLVM or GNU
`readelf`. Debian inspection also uses `llvm-ar` or `ar`, with `zstd` for
packages that use Zstandard. These tools are needed only for preset development.

```sh
porthole inspect thunderbird.deb --report thunderbird.json
porthole draft-preset thunderbird.json --out thunderbird-review
porthole draft-preset thunderbird.json --out thunderbird-trial \
  --source distro-apt --update float --lifecycle ondemand \
  --port 14974 --profile .thunderbird
```

Inspection reads the artifact without running the application or package
scripts. Its JSON includes hashes, ELF architecture and requirements, launcher
and icon candidates, toolkit evidence, and native UI checks. The draft always
includes a `draft.json` with the proposed values and any decisions still
needed. Once those decisions are resolved, the command also writes a preset
you can review and pass to `porthole materialize`. Use a fresh output directory
on each run. For a vendor tree, choose `--source tarball`, give the reviewed
upstream `--tarball-url`, and supply `--slug`. Use `--tarball-bin` to select a
launcher when vendor metadata leaves that ambiguous.

A static candidate tells you which bridge to try. The corresponding runtime
check tells you what action to exercise. Use a disposable app profile and
record what happened with the viewer and base you tested.

```sh
porthole probe thunderbird.json --scenario open-save
porthole probe thunderbird.json --scenario open-save --observe native \
  --base BASE_IMAGE_ID --viewer VIEWER_BUILD \
  --evidence 'Save As opened a Mac panel and cancel returned to Compose.' \
  --report thunderbird-observed.json
```

Record `linux` when the Linux UI appeared, `adapter-required` when the evidence
shows that a custom path bypasses the supported bridge, or `unreproduced` when
the action could not be exercised. Feed the resulting report into the next
probe or draft to retain the observations. Use `--scope toolkit` for a
fixture result. Only an app observation changes the app check’s status. See the
[native UI coverage matrix](docs/native-ui-coverage.md) for bridge behavior
and limitations by toolkit.

Before calling a preset done, work through the
[new app checklist](docs/new-app-checklist.md): launch, window chrome, menus,
dialogs, audio, camera and operational quality, each with how to check it.


### Run disposable guest checks

Use a local app image built from a reviewed preset. Run `launch` for a mapped
X11 window and `menus` for the Porthole AT-SPI producer's menu snapshot and
submenu response. Each run starts its own non-root container with a fresh
profile, a private display, and networking disabled. The report records the
immutable image ID. For inspected Debian packages, the guest checks the
installed version before starting the app.

```sh
porthole probe inspection.json --scenario launch --image my-app:trial \
  --app-bin /usr/bin/my-app --require-observed --report launch.json
porthole probe launch.json --scenario menus --image my-app:trial \
  --app-bin /usr/bin/my-app --menu-label File --report menus.json
```

Use `--app-arg=VALUE` once for each launcher argument. `--require-observed`
returns a failing exit status after saving the report if the scenario could
not be observed. These results have guest scope. An app can export a menu in
the guest while still needing a separate check of its Mac menu presentation.

## Checking accessibility

`porthole check-a11y <app>` reports how well VoiceOver can use a running Porthole app, without
recording any names or text. The app's preset needs `ACCESSIBILITY=yes`, and its image must be
current (`porthole up --rebuild`). The terminal needs Accessibility permission. On 10.9, a tmux
session can't be granted Accessibility; run from a terminal app that has it.

```sh
porthole check-a11y Signal                       # read the open app's tree and check it
porthole check-a11y --walk Signal                # also drive real VoiceOver through it
porthole check-a11y --act=empty --walk Signal    # on a throwaway instance with a fresh volume
porthole check-a11y --record DIR Signal          # also write scrambled test fixtures to DIR
```

- `--json` prints the report as JSON. The exit status is 0 with no findings, 1 with findings,
  2 when the check couldn't run, 3 when the terminal isn't allowed to use accessibility, 4 when
  the walk couldn't take the screen.
- `--walk` takes over the screen and VoiceOver for a few minutes, and puts VoiceOver back
  when it ends normally, on Ctrl-C or on error, and warns if it may not have. Its phrase lengths are measurements, not transcripts.
- `--act=offline|empty|profile` runs on a throwaway container, removed in every mode, never your
  own. `offline` and `empty` use a temporary volume (labelled `porthole.check=1`, removed
  afterwards). `offline` copies the app's data, has no network, and needs the app closed. `empty`
  starts fresh. `profile` keeps a `<slug>-check-profile` volume between runs. The throwaway sees
  your Mac's files read-only and gets none of the app's host mounts. With `--walk` it types and
  presses only while the throwaway is in front; if something else takes the front, the walk stops
  and says so.
- Plain checks and `--walk` need the app's viewer already open. `--act` needs the installed app
  bundle with a current launcher (else it says to re-run `porthole materialize`).
- `--record DIR` needs DIR to exist already; it writes `<slug>-N.json`, one per window.

## Audio and cameras

Presets with `AUDIO=yes` expose named Mac audio devices in the Linux app's
audio picker. Regular Xpra playback follows the Mac’s default output.
Use the Linux app’s picker to choose a specific device. Mac microphones
are available by default in audio-enabled presets.

Presets with `CAMERA=yes` expose cameras to apps that support the PipeWire
Camera portal. Capture starts when the Linux app opens a camera and
ends when the stream closes. These features require a matching viewer and
container image. Multiple apps can see the same hardware. Simultaneous access to a
physical input depends on the device and its driver.

Presets with `ACCESSIBILITY=yes` make the Linux app's accessibility tree
available to the Mac: the container starts the AT-SPI bus, enables the
toolkits' accessibility support, runs the guest service, and the launcher
bridges its private socket to the viewer. Chromium-based apps also get
`--force-renderer-accessibility`. Needs a matching viewer and image.

## Keyboard shortcuts and text input

Native menu shortcuts invoke the same command as clicking the menu item. Live
menus use the application's current enabled state. Preset commands without an
action API can forward a Linux key combination. An unassigned Command chord
leaves the guest's text untouched.

Porthole handles Mac line and word navigation for guest text controls. It sends
committed text from the Mac input source as Unicode key events. The input method
owns composition. Its candidate window is positioned near the pointer because
Porthole does not have the guest caret position. Control and function keys
remain available to the guest.

A preset can add a `keyboard` object to its `<slug>.menu.json`. This example
sets up a terminal whose copy and paste use Control-Shift-C and Control-Shift-V.

```json
{
  "keyboard": {
    "macTextNavigation": false,
    "editing": { "copy": "ctrl+shift+c", "paste": "ctrl+shift+v" }
  }
}
```

`shortcuts` adds preset fallbacks such as `"cmd+n": "ctrl+n"` for commands
whose native menu item has yet to load. An existing native binding takes
precedence, including when its command is disabled. When a live Linux
menu exposes the same Control-based binding, Porthole puts the Command
shortcut on the live item. `rawOptionKeys` lists X key names, such as
`f` or `left`, whose Option combinations stay Linux Alt shortcuts. The 1Password preset
keeps its global Quick Access and Lock chords. Set `globalHotkeys` to false
in that preset to disable their registration.

List a Mac binding from `shortcuts` in `replaceShortcuts` to retire its
physical Linux Control chord. For a `"cmd+n": "ctrl+n"` binding, adding
`"replaceShortcuts": ["cmd+n"]` consumes physical Control-N in the guest
view. Command-N can still invoke the command or send Control-N through
the viewer. Only list chords that have the same meaning in the preset's
guest windows. Keep Control chords needed by terminals out of the list.
If a preset also overrides the same command under `editing`, use the same
guest chord in both entries. For shifted punctuation, use the character
that the Mac input source produces with Shift, such as `shift+question`
on a US keyboard.

Line and word movement support selection with Shift. Command-Delete
requires an app-specific action because only the app can distinguish a
text selection from the start of a line or a selected item.

## Native dialogs and menus

Porthole can present a Linux app's standard alerts, choices, forms, and some
contextual menus as native Mavericks controls. In Signal, the custom
disappearing-message timer uses an AppKit sheet attached to the conversation
window. Coverage varies by toolkit and entry point.
[Native UI coverage](docs/native-ui-coverage.md)

## Notifications and unread badges

Linux app notifications appear in the Mac's Notification Center. Clicking an alert
invokes the app's default action when available. Reading a message clears its alert
when the app withdraws it; dismissing an alert does not mark the message read.
Alerts carrying an app navigation target can reopen their conversation after a restart.
Alerts created without a target safely open the app. Preview text and notification
sounds follow the app's settings; Porthole adds no second notification sound.

Presets can enable `BADGES=yes` to forward standard Linux LauncherEntry unread
counts to the Mac Dock. The service starts before the app and retains the latest
count for a viewer that connects later. A positive visible count keeps the Dock
icon available even when the app's windows are closed; clearing it restores the
usual menu-bar behavior. Counts above 999 display as `999+`. This requires an
updated viewer and app image built from the matching shared base.

Quick reply is offered only for alerts whose app adapter supports acknowledged
text replies. Signal's adapter checks the installed app's notification, verification,
and draft-preserving send features instead of requiring a particular version.
Compatible updates keep working; incompatible updates retain ordinary notifications.
Replies use Signal's normal checks and queue, preserving existing drafts. An accepted
reply means queued, not delivered. Unconfirmed or failed submissions keep copyable
text in a recovery window; check Signal before retrying an unconfirmed reply.

Preset-owned files in `<slug>.assets/` are copied into the image at
`/usr/local/share/porthole/preset-assets/`. The Signal preset uses these assets for
its local adapter. Porthole owns the native UI, reply transport and Linux broker.

Navigation targets are opaque app metadata stored with the Mac notification. Signal
binds its saved conversation/message IDs to the original local profile. After a
restart, Porthole waits for the current adapter; Signal validates the profile and
conversation before navigating. A missing message opens its conversation; an unknown
conversation or changed profile falls back to opening the app. Repeated clicks are
deduplicated and a newer click supersedes an older pending lookup. Targets carry no
message text or reusable reply authorization. Alerts created before this feature
was installed cannot gain a target retroactively.

Mavericks uses the native notification button for inline Reply.

Queued Signal quick replies are monitored for later send failures. Failure alerts
open the matching outgoing message; partial failures tell you to review recipients
before retrying. The adapter never retries a message. Its atomic journal contains
only opaque message/profile/conversation IDs and timestamps, retains at most 128
replies for seven days, and checks pending IDs every 30 seconds while Signal runs.
An alert accepted just before a process crash may appear again after restart;
that can repeat an alert, never the message.

Porthole can show bounded app-approved PNG avatars or image previews. Signal forwards
only the avatar already included in its privacy-filtered notification; its current
notification API supplies no attachment preview. Hidden-sender notifications gain no
avatar. Rasterization happens in Signal, is limited to local app image sources, and
adds at most half a second before text-only fallback. Linux paths, decryption keys,
and image URLs are not sent to macOS.

## Open and Save dialogs

Standard Linux file choosers open Mavericks Open and Save panels. Selected files
use their live Mac paths, including mounted volumes; apps read and write the
selected files directly. Porthole uses the logged-in Mac user's filesystem access.
Saving applies the chosen name before the Mac confirms replacement of an existing
file. Closing the Linux chooser cancels its pending Mac panel.

The shared adapters cover these public APIs:

| API or toolkit | Verified paths |
| --- | --- |
| XDG FileChooser portal v4 | Open, Save, SaveFiles, cancellation; Electron/Signal and Firefox |
| GTK 2.24 | FileChooserDialog, folder and filter settings, suggested save name |
| Legacy GTK FileSelection | Open, multiple, explicit Save/directory intent, button callbacks |
| GTK 3 and 4, wxGTK | Native and direct FileChooserDialog APIs |
| Qt 4.8, 5 and 6 | QFileDialog, including forced widget dialogs and reuse |
| Qt Quick/QML 5.15 and 6.8 | File and folder dialogs |
| KDE Frameworks 5 and 6 | Dialogs consisting of KFileWidget and standard buttons |
| Java | Swing JFileChooser, AWT FileDialog, JavaFX 11, SWT 4.29 |
| Tk | Standard file and directory chooser commands |
| FLTK 1.3 | Native and traditional choosers, including forced non-GTK mode |
| Zenity and KDialog | File selectors; other command modes retain vendor behavior |

The probes exercise Save, multiple selection, directories and cancellation where
supported, with synthetic files. GTK, Qt and KDE lifecycle probes also cover
callback destruction, cancellation and reuse. They are reproducible with
`tests/base/file_dialog_extended_test.sh` and its disposable probe image.

File manager requests for mapped Mac files reveal the item in Finder. This
covers the standard FileManager1 interface and the desktop portal's OpenDirectory
route. A mapped folder passed to `xdg-open` also opens in Finder. Other
`xdg-open` requests continue through the normal Xpra handler.

GtkFileSelection predates an Open/Save action property. Its default is Open; apps
can supply GObject data `porthole-file-selection-action` as `open`, `save` or
`directory`. A preset can instead set `PORTHOLE_GTK_FILE_SELECTION_ACTION` when
one intent applies to all its legacy dialogs. No dialog title is used to infer it.

Embedded file browsers and application-drawn pickers keep their own UI. KDE
dialogs with custom controls or remote-only schemes also retain their original UI.
KDE native results preserve exactly the Mac-approved destination; its Linux
recent-document history is not populated by this path. The Mac panel retains its
normal recent locations.

## Screen lock and sleep

Running viewers forward the Mac's screen lock, screensaver, and system sleep to the
Linux X screensaver. Apps such as 1Password apply their own lock-on-sleep/screensaver
preference, including when only their menu-bar icon is showing. Unlocking the Mac
resets the Linux screensaver; it does not unlock the app. Display sleep alone does
not count as screen lock, and working in another Mac app does not trigger an X idle
screensaver.

This requires the updated viewer and shared base image. Existing app images need a
rebuild against the updated base; an older image reports that its screen-state helper
is missing. The shared engine command is `porthole-screen-state SLUG active|inactive`;
it only reaches existing running containers.

Before system sleep, Porthole allows up to four seconds for delivery. An unavailable
Docker VM or failed delivery is logged and retried on wake or a fresh host activation before resetting the
screensaver. Delivery to X is not an acknowledgement that the app processed the event
before suspension. The timeout bounds the Mac-side command; a command already accepted
by Docker may finish later in the VM.

## VM resources

Porthole runs GUI apps inside a VMware Fusion VM managed by Container Tools. The tested starting baseline is **2 GiB RAM and two vCPUs**; 4 GiB and two vCPUs offer additional headroom for heavier or concurrent use. Both Container Tools (at first create) and the launcher (each time you open an app) notify you once a day via a macOS notification if the VM falls below this baseline.

There is no established host minimum: a lightly loaded Mac can run below this baseline, but host RAM pressure, swap activity, and disk fill rate all affect smoothness.

**To adjust resources:**

1. Close any open Porthole apps.
2. Stop the Docker VM: Container Tools menu → **Stop Docker** (or `docker-machine-ctl stop`).
3. In VMware Fusion, open the **container-tools** VM settings and change Memory and Processors. Raising VM RAM also grows the VM's `.vmem` file on disk; **Start Docker** will refuse if the Mac lacks sufficient free space.
4. Verify: `docker-machine-ctl resource-status` (`source=vmx` confirms the VMX is current).
5. Start the VM: Container Tools menu → **Start Docker**.

**Container shared memory:** Porthole containers are configured with `--shm-size 512m` as an upper bound on `/dev/shm`; this does not reserve RAM. (256 MiB was tested as a reference value.) Changing this limit requires stopping and recreating the container while keeping its named volumes — an intentional step you control. Moving a monitor between displays does not restart apps.

## Usage

Install
[Container Tools for Mavericks](https://github.com/Mavergreen/container-tools/releases/latest)
and start Docker.

Then try some Porthole presets:

- [1Password](https://github.com/Mavergreen/1password/releases/latest)
- [Signal Desktop](https://github.com/Mavergreen/signal-desktop/releases/latest)

## How it works

Docker, Xpra, key remappings, clipboard sharing, menu autodiscovery, and for most apps at least a little custom code.

## Help wanted

Porthole is aiming, almost certainly quixotically, for a
[fully Mac-assed](https://daringfireball.net/linked/2020/03/20/mac-assed-mac-apps)
experience. You'll find gaps. Please
[report them](https://github.com/Mavergreen/porthole/issues).

Many popular modern apps have not yet been backported to Mavericks. Please
[suggest the ones you miss most](https://github.com/Mavergreen/porthole/issues).
Porthole will often be an expedient way to get them running, and sometimes it'll be the only way.
