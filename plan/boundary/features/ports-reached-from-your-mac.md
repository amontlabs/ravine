# Ports of a computer reached from your Mac

## The choice

An agent's part, 22 November 2026. An agent in a fork starts the development server of your site on
port 3000. You grant that port to your Mac and open localhost:3000 in your browser.

The options:

- Build it (recommended). You see what the agent built in your own browser. It costs a channel: a
  page served from the computer runs in the browser of your Mac, with what that browser holds for
  localhost. Two forks that both use port 3000 cannot both have 3000 on your Mac, and what Ravine does
  then is still to design.
- Leave it out. You look at the site on the computer's own screen, inside Ravine. It costs you your
  browser, its extensions and its developer tools.

Recommended: build it. Editors and container tools all forward ports for this reason, and a fork you
cannot open in your browser is of little use for web work.

## polarzero's words (21 November 2026)

polarzero believed this was planned: "giving ports from a computer accessible on the machine, which
I believe is already planned."

## An agent's notes

- The channel list names ports (`channel-list`), and `kinds-of-action` files "open a port" as
  granting. No feature built it, so this entry was added.
- Opening a port is granting. You do it, or a rule does. A precaution never does.
- Bad paths to design: two computers listen on the same port number and both want it on the Mac's
  localhost. The port is already taken on the Mac. The computer is paused or stopped while a program
  on the Mac is connected.
- A computer that reaches a port of your Mac is the other direction. It is not in this entry, and
  `nothing-shared-from-your-device` is in force.
- `sign-in-from-a-computer` needs this entry.

## Previews measured against a hostile page (24 November 2026)

An agent's part. The prototype and its numbers are in
`research/2026-11-24-red-team-fixes/preview/`. A page served on the computer's port 3000 tried 26
ways to send the computer's secret to an attacker, in Chromium, through seven set-ups of Ravine's
forwarder. The app's own fetches, WebSocket, storage and cookie worked in all seven.

| Set-up | Ways that reached the attacker |
|---|---|
| The port at localhost, as this entry says today | 26, the Mac's localhost cookie and a service on the Mac among them |
| A strict content policy added by the forwarder | 10: navigations, speculation rules, popups, WebRTC |
| An origin of its own per port, such as `3000.c1.ravine.localhost` | 10, with the Mac's cookies out of reach |
| A Ravine page that holds the app in a sandboxed frame | 3, all WebRTC |
| That page in a browser Ravine starts, whose requests go through the computer's rules | 0; what the page tried was denied and recorded |

The case for a change: "at localhost" puts a page the agent wrote next to everything your browser
holds for localhost, and lets it leave by 26 ways the computer's rules never see. A suggestion for
the entry: each port gets its own name under `.localhost`, which also gives two forks on port 3000
two addresses, and opens inside a page of Ravine's. Whether that page runs in your browser (3 ways left)
or in a browser Ravine starts (none left, but not your own browser) is the choice. A WKWebView's
control of WebRTC was not checked on a Mac.

## The wrapper as one component (25 November 2026)

An agent's part, from `research/2026-11-25-port-previews`, which builds on #363's preview research.
The wrapper was built as one component (a forwarder and a rule proxy per computer) and tried
against what #363 did not try, in Chromium on Linux.

- **Each computer needs a site of its own.** Under names like `3000.c1.ravine.localhost`, a page in c1
  set a cookie for `ravine.localhost` from script, and c2's app received c1's secret in it. With
  `3000.<computer id>.localhost` and the Ravine page at `ravine.<computer id>.localhost/3000`, nothing
  crossed, and the app's own sign-in cookie still worked in the frame.
- **Names are never reused.** A service worker left by a dropped computer answered the address of a
  new computer with the same name. The computer's id goes in the name, and a dropped computer's
  preview profile is deleted with it.
- **The browser Ravine starts must resolve no name itself.** #363's set-up let one DNS query out per
  run, for a TURN server whose name carried the secret. With
  `--host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE 127.0.0.1"` none left, and the name was denied
  by the rule proxy without being looked up.
- **One rule proxy per computer.** With a content policy loosened for hot reload (`ws:`), c1's page
  reached c2's app by WebSocket in a browser shared by all computers. One browser per computer, with
  its own proxy, denied it.
- **No `allow-modals` in the frame.** With it, the app drew "Ravine: enter your Mac password" over
  Ravine's page.
- **The clipboard stays open.** A click on "copy" in the app put `curl … | sh` on the clipboard in
  every set-up. It is a channel for `channel-list`.
- **Dev servers keep working.** Vite 8 and Next.js 16 loaded in the Ravine page, in the browser Ravine
  starts with all of the above, and hot reload carried an edit in about half a second.

Recommended, if the entry is taken: a browser per computer, with the names, flags and sandbox
above. Not checked on a Mac: WKWebView, Safari, and a headed Chrome.

## Detection, one-click open and loopback bridging (9 December 2026)

