# May an extension propose rules for a computer

## The choice

An agent's part, 14 December 2026. An audit extension reads the record of `main` after it ran with
its network open for a day. It groups the 12 hosts reached into 8 developer hosts and 4 telemetry
hosts, and proposes switching `main` to a limited list of those 8 hosts while adding persistent deny
rules for the 4 telemetry hosts.

The options:

- Through a tool that shows (recommended). The extension submits structured rule data for a computer
  the user granted it on. Ravine computes the diff and every new grant against the computer's
  current rules, shows the extension's reason separately as its own words beside the cited record
  lines, and applies only what you accept. It costs one more tool scope to read at import and
  bounded review attention in the app.
- Alerts and panels only. An extension prints suggested rules in an alert or a panel and you enter
  them into Ravine by hand. It costs manual work on every rule-curation workflow, leaving
  extensions weaker than Ravine's own `ravine-proposes-rules`.
- Let extensions edit rules directly (the "agentic firewall" model, such as `pmndre/snatch`). An
  extension adds allow or deny rules itself under guardrails against blanket allows. Ruled out by
  `no-tool-grants-or-destroys`, `grant-needs-a-fact-or-you` and `less-sure-less-power`: a fooled or
  prompt-injected extension could open a host or remove a deny rule without you.

Recommended: through a tool that shows. It gives triage and audit extensions one-click rule
curation while keeping every grant and every rule change strictly yours.

## polarzero's words (14 December 2026)

Discussing `pmndre/snatch` as an extension idea, polarzero asked to add the non-granting
rule-proposal tool for extensions ("Definitely do the propose-rule thing"). polarzero has not ruled
on this entry's text yet.

## How it fits the existing concepts

- **Kind of the action (`kind-before-design`):** protective. Submitting a proposal grants nothing
  and destroys nothing (`proposed-rule-changes-nothing`). Accepting a proposal is the user's own
  action, which may be granting (adding an allow rule, widening a mode or removing a deny or hold)
  or protective (adding a deny or hold rule).
- **Kind of the tool (`extension-tools`):** shows. No fourth kind of tool is added, following
  polarzero's 22 November 2026 ruling in `tools-of-an-extension` and the precedent of
  `extension-gives-an-opinion`. `extension-tools` lists alerts, questions and panels as examples of
  what a tool shows and leaves the catalog of specific tools to be settled as they are built.
- **Known practice:** suggested changes and dependency pull requests on GitHub, where a bot submits
  a structured diff tied to evidence, the platform computes the diff itself and only the repository
  owner's merge applies it. What differs: Ravine computes every new grant independently against the
  computer's current policy epoch (including when removing a deny or hold opens access) and refuses
  any proposal targeting the extension's own computer.

## Each bad path

| What happens | Outcome |
|---|---|
| A hostile or fooled extension puts a reassuring reason on a rule that opens a host or removes a deny | Ravine computes the diff and every new grant directly from the rule data (`rule-set-shows-grants`), marks the extension's text as its own words and changes nothing until you accept. |
| An extension proposes a rule for its own computer, or to change any extension's manifest or tools | Refused, and the refusal is a fact in the record. Prevents an extension with read access to other computers from proposing a wider boundary for itself. |
| An extension proposes a rule for a computer not granted at install, or cites record lines it may not read | Refused, and the refusal is a fact in the record. |
| An extension submits invalid rule data or a rule Ravine forbids (such as opening cloud metadata) | Refused before reaching you, and the refusal is a fact in the record. |
| A noisy extension repeats rules or floods proposals | Proposals matching an active or already-pending rule are deduplicated; uses past the extension's pending limit are refused as a fact. |
| The computer's rules change between proposal and review | Ravine recomputes the diff and every new grant against the computer's current rules before showing or applying anything. |
| The extension is removed or upgraded while proposals wait | Unaccepted proposals from that extension are cleared; rules you already accepted stay, because accepting made them your own rules. |

## What it leaves to build time

- The pending-proposal limit per extension and the wire shape of the tool.
- Where pending proposals appear in Overview and a computer's Network view, kept separate from
  urgent blocking asks.
- Showing each proposed rule's worst-case sentence alongside the grant summary once
  `rule-states-its-worst-case` is taken.
