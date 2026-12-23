# The secret search told, by its timing, which characters stand together in a secret

An agent's report, 23 December 2026, for polarzero. It records a side channel in the search that
keeps secret values out of a computer, how it was measured, and the fix, which is in
`engine/src/helper/boundary/`. It changes no verdict and writes nothing in `plan/`. The leak was
found by the fifth hostile review of the relay on the `fix/sweep` branch, the same day.

No secret here is real. The value searched for is `Kq7mXw2RzLp9TnYs4HjGv6UcBd8NfWe3ZtMx5QyA`, made
up for the runs, and so is every other value in the tests.

## In short

Ravine searches everything a host sends back for the secrets that went to it, and replaces what it
finds before the program sees it. The search was right about what to replace. The time it took
depended on the secret.

It had two shortcuts to go fast. When two characters side by side in the reply stood nowhere in the
secret, it jumped ahead. When they did stand in the secret, it stopped to look closer. So a reply
full of `Xw` took longer than a reply full of `Xk` if, and only if, the secret held `Xw`.

A program could use that with any host that gives back what it is sent:

1. Store a 64 KiB file that repeats one pair of characters, written in hex.
2. Fetch it back, and time it.
3. Do the same for the next pair.

There are 3,844 pairs of letters and digits. Asking for all of them, three replies each, took 6.5
seconds in the review and 3.8 in this report's run. Every one of the 39 pairs of the secret was
told, and no right pair was missed.

After the fix, the same probe tells none of them, and ranks right pairs above wrong ones as often as
a coin would.

### Why it was serious

- **The host does nothing wrong.** Creating an issue and reading it back is enough. It has to be a
  host the secret is attached to.
- **Nothing has to be known first.** The leak already known, noted as a blind spot in
  [`secret-values-v2`](../../plan/boundary/decisions/secret-values-v2.json), needs 11 right
  characters in a row: the program guesses the 12th and sees whether it is replaced. This one starts
  from nothing and gives two characters at a time.
- **The record shows no removal.** Two characters are never a match, so nothing is replaced and
  nothing is noted.

The pairs are not yet the secret. The review rebuilt the whole value from the exact set of its pairs
(its own and those of its base64) in 780 steps. With 677 or 1,090 wrong pairs left in the set, as its
timings gave, its search did not finish.

### Why it was easy to miss

Every test of the search asked what comes out: which bytes are replaced, how many are held back, and
whether that differs for a right guess. All of it was the same, and still is. The shortcut in the hex
reader even had tests that it changes no output. No test asked how much work was done.

## The two causes

Both are the same mistake: work left out because of what the secret does not hold. Both came in as
speed-ups, the jump on 19 December (`d20b123b9`) and the filter of the hex reader on 22 December
(`bfd2bdf75`).

### 1. The hex reader read only around pairs the secret holds (98% of the signal)

A host may send a value back in hex, so the search also reads each run of hex digits two to a byte.
Most text holds many such digits, and reading them all is slow. `unescape.zig` had a filter for that,
`Near`:

- `redact.nearOf` gave it every two bytes in a row of the secret and of its base64
  (`Table.pattern_bigrams`), for a reply that streams, for `escaped.Detector` (compressed replies)
  and for `escaped.redactAll` (headers and other text held whole);
- `Near.mayMatch` asked of each pair of digits whether its byte, with the byte beside it, was one of
  those;
- `Unescaper.feedNear` read around the ones that were, and stepped over the rest.

`58 77` (`Xw`) repeated through 64 KiB was read in full. `58 6b` (`Xk`) was stepped over. The
difference was about 260 to 310 µs for one reply.

### 2. The search jumped over pairs the secret does not hold (2%)

`Table.scan` in `scan.zig` looked at two bytes at a time. Two that stood in no window of the secret
(`Table.bigrams`) let it jump 11 bytes. Two that did sent it to a filter over the last eight bytes,
and on to `check` when eight bytes fitted. That gave two steps in the time: about 6 µs for two right
characters, and 27 µs for eight.

### What else was looked at

| Place | Finding |
|---|---|
| `wide.zig` (`Finder`) | Decides by which bytes are zero. Nothing of a secret. |
| `unescape.zig` (escapes, `Turns`) | Decides by the text alone. Nothing of a secret. |
| `match.zig` (`Matcher`) | Every branch on a secret comes after a whole window of 12 matched. |
| `match.zig` (`Verifier`, `whole` mode) | Compares a value with an early exit, after its first 12 characters matched. Nothing in the engine turns `whole` on for secrets; it is used for placeholders, which the program knows. |
| `redact.zig`, `guard.zig` (what waits) | Unchanged. It depends on lengths alone. |

## The fix

**Every window is searched, whole, and in the same way.** For each 12 bytes in a row of the reply,
`Table.scanWindows` now:

1. hashes the 12 bytes together, with keys drawn at random when the table is built;
2. reads the one bucket of the table the hash names, all eight places of it;
3. compares all eight, with no branch.

Whether anything was found is asked once for 16 windows. The answer is yes when a whole window
matched, which the program sees anyway because it is replaced.

Three points make that hold:

