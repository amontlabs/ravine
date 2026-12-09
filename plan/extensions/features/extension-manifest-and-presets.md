# Extension manifest, presets and rule packs

## The choice

An agent's part, 8 December 2026. You want to add Anthropic or GitHub to a `limited` computer, or
set up an `ANTHROPIC_API_KEY` secret, without typing hostnames from memory or baking vendor names
into Ravine's core.

The options:

- Ship the minimal data-only extension manifest and built-in preset/rule packs first (recommended).
  An extension made of presets and rules needs no Linux computer, no recipe engine, and no spend
  metering, so it can ship right after `explicit-hosts-and-reading` and `allow-hold-or-deny`.
  Picking a preset in the app fills the Add Host or Add Secret inputs so you see every host and
  `Read traffic` setting before confirming. Every preset pack (Anthropic, OpenAI, Google, GitHub,
  npm, PyPI) uses the exact same readable manifest that third-party extensions use. It costs
  splitting data-only extensions ahead of full VM extensions (`importing-an-extension`).
- Wait until full VM-based extensions (`importing-an-extension`, `made-from-a-recipe`,
  `spend-per-conversation`) are built. It delays presets and forces temporary hardcoded vendor
  lists into the app and engine that later have to be ripped out.

Recommended: ship the data-only manifest, preset packs, and rule packs as Step 3, directly on top
of explicit hosts and boundary rules.

## Protocol model

None of the four triggers in [`guides/engineering.md`](../../../guides/engineering.md) applies:
data-only manifests, preset templates, and rule-pack inspection run locally in the engine and app
with no VM created, no cross-process protocol beyond existing policy epochs and `allow-hold-or-deny`
rule versions (`research/2026-12-08-holds-and-unlisted-hosts-tla/README.md`), and no new multi-step
crash-recovery state (`importing-changes-nothing`).

## Consumer subscription OAuth defaults (9 December 2026)

An agent's part, 9 December 2026. Shipped data-only presets keep consumer subscription OAuth hosts with active proxy enforcement set to `read: false` by default (while marking API-key and enterprise hosts such as Gemini API and Vertex AI `read: true`), and warn you clearly before you manually override `read` on those OAuth hosts (`google-sign-in-unread`, `explicit-hosts-and-reading`).

**polarzero's ruling (9 December 2026):** Move subscription sign-in hosts out of hardcoded Mac app code into a manifest field (such as `presets.sign_in`) so each pack declares its own sign-in hosts and the engine, CLI, and app share one source of truth (follow-up implementation item).

## Local Model declarative preset (9 December 2026)

An agent's part, 9 December 2026. The shipped **Local Model** preset is a data-only declarative extension that needs no computer (`declarative-extensions-need-no-computer`). It pairs `host-service-channel` with default local-server loopback ports, NDJSON and OpenAI-compatible reading maps, inference-only route allowlists (`/api/chat`, `/v1/chat/completions`, `GET /api/tags`), and explicit model-name allowlists. Requests that exceed limits or target management or cloud-relay endpoints (`/api/pull`, `/api/delete`, `/api/create`, `*-cloud`) are denied fail-closed rather than rewriting JSON request bodies (`no-silent-change-to-traffic`).
