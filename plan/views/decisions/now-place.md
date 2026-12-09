# Now

## The choice

An agent's part, 22 November 2026. Three runs are alive in main. claude #1 has worked for 1 h 12 and
spent $6.40, codex started 8 minutes ago, and claude #2 has made no model call for 38 minutes while
it runs `sleep 600`.

The options:

- One line per run, with its state (recommended). claude #2's line says "stuck", shown as Ravine's
  opinion, with what it rests on. It costs a wrong state now and then, such as a long build that
  looks stuck. That is why the state is shown as an opinion and never as a fact.
- One line per run, facts only. The line says "no model call for 38 min" and leaves the judging to
  you. It costs you reading every line to find the one that needs you.
- One line per computer. "main: 3 agents, $14". It costs knowing which of the three is stuck until
  you open main.

Recommended: one line per run, with its state. You act on a run, and a state saves you reading every
line.

## Notes

Marked Notes in the design record. The state of a run is given by the feature
`how-each-run-is-going`, in `opinions`.

## Runs that exit abnormally

An agent's part, 9 December 2026. The answer above has every ended run leave `Now`. When a run
exits abnormally — with a non-zero exit code, from a signal, or while a model request or tool call
is unanswered — removing it when the process dies hides a crash until you look for its receipt.

An abnormally ended run should stay visibly flagged in `Now` and surface in `What needs you`
(`what-needs-you`) as an abnormal-exit report rather than vanishing silently. Because process exit
status comes from inside the computer, it is a report and never a fact: a precaution in
`precautions-you-set` can trigger on it to alert you or take a checkpoint and pause the computer,
never a rule.