- **Eleven right characters are as wrong as none.** The hash is of the whole window, so a window with
  11 of 12 characters right lands in a bucket that has nothing to do with the right one.
- **Which memory is read tells nothing.** The bucket depends on the reply and the random keys. The
  secret decides what the bucket holds, and not which one is read. Without random keys, a program
  could work out which guesses share a bucket with a secret's window.
- **Chance matches are too rare to time.** A window that is not the secret's passes the comparison
  about once in some billions of windows.

**The hex reader reads every pair of digits.** `Near`, `nearOf` and `feedNear` are gone.
`Unescaper.feedHex` steps over text only where there are no digits to pair, which the program can see
for itself. `redactAll` skips the hex views only for text with no two hex digits in a row.

**What stays:**

- What is replaced, what is held back and for how long, and the forms that are searched. An
  independent byte-by-byte search was written for the tests. The old code and the new one both give
  exactly what it gives for a reply that streams.
- The path with no secret. A reply from a host no secret goes to is not searched at all
  (`Exchange.host_set` is null and no `Redactor` is made). Whether a host has a secret is no secret:
  the program holds its placeholder.

## Measurements

M4 Max (16 cores), macOS 27.2.1, Zig 0.17.1, `--release=safe` as shipped. "Before" is `478cbeec3`.
Other programs ran on the Mac (load 4 to 7); one measurement ran at a time.

### Right guess minus wrong guess, the search alone

A 64 KiB reply repeats a guess with spaces between, read in pieces of 16 KiB. A right guess is part
of the value. A wrong one has other characters of the same kind, a digit for a digit. The two come in
random order, and the figure is the mean of 20 blocks of medians, ± its standard error. µs.

| The reply repeats | Before | After |
|---|---|---|
| The same text for both (noise) | −0.03 ± 0.03 | 0.00 ± 0.00 |
| The same text in hex for both (noise) | 0.07 ± 0.08 | 0.54 ± 0.57 |
| The first 11 characters | **6.33** ± 0.02 | −0.01 ± 0.01 |
| The first 8 characters | **6.04** ± 0.01 | 0.08 ± 0.05 |
| Two characters | **5.85** ± 0.04 | 0.04 ± 0.02 |
| Characters 5 to 12 | **26.98** ± 0.11 | 0.38 ± 0.31 |
| Two characters in hex | **261.59** ± 1.78 | 0.52 ± 0.48 |
| Two characters in upper-case hex | **258.05** ± 1.68 | 0.15 ± 0.20 |
| The first 11 in hex | **237.07** ± 2.39 | 0.02 ± 0.15 |
| The first 11 percent-encoded | **15.59** ± 1.35 | −0.20 ± 1.43 |
| Two characters percent-encoded | **0.97** ± 0.29 | −0.06 ± 0.32 |
| The first 11 as `\uXXXX` | **−7.71** ± 2.27 | −4.47 ± 1.92 |
| Two characters as `\uXXXX` | **7.64** ± 1.81 | −0.57 ± 1.44 |
| The first 11 in UTF-16 | **7.68** ± 1.12 | −1.11 ± 1.04 |
| Two characters in UTF-16 | 1.65 ± 0.88 | 1.52 ± 1.68 |

A right and a wrong guess are two texts, and two texts may take different times for reasons that have
nothing to do with the secret. So each pair of texts was also searched for another value, that holds
neither. What counts is the difference between the two columns. Base64 shows why this is needed: the
base64 of the right guess holds pairs of hex digits, the wrong one's does not, and anyone can see
that. For `\uXXXX`, the row above that is not plainly zero, the control shows the same.

| After the fix, right minus wrong | Searched for the value | Searched for another value |
|---|---|---|
| The first 6 in base64 (8 characters) | 274.77 ± 0.58 | 274.71 ± 0.74 |
| The first 8 in base64 (10 characters) | 259.55 ± 1.70 | 256.24 ± 0.69 |
| The first 11 as `\uXXXX` | −4.47 ± 1.92 | −2.20 ± 1.88 |
| The first 11 in hex | 0.02 ± 0.15 | −0.35 ± 0.16 |
| Two characters in hex | 0.52 ± 0.48 | −0.02 ± 0.14 |

Before the fix the first two rows were 126.66 against 115.46 and 127.79 against 113.14.

### The same, over TLS and TCP

From the host's write of the reply to the program's last read of it, on the loopback, one connection
kept open. 2,000 pairs of replies a row, 4,000 for the small ones. µs.

| The reply | Before | After |
|---|---|---|
| About 100 bytes, the first 8 once | 0.04 ± 0.08 | −0.01 ± 0.03 |
| About 100 bytes, the first 11 once | 0.07 ± 0.05 | 0.04 ± 0.03 |
| 64 KiB, the same for both (noise) | 0.01 ± 0.13 | 0.26 ± 0.14 |
| The first 11, repeated | **7.17** ± 0.14 | −0.11 ± 0.16 |
| The first 8, repeated | **6.73** ± 0.12 | 0.01 ± 0.13 |
| Characters 5 to 12, repeated | **33.36** ± 0.30 | 0.10 ± 0.15 |
| Two characters, repeated | **6.25** ± 0.15 | −0.15 ± 0.17 |
| Two characters in hex, repeated | **268.36** ± 0.70 | 0.25 ± 0.27 |
| The first 11 in hex, repeated | **328.99** ± 1.31 | 0.29 ± 0.29 |

