# Accessibility fixtures

A fixture is one Porthole window's accessibility as the Linux side described it: the service's
records (`base/porthole_a11y.py`'s `record()`, as a `subtree` reply has them: window first, each
with its `children` and `parent`), as the viewer's mirror held them. They are scrambled so that
nothing anyone read or typed survives, nor how long it was or where it sat on the screen
(`scramble` in `base/porthole_a11y_check.py`).

## What scrambling does

Text (every name, description, value and placeholder, and any string under a key the scrambler
doesn't know):

- each string is scrambled on its own. Its new length is one random draw between 1 and twice its
  real length, so neither its length nor whether two strings were equal survives;
- the string is cut at every offset that matters: around each structural character, at a caret, at
  each end of a selection, and where each part of a flat region starts and ends. The drawn length
  is shared out at random among the stretches between cuts, each getting at least one `x`, so a
  caret or a part keeps no share of its line;
- structural characters are kept, in their order: a line break, U+FFFC (an embedded block) and `@`
  (a mention's mark) stay themselves, and every emoji, with whatever modifies or joins it, becomes
  one 😀;
- a flat region (an editable whose text is put together from its parts) is scrambled once, and each
  part's text is cut from the region's scrambled text, so the region and its parts still agree;
- lengths, carets and selections follow the scrambled text. A password, which has a length and no
  text, gets a random length between 1 and twice its own.

Geometry is made up; no real position or size is kept:

- every fixture's window is 800×600 at the origin, whatever the real window was;
- an only child has its parent's frame exactly;
- siblings share out their parent's frame among them, in their order, at random weights and with
  no gaps: down at one depth, across at the next. Nothing is rounded;
- so a frame says only what it is inside and what it comes after. Depth alone never shrinks one;
  only branching does;
- a record that had no frame still has none.

Structure:

- a run of more than 4 siblings in a row with the same role is cut to 4 (and the parent's child
  count lowered to match), except inside a flat region, whose text holds every part;
- children the recording has no record for are left out;
- refs are renumbered; roles, subroles, states and the vocabulary's action names stay, and any
  name outside the vocabulary becomes `other`.

### What a fixture cannot show

Because the geometry is made up, every frame lies inside its parent's. A fixture therefore cannot
show a row scrolled out of its list's view, or an element that escapes its parent's frame, and the
viewer's handling of both (leaving scrolled-off rows out of the visible rows; finding escapees when
hit testing) is not exercised by fixtures. The live `porthole check-a11y` still sees the real
geometry and covers those.

## What comes with a fixture

Each fixture comes with what it is checked against:

| file | what it is | written by |
|---|---|---|
| `<toolkit>-<name>.json` | `{"records": [...], "window": {"size": [w, h]}}` | `porthole check-a11y --record`, or by hand |
| `<toolkit>-<name>.inside.json` | the viewer's inside snapshot of the window, frames from its top left | `viewer/tests/test_a11y_fixtures.m` |
| `<toolkit>-<name>.expect.json` | the findings of every check over the two | `tests/base/test_a11y_check.py` |

CI feeds every fixture to the viewer's mirror headless and compares its inside snapshot with the
golden, then runs every check over the fixture's Linux side and the golden and compares the
findings: any change to how a role, state or text is mapped shows up as a diff here.

`chromium-composer-linebreak.json` is the hand-written seed: Signal's composer (a contenteditable
whose own text is an object character per block) holding two lines, the second ending in an emoji,
as a Shift-Return line break leaves it.
`chromium-signal-composer.json` (the conversation list, with Note to Self open beside it: the list's
table, the three landmarks and the composer) was recorded from Signal on an offline copy of a profile.

## Recording one

With the app open and showing what you want to keep:

    porthole check-a11y --record tests/fixtures/a11y <app>

It only looks (as `check-a11y` does) and writes `<slug>-<n>.json`, one per window. Rename each to
`<toolkit>-<name>.json` (`chromium-chat-list.json`), look it over, then make its golden and
expected findings.

## Regenerating

After a change that is meant to change what the viewer answers, or the checks:

    PORTHOLE_REGEN_GOLDEN=1 <build dir>/viewer/test_a11y_fixtures
    PORTHOLE_REGEN_GOLDEN=1 python3 -m unittest tests/base/test_a11y_check.py

in that order (the findings are made from the goldens), and read the diff before committing it.
