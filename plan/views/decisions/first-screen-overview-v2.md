# Overview with linked History and shape-first computer lanes

## The choice

An agent's part, 7 December 2026. You have `dev-box` running with a waiting OAuth link, `fix-auth`
forked from `dev-box` #13 with two refused host attempts and a waiting link, `try-bun` paused with
an open boundary, and `scratch` stopped with a closed boundary. You open Ravine to see what waits
on you, compare where each peer stands, and check or revert a recent control change.

The options:

- Unified Overview with linked History below the branching timeline and shape-first computer lanes
  (recommended). The waiting-asks strip still appears only when a blocking ask waits on you. Below
  it, the branching timeline and the filterable History sit together on one screen separated by a
  resizable divider that can fold History to a single bar. Selecting a History row marks its
  computer and time on the timeline with a Clay crosshair. Each computer lane drops the repeated
  `Running · limited` and `Stopped · closed` caption lines in favour of a 32pt containment aperture
  (sealed ring for `closed`, gated ring for `limited`, wide C-ring for `open`; three quiet stratum
  bars when running, pause bars when paused, empty muted ring when stopped) so alerts (`1 link`,
  `2 refused`, `gap`) sit cleanly below the computer name without colliding with it. Hovering the
  aperture opens the plain-English state label and the 96pt interactive particle chamber.
- Keep `first-screen-branching-timeline` with two separate Overview tabs (`Timeline | History`) and
  repeated state captions beside every lane. Switching tabs hides the timeline whenever you check
  History, and repeating `Running · limited` on every row crowds alerts beside long computer names.

Recommended: unified Overview with linked History and shape-first computer lanes. Seeing a control
change in History next to its place on the timeline removes tab switching, and moving boilerplate
state captions into the aperture shape and hover detail keeps attention on the peers that actually
need you.

## polarzero's words, 7 December 2026

polarzero reviewed the v3 prototypes and asked to drop permanent `Running · limited` and
`Stopped · closed` captions on Overview lanes so the aperture shape carries boundary and lifecycle
state, alert badges sit cleanly below the computer name, and full state labels plus individual
particle details open on hover.