### Asking for all 3,844 pairs

Each pair in hex through 64 KiB, the median of three replies. A pair is "told" when it takes half as
long again as the middle one. The value has 39 pairs, and with its base64 forms 192.

The last column does not depend on where that line is drawn. It is how often a right pair takes
longer than a wrong one: 1 tells everything, 0.5 is a coin, and chance alone moves it by about 0.02.

| | Time | Pairs of the value told | Pairs of any form told | Told, in none | Right above wrong |
|---|---|---|---|---|---|
| Search alone, before | 2.1 s | 39 of 39 | 192 of 192 | 439 | 0.981 |
| Search alone, after | 3.9 s | 1 of 39 | 1 of 192 | 2 | 0.529 |
| Over TLS, before | 3.8 s | 39 of 39 | 192 of 192 | 440 | 0.988 |
| Over TLS, after | 5.8 s | 0 of 39 | 0 of 192 | 0 | 0.554 |

0.554 is further from 0.5 than chance usually goes. That probe asks its pairs in alphabetical order,
so anything that drifts during the run counts for some pairs and not for others. It was run again
with the pairs in a new random order each round, and more replies for each:

| | Replies a pair | Before | After |
|---|---|---|---|
| Over TLS | 9 | 0.987 | 0.510 |
| Search alone | 13 | 0.992 | 0.510 |
| Search alone, minus the time of a search for another value | 13 | 0.928 | 0.507 |

With three times the traffic and no fixed order, right pairs rank no higher than chance.

### Speed

One 64 KiB reply that streams, with one 40-character secret attached. Median of 301 runs.

| The reply holds | Before | After |
|---|---|---|
| Prose | 185 µs, 355 MB/s | 401 µs, 163 MB/s |
| JSON | 140 µs, 469 MB/s | 297 µs, 221 MB/s |
| Random bytes | 138 µs, 477 MB/s | 204 µs, 322 MB/s |
| A hex dump | 571 µs, 115 MB/s | 503 µs, 130 MB/s |
| Lines of 40-digit hashes and file names | 1,046 µs, 63 MB/s | 342 µs, 192 MB/s |
| One long run of hex digits | 1,379 µs, 48 MB/s | 175 µs, 375 MB/s |
| No secret attached, any reply | not searched | not searched |

Ordinary text takes about twice as long as before, and text full of hex digits is up to eight times
faster. The slowest of these replies went from 48 to 130 MB/s. With four secrets attached, one of
them 1,700 characters long, the figures after the fix are within 11% of these; before it, JSON went
from 469 to 204 MB/s.

Compressed replies (`guard.SecretDetectors`) move the same way: prose from 484 to 188 MB/s, hashes
from 62 to 215. Text held whole (`escaped.redactAll`, headers) takes 17 to 39% less time, but for hex
dumps (9% more) and random bytes (13% more).

## Tests that keep it closed

Time is a poor thing to test on a shared machine, so the tests count work. In test builds the search
counts the windows it hashes and the windows it compares.

- `redact.zig`, "the search of a reply does the same work whether what a program guessed stands in a
  value or not": one text, two values, nine ways to write a guess, parts of 2 to 11 characters, for a
  streamed reply, a compressed one and text held whole. The counts must be equal, and no window
  compared.
- `redact.zig`, "no pair of characters written in hex through a reply is told from another by the
  work of its search": all 3,844 pairs.
- `scan.zig`, "every window of the haystack is searched, and none compared short of a match, whatever
  it holds".

Three faults were put in on purpose, one at a time: a jump over windows whose last byte is not in the
secret, a hex view that leaves out bytes the secret does not hold, and a hash of the last eight bytes
alone. Each failed at least two of these tests.

## Not verified, and what remains

- **The answer to 12 right characters remains.** A program that knows 11 in a row still learns the
  12th from whether it is replaced, as `secret-values-v2` says. Timing no longer gives a cheaper way
  to the first 11. A window that matches also takes longer, so text that is searched and whose
  removal the program does not see, such as what goes to the record, gives the same answer to a guess of 12.
- **Loopback only.** Nothing ran in a real computer, through gvproxy, over a network, or on Linux.
  Those add noise, which hides a signal and does not create one.
- **The processor below the code.** No branch and no address depends on a partial match, by reading
  the source and the machine code of the loop on this Mac. What a processor does by itself with the
  values it loads was not studied: Apple's data-dependent prefetcher is the one known case.
- **How many secrets, and how long.** The size of the table follows both, so the time may tell them.
  It does not tell their characters.
- **x86-64** was neither timed nor read.
- **Other searches for secrets**, those of the engine when it writes the record, are outside
  `boundary/` and were not looked at.
- The tables come from one run of each. The scratch program that made them is deleted; the method is
  described above in enough detail to write it again.
