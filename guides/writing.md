# Writing for people

Read this before you write anything a person reads: the website, film narration, subtitles and
canvas labels, the text of the app and of the command line, release notes, and the pages of this
repository (a README, a guide, a page or the notes of the plan). It does not apply to code
comments, commit messages or a brief for another agent.

Treat these rules as strong defaults, not rigid bans. If a word or shape listed here is genuinely
the clearest, most accurate choice in context, use it and challenge the rule rather than twisting
the sentence around a worse substitute.

## Know where the reader is

- **Home page and product walkthroughs:** say what Ravine is and what the reader gets, short enough
  to scan. Describe the product in the present tense — these pages sell the product, not a
  changelog. One honest status note (`in heavy development`) and the Workshop or README carry what
  works today; only explicit shipping claims ("ships with", "built") must match built state. Leave
  out stack internals (`libkrun`, filesystem journal) and built-versus-planned lists, and do not
  pile undefined product nouns into an opening line.
- **Workshop, README, docs and plan:** "Explain it", stack mechanisms, and exact built-versus-planned
  status belong here.
- **Every layer stands alone** for a reader who stops there.

## Say it plainly

Aim for authenticity, clarity, simplicity and usefulness in anything a person reads: the site, the app, docs or external writing. Write one ordinary sentence per idea, the way you would explain it to another developer — natural and direct, never cold caveman shorthand and never corporate filler.

Prefer active verbs over passive phrasing ("Ravine logs disk writes outside the VM", not "Disk writes are logged", and avoid filler setups like "backed by", "designed to" or "serves as"). Write from the reader's side: what they get, or what happens when they act. Lead with what Ravine gives them before what it withholds ("parallel runs, each scoped to its own secrets", not "Secrets never carry over by default"), and introduce what Ravine does before explaining its caveats — never answer a question a newcomer has not asked yet. Name what the design makes true, not how things stand now, and from where ("logged outside the VM as untamperable facts", not "untampered facts").

When the owner gives the wording, keep it. Change the sentence that fails and leave the rest; a
page that comes back longer needs a reason for each added line.

The formulations below are shaped to sound good instead of saying the thing. Avoid them, and do not
swap a discouraged word for its nearest substitute — that is the same fault.

| Formulation | Example to avoid |
| --- | --- |
| Two sentences built alike, so that the second lands as a punchline | "Worktrees separate the code. A fork separates the machine." |
| A list of three kept for its rhythm | "the packages installed, the settings edited, the database rows changed" |
| A colon that sets up a reveal | "See what a Git diff leaves out: the packages…" |
| A number followed by a call to act | "13 of 110 features are planned. Have a say in the rest." |
| A last line meant to be quoted | "A computer is the same wherever it runs." |
| Fragments and pauses for effect | "Not out yet. First up: one computer…", "Follow us building Ravine, live." |
| An opening that defines the thing by another name of ours | "The Ravine Workshop is the public plan of Ravine." |
| One fact said twice, in two sentences or inside one phrase | "Open design decisions are public.", "protective precautions" |
| A trailing `, with…` or `, …ing` that tacks a second claim onto the subject (a clause describing the noun just before it is fine) | "…in isolated macOS and Linux computers, sitting outside their reach as a composable base." |
| One verb stretched over objects it does not fit | "enforces rules and real secrets", "rewind, fork and build any workflow" |
| One word used in two senses on one page | "core holds" beside "allow, hold or deny"; "guarantees" above "no security guarantees" |
| A verb of position where an action is meant | "Guards sit next to the agent", "while Ravine stays outside" |
| A heading balanced on a comma | "Full access inside, exact control outside" |
| A heading that fits any project (an imperative is fine when it states this product's claim) | "Built in the open" |
| Bold on a keyword in every sentence (bold marks what a skimming reader must not miss in a comparison, never feature names on every row) | Three `<b>` spans in every ledger row |

A list is fine when its items are the content: the diff covers code, packages, settings, files and
databases.

## Explain it

A page that explains how something works can fail the opposite way: so much is packed into each
sentence that only its writer can read it. Write it for a reader who was not there when the thing
was designed.

- **Show one real case next to the general statement.** The real file, the real command, what it
  prints.
- **Use the words the reader already has.** When the page needs a term of its own, define it once,
  where it is first needed and with an example. Then use only that term, for that one thing.
- **The common case comes first.** A rare case comes after it, or is left to the tool that reports
  it.
- **Keep a page short by leaving out what the reader does not need, not by packing what stays.** A
  page without its example or its definitions is shorter and takes longer to read.

Avoid these. The examples come from a page of this repository that had to be rewritten.

| Formulation | Example to avoid |
| --- | --- |
| A label made up for the page, used as if the reader knew it | "What holds", "the first half", "an answer that is only put forward" |
| One term used for two things | "sentence" for an item of a list, then for the question of a decision |
| A table cell or a heading the reader has to decode | "One is: one sentence in force", "Carries: no status: every line binds" |
| A general statement with nothing to picture | "A sentence enters the first half only through the second." |
| A condition, an exception and a result in one sentence | "A taken decision with no answer of its own, whose every sentence was replaced, is deleted by that take." |
| A term used before the line that explains it | `adds` in the opening paragraph, explained ninety lines below |

## Use the accurate term

Simple does not mean vague. Name the real thing: "its own virtual machine", not "its own copy of
the whole machine"; "a snapshot of the disk"; "sudo"; "a Linux server with KVM". A concrete case
says more than an adjective: "two agents can listen on port 3000".

[`plan/words.json`](../plan/words.json) holds the product's words, and [`plan/`](../plan/) holds
its measured facts. Use `words.json` verbatim in the app, the command line and the plan. On a page
a newcomer reads first, use a plan word only if it reads clearly with no definition (`computer`,
`rule`, `fork`), and never give a plan word a second meaning. Treat each term's `not` list and
the list below as writing recommendations, not hard test bans. One precise term per idea is
enough: a sentence stacked with technical words reads as badly as a slogan.

## What not to say

- **"Operating system for agents."**
- **"Sandbox."** A tired word, and people cannot tell sandbox products apart.
- **Result claims and their stand-ins: "safe", "secure", "proven", "guaranteed", "exact", uncontrasted "real".**
  Unless one of these is genuinely the clearest word in context, state the mechanism instead
  ("Rules match facts at the boundary", not "exact rules"). Keep "real" only beside its direct
  contrast ("the real key" beside "placeholders").
- **"Observability", "dashboard", "monitoring".** People ask for less to look at, not more.
- **Threat as caricature or fear.** State the threat once as a calm engineering premise — what
  Ravine assumes, not what agents will do ("Prompt instructions rely on self-policing", "assumes it
  could be tampered with", not "get silently ignored" or "because the agent can tamper with it").
- **Corporate filler and vague stand-ins ("workflow", "security posture", "practical reference", "backed by", em-dash detours).** Name the concrete thing instead (e.g. "checks and budgets", "rules", or plain parentheses `(e.g. ...)` instead of `—`).
- **Casual slang or tooltip filler.** Write for a technical reader deciding whether to fund or
  adopt Ravine: skip slang ("free rein", "do anything") and filler ("You choose which … gets").

## Before you show it

Reread the text against the two tables above. Read the headline alone, then the headline and the
next line — each must make sense to someone who reads no further. Verify every fact and statistic
against its primary source: the plan's files, the code, cited research, or what the tool prints.
