# Extensions shipped with Ravine

Each folder here is one extension Ravine ships, as the plain JSON file `manifest.json` and the files
it names beside it. These files use the same manifest as an extension anyone else writes, and you
can read each one before you enable it. None is enabled until you enable it.

| Folder | Hosts allowed | Hosts read by default | Secret template |
|---|---|---|---|
| `anthropic` | `api.anthropic.com` | `api.anthropic.com` | `ANTHROPIC_API_KEY` |
| `openai` | `api.openai.com`, `chatgpt.com` | both | `OPENAI_API_KEY` |
| `google` | `generativelanguage.googleapis.com` | the same | `GEMINI_API_KEY` |
| `github` | `github.com`, `api.github.com`, `codeload.github.com`, `objects.githubusercontent.com`, `raw.githubusercontent.com` | `api.github.com` | `GITHUB_TOKEN` |
| `npm` | `registry.npmjs.org` | none | `NPM_TOKEN` |
| `pypi` | `pypi.org`, `upload.pypi.org`, `files.pythonhosted.org` | none | `PYPI_TOKEN` |

GitHub reads only its API by default: git and downloads from the other four hosts reach the
computer without the boundary ending their encrypted connections. A secret is swapped in only on
a host that is read, so adding `GITHUB_TOKEN` for `github.com` also asks to read `github.com`.
GitHub's template names no known beginning, since its tokens begin in several ways (`ghp_`,
`github_pat_`, `ghs_`). PyPI's token goes to `pypi.org` and to `upload.pypi.org`, where
`twine upload` sends packages.

## The model providers

Anthropic, OpenAI and Google also ship how Ravine reads their model calls, a rule for each tool the
provider runs on the web, and a panel of their calls for the Traffic screen:

| Folder | Reading maps | Rules | Panels |
|---|---|---|---|
| `anthropic` | `messages.rvn` | allow `web_search_…`, hold `web_fetch_…` | `traffic.json` |
| `openai` | `responses.rvn`, `chat.rvn` | allow `web_search…` on `api.openai.com` and on `chatgpt.com`, allow `search_model` on `api.openai.com` | `responses-traffic.json`, `chat-traffic.json` |
| `google` | `gemini.rvn` | allow `googleSearch`, `googleSearchRetrieval` and their snake-case names, hold `urlContext` and `url_context` | `traffic.json` |

A reading map (`.rvn`) says which keys of a provider's JSON Ravine reads and which facts it writes
into the record, such as `tool_declared index=0 runs=provider kind=web_fetch_20250910
name=web_fetch` for a request that turns on Anthropic's web fetch. Nothing in it runs: the engine
compiles it when it loads it and refuses one that could loop or read out of bounds. Its language
is written up in `engine/src/helper/decoders/rmap/README.md`. These four files are the only copy:
the engine's decoders embed them from here.

A rule matches the kind a reading map gives a declared tool. Anthropic writes a version after the
name, so its rules match the beginning (`web_fetch_` for `web_fetch_20250910`); OpenAI's
`web_search`, `web_search_preview` and Chat Completions' `web_search_options` all begin with
`web_search`, and a model that searches the web, such as `gpt-4o-search-preview`, is the kind
`search_model`; Google names a tool by its key and puts no version after it, so its rules match the
whole key (`urlContext`, never `urlContextual`). No rule matches a tool of the program, whatever
name the program gives it: the engine's tests read requests with each map and check which rules
apply to each tool. A request that turns on web fetch, or Google's URL context, is held until you
answer the rule's question:

```text
Let Anthropic fetch web pages for this call? The request turns on web_fetch, which reads any
address from Anthropic's servers, outside the hosts this computer allows.
```

OpenAI has no tool of its own for fetching a page apart from its web search, so its extension
holds nothing.

A panel (`.json`) is what the Traffic screen shows of these calls, worked out by the engine from
the record, so the app and the `ravine` command show the same numbers. Each keeps the calls of its
format (`"from": { "format": "anthropic-messages" }`) and shows the calls and their tokens, how
many calls turned on each web tool, by the kind the reading map gave it and never by the name the
program chose, how many had a tool the provider or the program ran, a table by model and the last
calls. Its language is written up in `engine/src/panels/spec.zig`.

These extensions are data only: Ravine reads them directly and makes no computer for them. The
engine embeds these files when it is built (`engine/src/extensions/registry.zig`), and the app
reads the same manifests to fill its forms (`app/Sources/RavineAppCore/ExtensionPresets.swift`).
Both read the cases of `engine/src/extensions/parity_corpus.json` and must refuse each one for the
same reason, at the same place, or show every grant it brings in the same words, line for line.

Built so far: reading and refusing manifests, the grants they show, importing, and the plan of
what enabling would change, in the engine; compiling the shipped reading maps and showing the
shipped panels over the record, in the engine's tests; reading the same manifests and filling the
Add Host and Add Secret forms, in the app's model. Not built yet: a `ravine extensions` command,
the app's screens for them, applying a plan to a computer, the boundary holding a request by an
extension's rule, and the boundary reading traffic with the shipped maps in place of its own
decoders.

## The manifest

`extensions/anthropic/manifest.json`:

