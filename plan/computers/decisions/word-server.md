# Server vs. host

## The choice

An agent's part, 13 December 2026. The app currently uses **Hosts** and **Add host** in two
unrelated places: Boundary's network allow-list (`api.anthropic.com`) and the panel listing remote
machines running Ravine (`devbox`).

- **Boundary keeps `host`.** It is in rules users write, wire protocol v9 (`allow_host`), and
  written-once records (`host-reached`).
- **Remote compute machines become `server`.** The Mac stays **This Mac**; remote Linux servers or
  Macs reached over SSH are **Servers** (`Add server`, `Remove server`). `server` avoids colliding
  with "virtual machine".
