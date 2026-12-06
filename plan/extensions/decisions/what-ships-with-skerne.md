# What ships with Skerne

## The choice

An agent's part, 22 November 2026. You set Skerne up. Beside the extensions you import, it offers a
few of its own, such as Disk watch, each with the same list of what it reads, shows and may protect.
None runs until you install it.

The options:

- Ship some (recommended). You have something to watch with on the first day, and an example to
  start from for your own. It costs Skerne's work being split between Skerne and its own extensions, and
  each one that runs code takes a computer of its own on your Mac once installed.
- Ship none. Only what people write. It costs having nothing to watch with on the first day beyond
  what Skerne itself shows, and no extension to start from when you write your own.

Recommended: ship some. The first user needs a few at once, and writing them the way anyone else
would is the test that this way is good enough.

## Notes

polarzero said this, in the discussions of 18 and 19 November 2026. The classifiers that ship with
Skerne are the features `which-run-did-it`, `how-a-path-comes-back`, `kind-of-each-call` and
`how-each-run-is-going`, in the part `opinions`.

## polarzero's words on a list of smaller features (21 November 2026)

polarzero wants them "in our plan on the roadmap so we decide later when we get to specifics", and
said of the list:

> most of these really being stuff that could be extensions on skerne that either we ship builtin or
> people might want to contribute.

polarzero said "most" and did not say which. On the secret asked mid-task, polarzero added (21
November 2026):

> Stuff such as asking a secret for instance could just be a skerne tool shouldn't be?

An agent's reading, which polarzero asked for: the list holds four kinds of thing, and only the
last are extensions.

| Kind | Entries | Why |
|---|---|---|
| Part of Skerne: it grants, carries data across the boundary or ends something | `stopping-a-run`, `macos-screen-from-a-linux-computer`, `secret-asked-mid-task`, `agent-programs-updated-everywhere` | No tool of an extension grants or destroys (`what-an-extension-never-does`), and an extension is someone else's code. `agent-programs-updated-everywhere` runs a command in main, which no task does either, so it is an action of Skerne like stopping a computer. |
| A `skerne` tool inside the computer: the agent's side of the above | `secret-asked-mid-task`; also the sending side of `files-between-computers` and the opening side of `sign-in-from-a-computer` | The agent asks; a rule you set or you answer. The agent never grants itself anything. |
| A rule on a fact, shipped with Skerne | `budgets-on-rates`, `pause-on-a-schedule`, `plan-limit-reached` | The trigger is a fact read at the boundary or the clock (`less-sure-less-power`). Taking a checkpoint is not a tool an extension has (`extension-tools`). |
| An extension, shipped or contributed | `memory-and-cpu-per-run`, `stuck-run-alert`, `runs-writing-the-same-checkout`, `spend-split-and-forecast`, `merges-and-deploys-held` | It reads the record and shows, alerts or holds, which is what `extension-tools` allows. `merges-and-deploys-held` is a good one to ship: it protects without granting. |

These extensions are only as good as the facts the record holds. What each one needs from the
record is in the notes of `processes-in-the-record`, `model-calls-in-the-record` and
`what-each-run-wrote`.