```json
{
  "v": 1,
  "kind": "declarative",
  "id": "anthropic",
  "name": "Anthropic",
  "about": "The Anthropic API: its host, an API key template, the reading map of its Messages calls, a rule for each of its web tools and a Traffic panel.",
  "presets": {
    "hosts": ["api.anthropic.com"],
    "read": ["api.anthropic.com"],
    "secrets": [
      {
        "template": "anthropic-api-key",
        "env_var": "ANTHROPIC_API_KEY",
        "hosts": ["api.anthropic.com"],
        "places": ["header:x-api-key", "authorization:Bearer"],
        "known_prefix": "sk-ant-"
      }
    ]
  },
  "rules": [
    {
      "id": "allow-anthropic-web-search",
      "when": { "host": "api.anthropic.com", "fact": "tool_declared", "kind": { "versioned_prefix": "web_search_" } },
      "action": "allow"
    },
    {
      "id": "hold-anthropic-web-fetch",
      "when": { "host": "api.anthropic.com", "fact": "tool_declared", "kind": { "versioned_prefix": "web_fetch_" } },
      "action": "hold",
      "ask": "Let Anthropic fetch web pages for this call? The request turns on web_fetch, which reads any address from Anthropic's servers, outside the hosts this computer allows."
    }
  ],
  "decoders": ["messages.rvn"],
  "panels": ["traffic.json"],
  "tools": []
}
```

| Key | Holds |
|---|---|
| `v` | `1`, the only version Ravine reads |
| `kind` | `declarative`: an extension of data only, which needs no computer |
| `id` | the extension's name in commands and file names: `a-z`, `0-9` and `-` between them |
| `name`, `about` | what the app and the command line show |
| `presets.hosts` | the hosts enabling the extension allows; they fill the Add Host form |
| `presets.read` | the hosts among them whose traffic is read by default |
| `presets.secrets` | templates for the Add Secret form: a name, the variable, the hosts the secret goes to, where in a request it goes, and how every value begins. A template holds no value. Its `places` fill the form and are shown; the boundary does not yet limit a secret to the places of its template |
| `rules` | rules that allow, hold or deny a request: `{"id", "when": {"host", "fact", "kind"}, "action", "ask"}`, on a host of `presets.hosts`. A rule that holds has an `ask`, the question the hold asks, and no other rule has one |
| `decoders` | file names of decoders beside the manifest, ending in `.rvn` |
| `panels` | file names of panels beside the manifest, ending in `.json`, or panels written in place with an `id` and a `title` |
| `tools` | empty: an extension of data only runs no program, so it uses no tool |

A rule written in a manifest:

```json
{
  "id": "hold-anthropic-web-fetch",
  "when": { "host": "api.anthropic.com", "fact": "tool_declared", "kind": { "versioned_prefix": "web_fetch_" } },
  "action": "hold",
  "ask": "Allow provider-side web_fetch on api.anthropic.com?"
}
```

## What Ravine refuses

Ravine reads a manifest whole or refuses it whole, and names the reason and where, such as
`presets.hosts[2]`. The app refuses exactly what the engine refuses, for the same reason and at
the same place. Ravine refuses a manifest that:

- is larger than 64 KiB, or is not strict JSON in UTF-8, in its panels too: a trailing comma, an
  escape JSON does not have, half of a surrogate pair, a number such as `01` or `1.`, a byte
  order mark, or another encoding such as UTF-16 is refused;
- names one key twice in an object, however the key is written (`"ho\u0073ts"` is `"hosts"`).
  Keys are compared by their bytes, so `é` written as one character and as `e` with an accent
  are two keys;
- has a key this version does not have, a `v` other than the integer `1` (`1.0` and `1e0` are
  refused), a `kind` other than `declarative`, or a value of the wrong type, `null` included;
- has a name, description, question or panel title that is empty, too long, or holds a control,
  invisible or direction-changing character;
- names any tool;
- lists a host that is not a public DNS name: an IP address, a single label such as `intranet`,
  a wildcard, a port, upper case, or a name under `localhost`, `local`, `internal`, `lan`,
  `home.arpa` or another private or reserved zone;
- reads a host, sends a secret to a host, or sets a rule on a host, that it does not allow;
- names a variable outside `A-Z`, `0-9` and `_`, or one programs read to find, load or start
  code, to know the user, or to choose their proxy or certificates, such as `PATH`,
  `NODE_OPTIONS`, `HTTPS_PROXY` or one beginning with `LD_` or `DYLD_`;
- lists one place, decoder or panel twice (`header:X-Key` and `header:x-key` are one place);
- puts a secret anywhere but the boundary's places: `header:<name>`, `authorization:<scheme>`,
  `query:<name>`, `cookie:<name>`, `basic-password` or `path-segment`;
- gives a rule an action other than `allow`, `hold` or `deny`, or an `ask` where it does not hold;
- points a decoder or panel at anything but a plain file name beside it, so neither `..` nor `/`;
- goes over a limit: 32 hosts, 8 secret templates, 64 rules, 16 decoders, 16 panels, a panel
  nesting 8 levels deep, the manifest 12 levels deep, or 4096 values;
- takes the id of an extension Ravine ships.

## Importing and enabling

Importing an extension changes nothing. Ravine keeps the manifest and shows what it would grant:
the hosts it allows and reads, its secret templates, each rule with its action and question, its
decoders and panels, that it needs no computer, and the SHA-256 of the manifest. No host, reading
default or rule is added to any computer. An import is kept as a file of its own, and Ravine never
writes over a file it did not import itself. When the file cannot be made to last, the import is
undone and refused (or, if it cannot be undone either, kept, and the failure is said); a removal
whose file is gone removes the extension even then.

Enabling it on a computer first shows what that computer could then do that it cannot do now:
the hosts it does not allow or read yet, and the rules it does not have. A rule whose id the
computer has from an earlier version of the extension, but which says something else, is a new
rule and replaces the old one. When the extension grants nothing new, it is enabled in one step
with nothing to show: a rule that holds or denies takes away rather than grants, but replacing a
hold or a deny grants. Enabling takes back the SHA-256 that was shown, so a manifest that changed
since is shown again before it is enabled. A secret template is never applied on its own:
it only fills the Add Secret form, and you type or paste the value.
