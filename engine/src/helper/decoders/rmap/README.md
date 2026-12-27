# Reading maps

A reading map says what Ravine reads from one model format: which keys of the JSON it looks at,
what it keeps of them, and which facts it writes into the record. Ravine compiles a map when it
loads it (`compiler.zig`) and follows it over its own JSON and event readers (`vm.zig`).
Nothing in a map runs: it names keys, registers and facts.

The four maps of the formats Ravine reads today ship in the extensions of their providers, beside
each `manifest.json`: `extensions/anthropic/messages.rvn`, `extensions/openai/responses.rvn`,
`extensions/openai/chat.rvn` and `extensions/google/gemini.rvn`. The build embeds those files and
nothing else (`providers.zig`). They are the only decoders of model calls: the boundary reads every
call with the map of its format (`../decoders.zig`). `parity_test.zig` holds every sample, test
case and fuzz seed to what the hand-written decoders the maps replaced read of it, byte for byte.

## A map, line by line

A short map that reads a model's name and counts the items of a request:

```text
reading demo
route ends "/v1/demo"
framing json, events, messages

request {
  scratch 256
  twice model
  doc counter items

  on string model { whole { fact model_asked text } }
  on begin items if object and at(1) { add items 1 }
  on document end { account messages items }
}
```

For `{"model":"m","items":[{},{}]}` it writes `model_asked=m` and the account line
`messages=2`. Written `{"model":"a","model":"b"}`, it also writes `twice=model` between the two
model facts, because a key written twice may be read differently by two readers.

- `reading` names the format, as the record writes it.
- `route ends` lists the endings of the paths the map reads. `model between "/models/" and ":"`
  takes the model from the path: the text between the last `/models/` and the last `:` after it.
- `framing` lists how a body may come: one JSON document (`json`), server-sent events with one
  document each (`events`), or WebSocket messages with one document each (`messages`). A body
  that is no JSON is read by a wire reader, as the events of one JSON document: Git's pkt-lines
  (`git_pktline`, `{"commands":[{"old","new","ref","capabilities"}]}`, or `want`, `have`,
  `shallow`, `deepen`, `filter` for a fetch), a form (`form_urlencoded`, one object of its
  fields, decoded) or a JSON Web Token (`jwt_claim`, `{"header":{…},"payload":{…}}`). A map read
  through a wire reader takes no value as written: `on raw` is refused there.
- `request { … }` and `reply { … }` read each side of a call. A side starts with its
  declarations, then its rules.

## Declarations

| Line | What it declares |
|---|---|
| `envelope response` | A key whose object holds what is read at the root, when the path starts with it. A path in a rule is matched with the envelope taken off. |
| `scratch 256` | How many bytes of a string read whole are kept (`whole`). |
| `twice a, b` | The keys for which a key written twice in one object writes a `twice` fact. |
| `doc KIND NAME [BYTES]` | A register set back at the end of each document. |
| `body KIND NAME [BYTES]` | A register kept for the whole body. |
| `u32 NAME` | A number the map sets to hand an index to a procedure. |
| `declared name R reset A, B` | Where a tool declared with `declare` takes its name, and the registers it sets back after. |
| `classify NAME [of SOURCE] { … }` | A table of choices that says who runs a tool. |
| `proc NAME { … }` | Operations written once and used with `do NAME`. |
| `when NAME = CONDITION` | A condition written once and used by its name. |

The kinds of register:

| Kind | Holds |
|---|---|
| `counter` | A count that only grows, until set back. |
| `flag` | Yes or no. |
| `text` | A short text. Pieces written to it are joined; what does not fit its bytes is cut, and it says so. |
| `slot` | A text with four states: `absent` until written, `one` once written with a string that fits, `cut` when that string did not fit, and `unclear` once written twice, or written with anything but a string. |
| `index` | A number of the document that fits in 32 bits, or nothing. |
| `bits` | 64 bits, one for each call under way. |

A `slot` is how a map reads a field that decides what a request may do, such as the `type` of a
tool, or whether a block of a reply is a call, such as the `type` of Anthropic's content block or of
an item of OpenAI's Responses: a reply's block whose type is unclear is told as a call of a kind no
one knows rather than hidden. `{"type":"custom","type":"web_search_20250305"}` makes the slot `unclear`, and a slot in any
state but `one` matches no string, in a condition or in a table, so only the `else` arm of a table
holds for it, which must say `unknown`. Three rules keep a map from letting a duplicate key, a
number in place of a string or a cut text pass as a known kind:

- a table of the request reads a slot, never a text, whose pieces are joined;
- a slot a rule takes at a path is taken there on every value event (`string begin number bool
  null`): for each event, the rules tried in order reach a rule with no condition that takes the
  slot outside any `if` at every path the slot is taken at, before any rule that could take that
  event at one of those paths without writing the slot. A rule that takes the slot at only some of
  them, such as `tools.type` before `tools.*`, does not end the search. So `{"type":{"a":1}}` makes it `unclear` and never leaves it `absent`, and every piece
  of a string is written. `take` is refused inside `whole`, which sees only the last piece;
- a match on a slot holds only while the slot is `one`, and a table reading a slot that is `cut`
  or `unclear` gives `unknown` whatever its arms' conditions say.

A table may read the string read whole (`classify NAME of text`) only inside `whole`, and it gives
`unknown` unless it is read on the last piece and `whole` kept each piece of the string once, in
order from the first, and cut none. `R == text`
holds on the same terms. Each string's first piece starts the scratch again.

## Rules

```text
on EVENTS PATH [, PATH …] [if CONDITION] { OPERATIONS }
```

