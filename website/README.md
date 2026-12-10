# Ravine website

The public site at [ravine.sh](https://ravine.sh), built with Vite. It has two pages:

- **Home** (`index.html`, `src/style.css`, `src/home.ts`, `src/trilogy/`): open layout sharing the site's 1136 px measure, tokens, sticky header and inset-hairline footer with the Workshop; leads with the headline and pitch above the walkthrough switcher (`Product overview` 2:40, `Technical overview` 4:19), live sculpture stage with a `.button.primary` Play action in its idle caption zone, and playback utilities revealed on play (zero viewport shift on desktop); below the fold, one shared two-column hairline grid holds the premise, the four primitives (`Computers`, `Outside record`, `Rules & secrets`, `Rewind & forks`) with flat glyphs, the peer `Small composable core, isolated extensions` band, the Workshop closing action, and the development notice. Nothing on the home page is read from the plan.
  - The hero walkthroughs render as live Light/Dark geometric sculpture canvases synced to stereo audio in `public/audio/`, shareable via `?watch=overview` and `?watch=architecture`. A standalone 1:03 `announcement` cut lives alongside them for offline export. Regenerate narration audio and exact timings from `scripts/trilogy-scripts.json` via `ELEVENLABS_API_KEY=... npm --prefix website run build-audio -- overview --sync-ts`, and export standalone 1080p MP4s with `npm --prefix website run export-video -- <overview|architecture|announcement>`.
  - After changing the home page, with the dev server running, run `npm --prefix website run home-check` (`npm test` does not run it). It checks that the hero stage (`[data-video-stage]`) fits above the fold across Firefox, Chromium, and WebKit.
- **Workshop** (`workshop/index.html`, `src/workshop/`), at [ravine.sh/workshop](https://ravine.sh/workshop): single-view open editorial page sharing the home page's 1136 px measure, tokens, sticky header, and inset-hairline cadence:
  - Live interactive particle sculpture (`SculptureMap.tsx`, reusing the home page's `src/trilogy/sculpture/` engine, with a `1440×540` desktop layout and a `680×620` compact mobile layout) linked to the searchable 7-area Capabilities directory (`01 Computers`, `02 Outside record`, `03 Rules & secrets`, `04 Rewind & forks`, `05 Extensions`, `06 App & CLI`, `07 Engine & checks`) with orthogonal `Area × Status` (`All`, `Built`, `Planned`) filtering and inline upvote controls on planned and proposed rows. On phones (`<=640px`), the Capabilities directory leads above the fold ahead of the sculpture.
  - **Community proposals** (`workshop:suggestion`) directly below Capabilities, followed by walkthrough links and a link to `plan/` on GitHub for full specs, properties, and architecture decisions.
  - Anyone signed in with GitHub can upvote, comment, and submit feature proposals via the accessible `+ Propose` modal dialog. Decisions are taken by the owner outside the browser (`plan take` / `plan drop`); the Workshop never commits to the repository.
- **Films** (`/films/<id>/`, made by `scripts/films.mjs`): standalone film player pages. See [Films](#films).

Shared files: `src/site.css` (tokens, the frame, header, footer, buttons, theme switch), `public/theme.js` (first-paint light/dark/System theme), `public/fonts/` (self-hosted IBM Plex Serif Italic, Sans, and Mono, with local fallback faces sized to Plex's metrics so the swap moves nothing), `public/favicon.svg` (the Overhang r mark) and `404.html` (the page for a path with no file: the same header and footer, a heading and two links; `prepare-vercel.mjs` serves it with status 404 for every path but `/api/`, and `workshop:dev` does the same).

`public/robots.txt` allows everything but `/api/` and names `https://ravine.sh/sitemap.xml`; `public/sitemap.xml` lists the home page and the Workshop (film pages are shown inside the Workshop, so they stay out). Both are written by hand; add a page to the sitemap when the site gets one.

Icons: browsers take the SVG; `public/favicon.ico` (16 and 32 px) and `public/apple-touch-icon.png` (180 px on the light page background, opaque because iOS fills a transparent icon with black; also served as `apple-touch-icon-precomposed.png`) are for clients that cannot. They are generated once from `public/favicon.svg`'s light colours and committed, like `public/og.png`. After changing the mark, run `node scripts/make-icons.mjs` (needs Playwright's Chromium) and commit the three files.

Share images: `public/og.png` (home) and `public/og-workshop.png` (Workshop, `?card=workshop`) are 1200 x 630 captures of `scripts/share-image.html` from the dev server.

Colours carry one meaning each, in both themes: Clay (`--accent`) is Ravine and its outside control (the mark's lower slab, the playhead, the selection edge, the control's bead) and is never drawn thinner than 1.9 px; amber (`--warn`) waits for you (a hold, a gap, a host seen for the first time); carmine (`--bad`) is wrong or denied; emerald (`--ok`) is running, passed or validated; indigo (`--opinion`) is an opinion or an extension. Primary buttons are ink.

## Run locally

Use Node.js 26. From the repository root:

```sh
npm --prefix website ci
npm --prefix website run dev
```

Preview is at `http://127.0.0.1:4173`. To preview the Workshop with sample live GitHub counts without the API server, open `http://127.0.0.1:4173/workshop/?fixture=today` (add `&as=in` to sign in, `&delay=1200` to delay API responses). `devFixture.ts` is loaded only in development builds.

To run the built site with its API against a local fake GitHub:

```sh
npm --prefix website run build
npm --prefix website run workshop:dev -- --fake
```

This serves `website/dist` and `/api/workshop/*` at `http://127.0.0.1:4174` (`--port` to change it). To build against a fixture plan instead of `plan/`, set `WORKSHOP_PLAN=$PWD/tools/plan/test/fixtures/sample`.

## Test

```sh
npm --prefix website run typecheck
npm --prefix website test
```

`npm test` runs the Node test suites in `scripts/*.test.mjs` (theme, films, Workshop server/snapshot/limits/refresh/abuse/threads against the fake GitHub, prerender and build-id checks) followed by the Vitest suites in `src/workshop/`.

## The Workshop page

At build time, `vite.config.ts` reads `plan/` (or `WORKSHOP_PLAN`) through `tools/plan/read` and validates it with `tools/plan/check` (`src/workshop/data.ts`), exposing `virtual:workshop-data` (parts, stages, features, properties/guarantees, `hasMap`) and lazy `virtual:workshop-notes` (feature notes) to the browser bundle. Any `plan check` error stops the build.

`npm run build` runs `scripts/prerender.mjs`, writing the initial Workshop markup into `#workshop-root`, the sign-in button into `#workshop-account`, and a plain fallback list (`NoScript.tsx`) of the full plan into `<noscript id="workshop-noscript">` inside `dist/workshop/index.html`. `takeover.ts` swaps the hydrated React tree in synchronously so first paint stays stable; `Boundary.tsx` renders a plain fallback list if the client crashes.

Shareable URL hashes (`routes.ts`):
- `#area/<areaId>`, `#area/<areaId>/built`, `#area/<areaId>/planned`, and `#area/<areaId>/<featureId>`
- `#built`, `#planned`, and `#proposed`
- Legacy links (`#technical/*`, `#checked/*`, `#map/*`, `#features/*`, `#v0.1`, `#suggested`, `#<part>/<featureId>`) resolve gracefully on the single-view page.

## Storage & API

GitHub issues of `amontlabs/ravine` are the Workshop's only storage:
- `workshop:entry` — thread opened by the bot on the first comment or 👍 for a plan entry, carrying `<!-- ravine-entry: <id> -->`.
- `workshop:suggestion` — feature proposal opened by a signed-in visitor.
- `workshop:technical` — technical proposal opened by a signed-in visitor.

Endpoints under `/api/workshop/`:
- `GET state` (`?fresh=1`) — cached in-memory snapshot of Workshop issues and entry threads.
- `GET issue?n=<id>` — issue body and comments.
- `GET me` — signed-in user (`{ login, avatar }` or `null`), read from the sealed cookie without calling GitHub.
- `GET login`, `GET callback`, `POST logout` — GitHub App OAuth with PKCE and sealed `AES-256-GCM` cookies.
- `GET vote?n=<id>` — viewer's 👍 state on an issue and its comments.
- `POST comment`, `POST vote`, `POST comment-vote` — writes under the visitor's user token (opening an entry thread as the bot when needed).
- `POST suggest` — opens a GitHub issue with `{ title, text, kind: 'suggestion' | 'technical' }` under the visitor's user token and labels it as the bot.

## Code

| Path | What |
| --- | --- |
| `website/server/config.mjs` | Environment settings (`WORKSHOP_*`). |
| `website/server/github.mjs` | GitHub REST/GraphQL client with 8-second per-call timeout. |
| `website/server/app-auth.mjs` | App JWT (`RS256`) and cached installation token (Issues + Metadata only). |
| `website/server/session.mjs` | Sealed cookies (`AES-256-GCM`). |
| `website/server/issues.mjs` | Issue kinds, markers (`tools/workshop/model/`), and response shaping. |
| `website/server/entries.mjs` | Reads build-generated `plan-entries.json`. |
| `website/server/snapshot.mjs` | In-memory snapshot with conditional ETag refreshes and write patches. |
| `website/server/workshop.mjs` | All `/api/workshop/` handlers. |
| `website/server/node.mjs` | Node `req`/`res` adapter for Vercel and `workshop-dev.mjs`. |
| `website/api/workshop.cjs` | Vercel serverless entry point. |
| `website/scripts/prepare-vercel.mjs` | Writes `.vercel/output` (Build Output API v3) and verifies function imports. |
| `website/scripts/prerender.mjs` | Prerenders `dist/workshop/index.html` after `vite build`. |
| `website/scripts/plan-entries.mjs` | Generates `plan-entries.json` from `plan/`. |
| `website/scripts/films.mjs` | Builds standalone film pages into `dist/films/`. |
| `website/scripts/workshop-dev.mjs` | Local server for `dist/` + API (`--fake` for in-memory fake GitHub). |
| `website/scripts/fake-github.mjs` | In-memory fake GitHub used by tests and `--fake`. |

The API server uses Node's standard library only (`crypto`, `fetch`, `http`).

## Films

A film in `films/` is code and sound (`explainer.js`, `film.json`, `voice.json`, and `voice/*.mp3`). The `films` plugin in `vite.config.ts` calls `scripts/films.mjs` during `vite build` to write standalone player pages under `dist/films/<id>/` and shared assets under `dist/films/player/`, refusing symlinks or incomplete film directories. Each page's head carries what the other pages' do (description from the film's `line`, canonical and `og:` tags with the site's share image, theme colour and the icons), written by `filmHead` in `scripts/films.mjs` beside the film's title. `/films/` answers `Content-Security-Policy: frame-ancestors 'self'` and `X-Frame-Options: SAMEORIGIN`; every other path refuses framing (`frame-ancestors 'none'`, `X-Frame-Options: DENY`).

## Build and deploy

```sh
npm --prefix website run build          # static site in website/dist
npm --prefix website run build:vercel   # static site + API function in .vercel/output
```

`prepare-vercel.mjs` writes `.vercel/output` with `static/`, a single Node.js function (`functions/api/workshop/state.func/`, symlinked to every other endpoint), `website/server/plan-entries.json`, and `config.json` routes. It traces module loads in a subprocess and refuses any import outside `website/api/`, `website/server/`, `website/package.json`, `tools/workshop/model/`, and `tools/workshop/package.json`.

## The GitHub App

Create a public GitHub App ("Ravine Workshop") with callback `https://ravine.sh/api/workshop/callback`, expiring user authorization tokens enabled, webhooks inactive, and repository permissions:
- **Issues**: Read and write
- **Metadata**: Read-only
- Nothing else (`Contents` write is not needed).

Install it only on `amontlabs/ravine`. Ensure the repository has labels `workshop:entry`, `workshop:suggestion`, and `workshop:technical` (`workshop doctor` in [`tools/workshop`](../tools/workshop/README.md) checks credentials, permissions, and all three labels).

## Environment variables

Set in Vercel (**Production** only, marked Sensitive):

| Variable | Value |
| --- | --- |
| `WORKSHOP_APP_ID` | App numeric ID. |
| `WORKSHOP_CLIENT_ID` | App client ID. |
| `WORKSHOP_CLIENT_SECRET` | App client secret. |
| `WORKSHOP_PRIVATE_KEY` | App PEM private key (`\n` escapes allowed). |
| `WORKSHOP_SESSION_SECRET` | 32 random bytes in standard base64 (`openssl rand -base64 32`). |
| `WORKSHOP_REPO` | Optional, default `amontlabs/ravine`. |
| `WORKSHOP_SITE_ORIGIN` | Optional, default `https://ravine.sh`. |

## Security properties

- **Session & sign-in**: `__Host-workshop-session` (`HttpOnly`, `Secure`, `SameSite=Lax`, 30 days) sealed with `AES-256-GCM` via HKDF-SHA256. Sign-in uses PKCE (`S256`), single-use `state`, `repository_id` scoping, and validated `/workshop` return paths. Sign-out revokes the App grant and clears cookies.
- **Cross-site writes**: Every `POST` requires `Origin === WORKSHOP_SITE_ORIGIN` and `X-Workshop: 1`.
- **Least privilege**: The App holds Issues and Metadata permissions only (never repository Contents). Visitor comments, votes, and proposals run under the visitor's own GitHub token.
- **Rate & output hygiene**: Per-user write/read ceilings, per-installation refresh/label/open ceilings, 12-second handler deadline, fixed browser error sentences, and zero secrets or tokens in responses or logs.