polarzero prioritized this feature at the front of `after-mvp`: Ravine should automatically detect
listening ports in each computer and give each computer its own address, openable in one click (and
asked whether automatic opening is safe).

- **Why opening is never automatic by default:**
  1. Observing a `listen()` socket inside Linux or macOS comes from inside the computer, so it is a
     `report`. Opening a port is granting (`kinds-of-action-v2`), and `grant-needs-a-fact-or-you`
     forbids an unverified report from granting a channel by itself.
  2. The 24–25 November preview measurements above show that a hostile page served on plain
     `localhost` has 26 exfiltration/escape paths (including the Mac's localhost cookies and local
     services). Even on a unique per-computer origin (`3000.<computer-id>.localhost`), opening the
     page in the Mac's normal browser leaves 10 browser-egress paths outside the computer's rules
     (0 only inside Ravine's rule-proxied per-computer preview browser).
  3. Automatically binding a host loopback port exposes guest-authored HTTP/TCP services to other
     processes and tabs on the Mac before you asked for it.
- **How low-friction access works cleanly:**
  1. **Automatic detection (report only):** Ravine watches listening TCP ports inside each computer
     (both wildcard and `127.0.0.1` / `::1` loopback listeners) and lists them immediately in the
     computer's view and CLI with a one-click **Open** action.
  2. **Explicit per-computer pre-grant:** When you want zero clicks for dev work on a specific
     computer, you can pre-grant chosen ports (or a range) on that computer upfront; because you
     made the grant, any listener on those ports becomes reachable at `<port>.<computer-id>.localhost`
     immediately without a report ever triggering a grant.
  3. **Guest loopback bridging (from `vbuterin/monkeybox`):** Once a port is opened, Ravine bridges
     incoming connections onto guest loopback when the listener only bound `127.0.0.1` or `::1`
     (leaving listeners already bound to the guest network address untouched), so dev servers such
     as Vite, Next.js or Flask work out of the box without passing `--host 0.0.0.0`.
  4. **Unique per-computer address:** `<port>.<computer-id>.localhost` (with non-reused ids) lets
     several computers run port 3000 at once with zero collisions and no cookie sharing with the
     Mac's `localhost` or with other computers.

## Protocol model

An agent's part, 10 December 2026. All four triggers in [`guides/engineering.md`](../../../guides/engineering.md)
apply: the engine, the helper and the guest's port agent exchange requests and reports and crash on
their own; an open that gave up is closed by a second operation and a restarted engine asks every
operation again; your open, close, grant, revoke, pause, stop and drop race reports, deadlines and
the helper's exit on the same rows; and "a covered listener ends open" is liveness under fairness.

- **Evidence:** [`research/2026-12-10-ports-reached-from-your-mac-tla/PortsReached.tla`](../../../research/2026-12-10-ports-reached-from-your-mac-tla/PortsReached.tla),
  [`PortsReached.cfg`](../../../research/2026-12-10-ports-reached-from-your-mac-tla/PortsReached.cfg) and
  [`README.md`](../../../research/2026-12-10-ports-reached-from-your-mac-tla/README.md). Run on an
  Apple M4 Max Mac (arm64, macOS 27.2.1): 1,279,705 states generated, 227,265 distinct, depth 34,
  deadlock checking on and no relaxation, all 35 actions fired. 10 invariants and 6 temporal
  properties pass, among them `NoGrantFromReport`, `NoBindingWithoutRow`, `UniqueHostPort`,
  `StoppedHoldsNothing`, `OpenCompletesIfNoFault` and `PreGrantRealisedIfNoFault`. Four planted
  faults were caught: a report that opens an uncovered port, an open never sent, a host port given
  twice, and a waiting close never ended once its helper is gone.
- **Counterexamples that changed the protocol:**
  1. A stop removed the rows of open ports, so a stop that failed or gave up left a helper holding
     bindings with no row to close them. A stop now closes each open port by an operation of its
     own.
  2. An open asked of one helper was bound by the next one on the same socket. `open_forward`
     carries the helper's generation, and a helper binds nothing for another.
  3. A close read before its open released nothing and the open bound after it. A helper never
     binds a port id it closed or refused.
  4. A failed close put back `open` a port that was never confirmed, or whose pre-grant you
     revoked. A close you did not ask for must hold and is asked again while the helper may hold
     the port.
  5. A listener first reported while an older row held its port was never opened. Pre-grants are
     realised by level: on every report, grant, start that ends and row that goes. A mark on the
     listener says which ones not to open again: one whose port you closed, or whose open failed
     in this run.
  6. A report read while the computer started was dropped. Reports of the current helper are kept
     while the run may go on, and cleared when the computer is stopped.
- **Mapping to Zig checks:** the table in the trial's `README.md` names, for each invariant,
  property and fault, the check that enforces it: `core/invariants.zig`, the laws of `sim/`, the
  loop simulator, `test/driver_contract_test.zig` and the helper's tests.
