# New Porthole app checklist

A Linux app in Porthole should feel like a Mac app that happens to be running
Linux code. Work through this list when bringing up a new preset, in a trial app
built with `porthole materialize`, and record each item's result: **pass**,
**fixed** (say how), **gap** (queued in `.superpowers/QUEUE.md`), or **n/a**.
Then hand the app to the maintainer for an exploratory pass. Anything that pass
finds that fits no item below becomes a new item here, so the next app is
checked for it.

Each item says how to check it, and where an earlier app needed a fix, which
fix. Prefer a fix in Porthole (base, templates, viewer) over one in the preset:
the next app gets it for free.

## Launch and lifecycle

- [ ] **Opens cleanly from the Dock.** No crash report, first-run wizard or
      Linux prompt sits over the main window. *Zoom:* `hideCrashReport=true`
      in `~/.config/zoomus.conf`. A container stopped by quitting leaves crash
      dumps that greet the next launch; clear them or turn the dialog off.
- [ ] **Quits like a Mac app.** ⌘Q and Quit from the Dock both end it; nothing
      is left running, and relaunching is quick.
- [ ] **Keeps its data.** Sign-in, settings and documents survive quit and
      relaunch, and a recreated container (the data directory is the volume).
- [ ] **Opens its links.** URLs in the preset's `URL_SCHEMES` open the app from
      Safari and from `open`.
- [ ] **Says its site.** A preset for an app that is also a website sets
      `WEBSITES` (bare hosts, such as `zoom.us`), so a password manager can match
      its logins to it.

## Window chrome

- [ ] **No Linux window controls.** The Mac title bar is the only one: no
      Linux minimize/maximize/close, no Linux title bar drawn by the app. *Zoom:*
      `showSystemTitlebar=true`. Electron apps: check for a frameless window.
- [ ] **Window title, resizing, full screen and multiple windows** behave as
      on the Mac.
- [ ] **Custom sheets and panels** the app draws itself are noted for Mac
      styling (a later pass, once the app works).

## Menus

- [ ] **The Mac menu bar has the app's menus**, and no Linux menu bar remains
      inside the window.
- [ ] **Every menu and submenu is full the first time it opens**, and shows
      the items that fit the current state. *Thunderbird:* prebuilt popups,
      prepared again when the tab, folder or message changes.
- [ ] **Shortcuts are shown and work as ⌘ shortcuts.** *Thunderbird:* the Mac
      keystroke labels in its own text.
- [ ] **Preferences, About and Quit** are where a Mac user looks for them.
- [ ] **The menu extra**, if the app has one, fits the menu bar (the viewer
      caps tray art at 18pt) and its menu works.

## Dialogs, files and printing

- [ ] **Open and Save use Mac panels.** See [native UI coverage](native-ui-coverage.md).
- [ ] **Alerts the toolkit supports are Mac alerts**; the app's own custom
      modals are listed by kind for later work.
- [ ] **Printing** reaches the Mac's printers, or is recorded as a gap.

## Keyboard and text

- [ ] **Typing, copy and paste, and ⌘ shortcuts** work in every text field,
      including web views. Option-key characters and dead keys produce the
      Mac's characters.

## Notifications

- [ ] **Notifications appear in Notification Center**, clicking one opens the
      right place in the app, and unread counts show on the Dock icon.

## Audio

Porthole's rule: **the Mac's volume is the master**, as for native Mac apps.
An app's own volume slider only scales its sound below that, and it starts at
full. The Linux side's stand-ins for Mac devices stay at 100%.

- [ ] **The app lists the Mac's speakers and microphones by their Mac names**,
      and picks the Mac's default unless the user chooses another.
- [ ] **Xpra's own devices** (`Xpra-Speaker`, `Xpra-Mic-Source`) don't
      confuse the choice (queued: hide them once per-device audio is the default).
- [ ] **The app's own speaker and microphone levels start at full.** Seed
      them only until the app saves a level, so the user's choice stands.
      *Zoom:* `speaker_volume=255`; its microphone level is the Linux source's,
      which starts at 100%.
- [ ] **Its test sound is clean** on more than one Mac output. Measure it, don't
      just listen: play a tone from the Linux side into the
      `Soundflower (2ch)` stand-in, record Soundflower on the Mac as
      interleaved 16-bit samples, and check that a 4-second tone lasts about 4
      seconds with no gaps.
- [ ] **The microphone reaches the app** at a normal level. If the app
      adjusts it automatically, that moves only the Linux side's level, never
      the Mac's input volume.
- [ ] **A whole call works**: both directions stay clear and in sync for
      several minutes.

## Camera

- [ ] **The app lists the Mac camera by its Mac name**, and starting the app
      with the camera unused doesn't crash it. *Zoom:* V4L2 devices through
      PipeWire's shim, a guard preload, and a device that appears only once its
      camera exists.
- [ ] **The picture appears within a few seconds and keeps up with motion**,
      with no visible lag.
- [ ] **The Mac camera light goes off** within a few seconds of the app
      stopping its use.

## Screen sharing

- [ ] **Sharing the Mac's screen**, if the app offers it, works or is
      recorded as a gap (in progress for Zoom).

## Operational quality

- [ ] **Idle cost is low**: CPU near zero with the app idle in the
      background, and memory steady over an hour.
