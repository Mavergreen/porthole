# Accessibility fixtures

A fixture is one Porthole window's accessibility as the Linux side described it: the service's
records (`base/porthole_a11y.py`'s `record()`, as a `subtree` reply has them: window first, each
with its `children` and `parent`), as the viewer's mirror held them. They are scrambled so that
nothing anyone read or typed survives (`scramble` in `base/porthole_a11y_check.py`):

- every name, description, value and placeholder is `x`s, one or two for each character, so the
  length is hidden but the region's text and its parts still agree;
- line breaks, U+FFFC (an embedded block), `@` (a mention) stay where they were, and every emoji
  becomes 😀;
- carets, selections and lengths follow the scrambled text, and a password's length is random;
- refs are renumbered; roles, states and the vocabulary's action names stay (any other action name
  is `other`);
- a run of more than 4 siblings with the same role is cut to 4.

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
