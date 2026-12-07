# Do the small classifiers that ship with Ravine run inside it, or each in a computer of its own

## The choice

An agent's part, 22 November 2026. Ravine ships a handful of small checks, such as the one that says
which run wrote a file. The plan calls them built-in classifiers. A Mac holds only a few running
computers, and polarzero decided that what ships follows the same rule as what people add, so each would
take a computer of its own.

The options:

- Simple checks run inside (recommended). A built-in classifier that is only a pattern or a small
  function of Ravine's own runs inside Ravine. Anything else that ships gets its own computer, like any
  extension. It costs part of your decision, and one difference between what Ravine ships and what
  people add.
- Each in its own computer. Your decision holds with no exception. It costs one of the few computers
  your Mac can run for each built-in classifier.

Recommended: simple checks run inside. Your rule keeps other people's code out of Ravine, and these
are Ravine's own code.

This would replace `shipped-extensions-use-the-manifest`. `what-makes-a-classifier` is reworded to
fit it, and alone sets the word "classifier". The audit's finding is in the notes of that entry.
