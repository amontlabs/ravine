# Ravine docs

Documentation site built with [Vocs v2](https://vocs.dev) (Vite 8 + Waku RSC + React 19), styled with Ravine's tokens and self-hosted IBM Plex fonts from [website/src/site.css](../website/src/site.css).

## Run locally

Use Node.js 26. From the repository root:

```sh
npm --prefix docs ci
npm --prefix docs run dev
```

The dev server starts on `http://127.0.0.1:5173` (use `npm --prefix docs run dev -- --port 5174` to change it).

## Build, preview and audit

```sh
npm --prefix docs run typecheck
npm --prefix docs run audit:md
npm --prefix docs run build
npm --prefix docs run preview
```

- `audit:md` runs `vocs markdown-audit --validation fail` to check generated `.md` twins and `llms.txt` exports.
- `build` uses `renderStrategy: 'partial-static'` so documentation pages are statically pre-rendered while `/api/mcp`, `/api/og` and `Accept: text/markdown` negotiation remain active.

## Agent endpoints

- `/llms.txt` — index of all docs pages
- `/llms-full.txt` — concatenated Markdown of all docs pages
- `/<path>.md` — raw Markdown twin for any page (also advertised via `<link rel="alternate" type="text/markdown">`)
- `Accept: text/markdown` on any page URL — serves Markdown directly
- `/api/mcp` — MCP server exposing `list_pages`, `read_page` and `search_docs`

## Deployment

Deploy `docs/` as its own Vercel project (Root Directory: `docs`, Build Command: `npm run build`, Output Directory: `dist`) rather than merging it into [website/scripts/prepare-vercel.mjs](../website/scripts/prepare-vercel.mjs). Set `DOCS_BASE_URL` (default `https://docs.ravine.sh`) and `BASE_PATH` (default `/`) if mounting under a subpath.