The events are `begin` and `end` of an object or an array, `string` (each piece of a string, as it
arrives), `number`, `bool` and `null`. A path is the keys from the root to the value, with the
levels of arrays left out: in `{"tools":[{"type":"x"}]}` the string `x` is at `tools.type`.

| In a path | Matches |
|---|---|
| `usage.input_tokens` | Those keys, in that order. |
| `(content_block\|content).type` | Either key at that place. |
| `tools.*` | Any key at that place. |
| `^type` | From the root, with the envelope not taken off. |

For each value the rules of the side are tried in order, and the first whose event, path and
condition match runs. What an operation or a condition reads must be given by every event of its
rule: `capture` only on `begin`, a string's `piece`, `len`, `last`, `empty` and `whole` only on
`string`, `count` only on `number`, `value` only on `bool`, `object` and `array` only on `begin`
and `end`. `on raw { … }` runs for each piece of a value taken whole with `capture`,
`on document end { … }` after a document was read whole, and `on body end { … }` once the body
ended.

## Conditions

`and`, `or`, `not` and parentheses join these:

| Condition | Holds when |
|---|---|
| `object`, `array` | The container that begins or ends is one. |
| `first`, `last`, `empty` | The piece of the string is its first, its last, or is empty. |
| `base64` | Every byte of the string piece is a base64 / base64url character (`A-Za-z0-9+/_-=`) or line wrap (`\r`/`\n`). |
| `cut` | Inside `whole`: the string did not fit. |
| `wrapped` | The path starts with the envelope. |
| `key` | The text of the key was short enough to keep (48 bytes). |
| `at(N)` | The value is inside an array that N keys after the envelope lead to. `at_root(N)` counts from the root. |
| `R` | A flag is set, a text or a slot was written, a counter is not 0, an index is present. |
| `R.set`, `R.cut` | A text was written, or was cut. |
| `R absent` (`one`, `cut`, `unclear`) | The slot is in that state. |
| `R == "a" "b"`, `text == …`, `key == …` | The text is one of them. A text that was cut equals none. |
| `starts`, `ends`, `versioned` | It starts or ends with one of them, or is one of them followed by digits only. |
| `contains_ci`, `starts_ci`, `ends_ci`, `basename_starts_ci` | The same in any case; the last reads the part after the last `/`. |
| `R == text` | The text register holds exactly the string read whole. |
| `R[INDEX]` | The bit of that index is set. |
| `under PATH` | The path from the root starts with that path. |

## Operations

| Operation | Does |
|---|---|
| `whole { … }` | Keeps the string's pieces in the scratch, and runs its operations once the last piece came, with the string as `text`. |
| `add R VALUE` | Adds text to a text register (`piece`, `text`, `key`, a string or a register), or a number to a counter (`len`, `count`, a number or a counter). |
| `set R`, `unset R`, `set R = VALUE` | Sets a flag, a text, a counter, a `u32`, or an index from the number read (`count`). `set open[i]` and `unset open[i]` set and clear a bit. |
| `reset A, B` | Sets registers back. |
| `take S`, `other S`, `mark S` | Writes a slot: the value read (a string's piece, or any other value as no string), a value that is no string, or one write with no text. A string is one value, however many pieces the network cuts it into: `mark S` run again for a later piece of it writes nothing more, and two `mark S` run for one piece are two writes. |
| `capture` | On `begin`: the value's bytes, as written, go to `on raw`. |
| `fact …`, `account …` | Writes a fact, or a line of the program's account (`../facts.zig`). A fact of `text` that was cut is followed by `cut=` and its name. |
| `declare RUNNER KIND` | Writes a `tool_declared` fact and counts the tool: `program`, `provider`, `unknown`, or a table's answer. |
| `if … { } else if … { } else { }` | Runs one of them. |
| `do NAME` | Runs a procedure declared before. |

An index is a list tried in turn: `output_index or at_root(1) or 0` takes the index read, else the
element of the array under the first key, else 0. The last one must always be present.

## Tables of choices

```text
classify tool_kind of tool.kind {
  absent -> program
  == "custom" -> program
  versioned "bash_" "text_editor_" "computer_" "memory_" -> program
  starts "web_search_" "web_fetch_" "code_execution_" -> provider
  else -> unknown
}
```

The arms are tried in order. An arm with a match holds only when the slot is `one`. The last arm is
`else -> unknown`; a table without it is refused when the map is compiled.

## Bounds

A map is refused when it is compiled if it breaks one of these. The refusal names the line and says
what is wrong there (`why.zig`):

- at most 127 keys, and 2048 bytes of text registers on each side;
- no loop: every jump goes forward, a procedure or a condition names only those declared before
  it, and a table names only tables before it;
- one value read costs at most 256 steps, and reads, compares, copies or writes at most 32 KiB:
  every rule tried for it and the longest body run whole, each match counted by the bytes it may
  read;
- a string matched is at most 64 bytes, and a text matched holds at most 256;
- a compile reads at most 64 Ki tokens and 512 KiB of text, procedures and named conditions read
  where they are used included;
- each side that is declared holds at least one rule or block, and the two sides share no
  register, rule or table;
- no arm of a table but the last holds for anything, in every table declared, used or not;
- every register, key, string and table it names exists, is of the kind it is used as, and
  belongs to the side that uses it;
- no text is written from itself;
- every procedure is used, so that every line of the map is checked.

A stream read with a map holds the same fixed state whatever it reads: about 3 KiB of registers and
text, beside the walker of the JSON reader. Nothing is allocated while it reads.
