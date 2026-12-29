# Building what people look at

Read this before you build a page or a screen: the site, the Workshop, the app.

- Pages for people must be obvious to use and short on text: one place to look, no paragraph that
  explains the page itself, and copy that follows [`guides/writing.md`](writing.md).
- The Workshop shows the live architecture, what is built and planned, checked properties in code,
  and open decisions. What Ravine is belongs on the home page, not in the Workshop. Architecture
  and features come before internal decision logs.
- What a person came to look at is louder than the controls. Controls fit one line and stay few:
  what is always needed is visible, and the rest is one click away in a menu.
- No caption explains the page. A control's own content says what it is. What a mark means is in a
  tooltip of six words or fewer, shown on hover and on keyboard focus, and in its accessible name.
  A tooltip never holds a list.
- Show a relation, do not write it. What depends on what is drawn, by position, a line or a mark,
  never as a sentence of names.
- Compact: rows of one line, one spacing scale, columns on a grid.
- Components are one family, made from the page's own: one radius, one border, one way to show
  hover, focus, pressed and disabled. No native dropdown and no new colour.
- Every state is designed before it is built: empty, one result, hundreds, opened, filtered,
  loading, light and dark, wide and narrow.
- Before a page is designed, write its paths: each kind of person it should interest, what each
  wants to know, and each thing they look at or press to find it. Then fit the paths together, and
  decide what a person sees first. A design that serves every path looks obvious afterwards.
- Shared Mac app tokens, optical geometry and copy live directly in Swift under
  `app/Sources/RavineAppUI/DesignSystem/`.
- Nothing stays blank and then fills in. Content that arrives after the page shows gets a
  placeholder in its exact place.
- Design the wait out first: show the last answer from a cache, and never wait on the server on
  purpose. A few seconds to load is a defect.
- Check the first load with the data source slowed down.
- A page's scripted check (text cut or overlapping, sideways scroll, smallest text size, nothing
  moving the layout while it plays) runs in Playwright's Firefox, Chromium and WebKit. An agent
  looks at pictures in one browser only, and opens another browser's pictures only when the script
  fails there.
- A change to what the user sees or does is shown by driving the real built app through the
  flow, on throwaway `e2e-*` computers, never on the owner's own.
- In the Swift Mac app (`app/`), an agent in the `gui` role drives `Ravine.app` through LCU,
  starting it with `app/Scripts/launch-traced.sh` ([`app/README.md`](../app/README.md)).
- In the Blood Mac app (`ui-blood/`), run `ui-blood/Scripts/dev-ctl.sh status` first to attach to
  the live `dev-hot.sh` session (or inspect post-mortem logs/dumps/crashes under
  `ui-blood/.blood-dev/runs/`), never asking the owner for PIDs, logs, or manual dumps. Use
  `dev-ctl.sh dump --lint`, `a11y`, `trace`, `logs`, `reload` (waits for `frame_ready`), and LCU on
  `RavineBloodDev.app` via `ravine.*` accessibility IDs; use `ui-blood/Scripts/visual-regression.sh`
  (`--screen <slug>` during iteration, all 36 frames before merge) and `ui_calipers_tests.blood` to
  guard layout, contrast, hover-invariance, and 0-alloc warm frames ([`ui-blood/README.md`](../ui-blood/README.md)).
- A bug of focus, clicks or windows in either Mac app is reproduced in the real app, never in a
  script that runs AppKit in its own process. After two or three tries that do not show it, the
  agent stops and gives the owner the exact `dev-hot.sh` / `launch-traced.sh` command to run on
  their screen.