- [ ] **No stray windows**: nothing appears briefly at launch, quit or wake.
- [ ] **Sleep, screen lock and wake** leave the app working.
- [ ] **Its log is quiet**: the viewer's syslog lines and the guest's
      `$XDG_RUNTIME_DIR/porthole-*.log` show no repeating errors.

## Accessibility

Check these in a trial app built with `ACCESSIBILITY=yes` in its recipe. The base image must
carry `porthole_a11y.py` and xdotool. Accessibility Inspector, or any AX client, reads the
viewer. On the Linux side, `$XDG_RUNTIME_DIR/porthole-a11y.log` logs each question with its time.

`porthole check-a11y <app>` runs much of this for you. Build the app, open it, then run these in
order. The terminal needs Accessibility permission in System Settings (on 10.9 a tmux session can't
be granted it: use a terminal app).

1. `porthole check-a11y <app>`: layer 1, no options. It reads the open app's tree as VoiceOver
   does, sets it beside the Linux app's own, and checks it. Exit 1 means findings; each is a
   fix or a queued gap. If it says the image predates the check, `porthole up --rebuild`.
2. `porthole check-a11y --walk <app>`: drives real VoiceOver through the window, and puts it
   back. It takes over the screen for a few minutes. It reports where VoiceOver says nothing
   and what each move cost.
3. `porthole check-a11y --act=offline <app>` (the app closed; its data is copied, no network), or
   `--act=empty` (a fresh volume, for first-run and sign-in screens). Use these to press and type
   without touching the real account. Add `--walk` to either.
4. `porthole check-a11y --record tests/fixtures/a11y <app>`, also with `--act`: write a fixture
   per window. They are scrambled, so no names or text are kept. Inspect each one before
   committing it.

The items below that the tool doesn't cover (hover in the Inspector, first launch, real VoiceOver
by hand, Zoom, question cost over time) stay manual.

- [ ] **The Inspector names what is under the pointer.** Hover the app's controls: the role, title
      and highlight match the control, on the main window and after moving it. Check the X
      window's size first (`xdotool getwindowgeometry`): frames and hits are only as right as the
      window's geometry, and a window taller than the screen puts them in the wrong place.
- [ ] **Setting a field's value counts with the app.** Set AXValue on a sign-in or search
      field: the text appears and the app reacts (a button enables, a list filters). Record
      whether the direct write took or the service typed (the reply's `typed`); a toolkit
      whose direct write doesn't reach the app belongs in `TYPE_TOOLKITS`. Never test in a field
      that sends (a message composer) with Return.
- [ ] **It reads on its very first launch.** Remove the app's `<slug>-a11y` volume and run its
      `--prepare`. A `<container>-prime` container comes and goes (`docker events`), and the
      volume then holds `structure.json`. Grep that file for the window title, anything you
      typed, and any message or list text on screen: none may be there, only structure and the
      labels of controls. Then launch the app: within a second of its window showing, the
      Inspector (or axprobe) finds the sign-in or first-run screen's fields, with their labels.
- [ ] **Every role and state the app uses has a tested Mac mapping.** Dump a `subtree` of each
      main screen (first run, main window, a dialog, settings) and list every AT-SPI role and
      the states that change its presentation (editable, multi line, focusable, selected,
      enabled/sensitive, expandable). Each pair must map on purpose to a Mac role that 10.9
      VoiceOver can operate, and its attributes must hold up:
      - rows and the tables, lists and outlines that hold them answer AXRows, AXVisibleRows,
        AXSelectedRows and AXIndex, even when the rows sit inside a wrapper;
      - only the editable root is a text field or text area, never the paragraphs inside it;
      - nothing is AXWebArea, and no raw role name is spoken;
      - nothing reads "dimmed" unless the app disabled it;
      - unnamed buttons and focus stops get a name from the app, or are queued.

      Every new or changed mapping gets a test: the mapping itself in `tests/base/test_a11y_core.py`,
      the shape the app sends in `tests/base/test_a11y_adapter.py`, and the attributes VoiceOver
      reads in `viewer/tests/test_accessibility_element.m`. A role the app uses with no deliberate
      mapping is a finding.
- [ ] **Real VoiceOver can operate the app**, not just an Inspector. With VoiceOver on, and
      launched with `open`:
      - VO-arrows move through every area of the window;
      - lists and tables walk row by row with each row's text read;
      - pressing (VO-Space) opens what it should;
      - typing echoes characters and words, and arrows read characters and words as the cursor
        moves;
      - Tab moves focus and VoiceOver follows it at once;
      - menus read with their shortcuts.

      VoiceOver should never answer "busy" while you move. While it sits idle on the window, the
      viewer's CPU and question rate stay flat. A failing step is a finding, even when the
      Inspector shows the right tree.
- [ ] **Zoom magnification follows typing** with "Follow keyboard focus" on.
- [ ] **Questions stay quick.** After a sweep, `kill -USR1 <viewer pid>` logs
      `[A11Y] count … p95 … worst … requests … worst … stalls>100ms …`. A stall is a whole
      AppKit request (every question in one turn of the main run loop), not one question. A
      preset turns accessibility on by default only when the question p95 is under 10 ms, no
      request goes over 100 ms, and startup and idle CPU are within 10% of off. Record the
      numbers, and the app, in the queue.

## Exploratory pass (maintainer)

After the list, the maintainer uses the app for real and notes anything that
felt un-Mac-like or broke. Each finding is fixed or queued, and if it belongs
to no item above, a new item is added here.
