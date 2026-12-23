# Ravine website

The public site at [ravine.sh](https://ravine.sh), built with Vite. It has two pages:

- **Home** (`index.html`, `src/style.css`, `src/home.ts`, `src/trilogy/`): open layout sharing the site's 1136 px measure, tokens, sticky header and inset-hairline footer with the Workshop; leads with the headline above the walkthrough switcher (`Product overview` 2:40, `Technical overview` 4:19), live sculpture stage with a `.button.primary` Play action in its idle caption zone, and playback utilities revealed on play (zero viewport shift on desktop); below the fold, one shared two-column hairline grid holds the premise, the four primitives (`Computers`, `Outside record`, `Rules & secrets`, `Rewind & forks`) with flat glyphs, the peer `Small composable core, isolated extensions` band, and the closing `Early preview` status band, which links to what is built in the Workshop. Nothing on the home page is read from the plan.
  - The hero walkthroughs render as live Light/Dark geometric sculpture canvases synced to stereo audio in `public/audio/`, shareable via `?watch=overview` and `?watch=architecture`. A standalone 1:09 `announcement` cut lives alongside them for offline export. Regenerate narration audio and exact timings from `scripts/trilogy-scripts.json` via `ELEVENLABS_API_KEY=... npm --prefix website run build-audio -- overview --sync-ts`, and export standalone 1080p MP4s with `npm --prefix website run export-video -- <overview|architecture|announcement>`.
  - After changing the home page, with the dev server running, run `npm --prefix website run home-check` (`npm test` does not run it). It checks that the hero stage (`[data-video-stage]`) fits above the fold across Firefox, Chromium, and WebKit.
- **Workshop** (`workshop/index.html`, `src/workshop/`), at [ravine.sh/workshop](https://ravine.sh/workshop): a static single-view open editorial page sharing the home page's 1136 px measure, tokens, sticky header, and inset-hairline cadence. It is drawn from the plan as it was when the site was built: no sign-in, no cookie and no server API (`workshop-static-direct-to-github`).
  - Live interactive particle sculpture (`SculptureMap.tsx`, reusing the home page's `src/trilogy/sculpture/` engine, with a `1440×540` desktop layout and a `680×620` compact mobile layout) linked to the searchable 7-area Capabilities directory (`01 Computers`, `02 Outside record`, `03 Rules & secrets`, `04 Rewind & forks`, `05 Extensions`, `06 App & CLI`, `07 Engine & checks`) with orthogonal `Area × Status` (`All`, `Built`, `Planned`) filtering. An open row shows the feature's text, its design notes on demand and a link to its file in `plan/`. On phones (`<=640px`), the Capabilities directory leads above the fold ahead of the sculpture.
  - **Community proposals** directly below Capabilities: two links to GitHub (`src/workshop/links.ts`). `+ Propose` opens a new issue from `.github/ISSUE_TEMPLATE/feature-proposal.md`, which gives it the label `workshop:suggestion` whoever opens it (the template must be on `main` before a site that links to it is deployed); `Open proposals on GitHub` lists the open ones, where they are discussed and upvoted. Walkthrough links and a link to `plan/` on GitHub for full specs, properties, and architecture decisions follow.
  - Decisions are taken by the owner outside the browser (`plan take` / `plan drop`); the Workshop reads and writes nothing on GitHub.
- **Films** (`/films/<id>/`, made by `scripts/films.mjs`): standalone film player pages. See [Films](#films).

Shared files: `src/site.css` (tokens, the frame, header, footer, buttons, theme switch), `public/theme.js` (first-paint light/dark/System theme), `public/fonts/` (self-hosted IBM Plex Serif Italic, Sans, and Mono, with local fallback faces sized to Plex's metrics so the swap moves nothing), `public/favicon.svg` (the Overhang r mark) and `404.html` (the page for a path with no file: the same header and footer, a heading and two links; `prepare-vercel.mjs` serves it with status 404 for every path with no file).

`public/robots.txt` allows every path and names `https://ravine.sh/sitemap.xml`; `public/sitemap.xml` lists the home page and the Workshop (film pages are shown inside the Workshop, so they stay out). Both are written by hand; add a page to the sitemap when the site gets one.

Icons: browsers take the SVG; `public/favicon.ico` (16 and 32 px) and `public/apple-touch-icon.png` (180 px on the light page background, opaque because iOS fills a transparent icon with black; also served as `apple-touch-icon-precomposed.png`) are for clients that cannot. They are generated once from `public/favicon.svg`'s light colours and committed, like `public/og.png`. After changing the mark, run `node scripts/make-icons.mjs` (needs Playwright's Chromium) and commit the three files.

Share images: `public/og.png` (home) and `public/og-workshop.png` (Workshop, `?card=workshop`) are 1200 x 630 captures of `scripts/share-image.html` from the dev server.

Colours carry one meaning each, in both themes: Clay (`--accent`) is Ravine and its outside control (the mark's lower slab, the playhead, the selection edge, the control's bead) and is never drawn thinner than 1.9 px; amber (`--warn`) waits for you (a hold, a gap, a host seen for the first time); carmine (`--bad`) is wrong or denied; emerald (`--ok`) is running, passed or validated; indigo (`--opinion`) is an opinion or an extension. Primary buttons are ink.

## Run locally

Use Node.js 26. From the repository root:

```sh
npm --prefix website ci
npm --prefix website run dev
```

The dev server is at `http://127.0.0.1:4173`. To see the built site instead, run `npm --prefix website run build` and then `npm --prefix website run preview`, at the same address; there the Workshop is at `/workshop/`, with the closing slash. To build against a fixture plan instead of `plan/`, set `WORKSHOP_PLAN=$PWD/tools/plan/test/fixtures/sample`.

## Test

```sh
npm --prefix website run typecheck
npm --prefix website test
```

`npm test` runs the Node test suites in `scripts/*.test.mjs` (theme, films, the tools typecheck, the Workshop's prerender and build id, and `prepare-vercel`) followed by the Vitest suites in `src/`.

## The Workshop page

At build time, `vite.config.ts` reads `plan/` (or `WORKSHOP_PLAN`) through `tools/plan/read` and validates it with `tools/plan/check` (`src/workshop/data.ts`), exposing `virtual:workshop-data` (parts, stages, features, properties/guarantees, `hasMap`) and lazy `virtual:workshop-notes` (feature notes) to the browser bundle. Any `plan check` error stops the build.

`npm run build` runs `scripts/prerender.mjs`, writing the initial Workshop markup into `#workshop-root` and a plain fallback list (`NoScript.tsx`) of the full plan into `<noscript id="workshop-noscript">` inside `dist/workshop/index.html`. `takeover.ts` swaps the hydrated React tree in synchronously so first paint stays stable; `Boundary.tsx` renders a plain fallback list if the client crashes.

Shareable URL hashes (`routes.ts`):
- `#area/<areaId>`, `#area/<areaId>/built`, `#area/<areaId>/planned`, and `#area/<areaId>/<featureId>`
- `#built` and `#planned`, and `#proposed`, which scrolls to the links to the proposals on GitHub
- Legacy links (`#technical/*`, `#checked/*`, `#map/*`, `#features/*`, `#v0.1`, `#suggested`, `#<part>/<featureId>`) resolve gracefully on the single-view page.

## Code

| Path | What |
| --- | --- |
| `website/src/workshop/data.ts` | Reads and checks `plan/` at build time. |
| `website/src/workshop/plan.ts` | The page's model of the plan: rows, statuses, the seven capability areas. |
| `website/src/workshop/links.ts` | Every address on GitHub the page links to. |
| `website/src/workshop/App.tsx`, `ProductView.tsx`, `SculptureMap.tsx` | The page: header, Capabilities, the sculpture, the proposals links. |
| `website/src/workshop/prerender.tsx`, `takeover.ts` | The markup the build writes into the page, and the script's takeover of it. |
| `website/scripts/prerender.mjs` | Prerenders `dist/workshop/index.html` after `vite build`. |
| `website/scripts/films.mjs` | Builds standalone film pages into `dist/films/`. |
| `website/scripts/prepare-vercel.mjs` | Writes `.vercel/output` (Build Output API v3): static files and routes. |

## Films

A film in `films/` is code and sound (`explainer.js`, `film.json`, `voice.json`, and `voice/*.mp3`). The `films` plugin in `vite.config.ts` calls `scripts/films.mjs` during `vite build` to write standalone player pages under `dist/films/<id>/` and shared assets under `dist/films/player/`, refusing symlinks or incomplete film directories. Each page's head carries what the other pages' do (description from the film's `line`, canonical and `og:` tags with the site's share image, theme colour and the icons), written by `filmHead` in `scripts/films.mjs` beside the film's title. `/films/` answers `Content-Security-Policy: frame-ancestors 'self'` and `X-Frame-Options: SAMEORIGIN`; every other path refuses framing (`frame-ancestors 'none'`, `X-Frame-Options: DENY`).

## Build and deploy

```sh
npm --prefix website run build          # static site in website/dist
npm --prefix website run build:vercel   # the same site, packaged in .vercel/output
```

The site is static: `prepare-vercel.mjs` writes `.vercel/output` with the built files in `static/` and the routes in `config.json`, and no function. The deployment needs no environment variable and no credential. The routes:

- `www.ravine.sh` redirects to the same path on `https://ravine.sh` (308).
- Every path refuses framing (`Content-Security-Policy: frame-ancestors 'none'`, `X-Frame-Options: DENY`), except `/films/`, which a page of the site may frame.
- `/workshop` and `/workshop/` serve the Workshop page, and `/films/<id>` and `/films/<id>/` a film's page.
- Hashed assets (`/assets/`) and font files are served with `Cache-Control: public, max-age=31536000, immutable`.
- A path with no file answers with `404.html` and status 404.
