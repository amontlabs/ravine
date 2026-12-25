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
| `local-model` | none | none | none (it asks to reach port 11434 for Ollama and port 1234 for LM Studio on your Mac) |

GitHub reads only its API by default: git and downloads from the other four hosts reach the
computer without the boundary ending their encrypted connections. A secret is swapped in only on
a host that is read, so adding `GITHUB_TOKEN` for `github.com` also asks to read `github.com`.
GitHub's template names no known beginning, since its tokens begin in several ways (`ghp_`,
`github_pat_`, `ghs_`). PyPI's token goes to `pypi.org` and to `upload.pypi.org`, where
`twine upload` sends packages.

## The local model

`local-model` is for a model that runs on your Mac, through Ollama (port 11434) or LM Studio
(port 1234). It names no host and holds no secret. It asks to reach each port on your Mac, and it
brings the rules that say what a computer may ask once you grant it one of them:

- Ollama: allow `GET /api/tags`, `/api/version` and `/v1/models`; allow `POST /api/chat`,
  `/api/generate`, `/api/show` and `/v1/chat/completions` only when the body's `model` is one of
  `llama3.2`, `llama3.1`, `qwen3`, `qwen2.5-coder`, `gemma3`, `mistral`, `deepseek-r1` and
  `gpt-oss`, alone or followed by `:` and a tag (`gemma3:27b`); deny `/api/pull`, `/api/push`,
  `/api/delete`, `/api/create`, `/api/copy` and `/api/blobs/`; deny any call to an inference route
  whose `model` ends with `-cloud` or `:cloud`, since a model of that name runs in the cloud;
- LM Studio: allow `GET /v1/models` and `POST /v1/chat/completions`.

A model name that is not listed is denied. You add your own, such as `phi4`, with a rule of your
own on the same port, a `model` field and the name. A body that does not name its model once, as
a string (not JSON, no `model`, `model` twice), is never read as naming a listed one. No rule
rewrites a body to make a call pass.

Enabling the extension adds these rules and shows each port on a line of its own:
`Asks to reach port 11434 on your Mac (Ollama)`. It never grants a port: that is the separate call
that lets one computer reach one port, and it is yours to make.

A rule that names only the service lets every call through: the computer can ask the service to
do anything it supports, including sending your data on, for example through a model that runs in
the cloud.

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
apply to each tool. On a limited computer, a request that turns on web fetch, or Google's URL
context, is held until you answer the rule's question:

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
fills its forms from the extensions the engine lists
(`app/Sources/RavineAppCore/ExtensionCatalog.swift`). The app's own reader of manifests
(`app/Sources/RavineAppCore/ExtensionPresets.swift`) and the engine both read the cases of `engine/src/extensions/parity_corpus.json` and must refuse each one for the
same reason, at the same place, or show every grant it brings in the same words, line for line.

Built so far: `ravine extensions` and the app's Extensions panel list, inspect, import, install,
disable, enable and remove extensions. Installing or enabling one adds its hosts and its rules to
the computer as one change. The boundary reads model calls with the shipped reading maps, and
applies an extension's rules to what it reads; a rule on a tool the provider runs is applied on a
limited computer only. `ravine panels` and the app's Traffic screen show the panels. The Add Host
and Add Secret forms are filled from the extensions the engine holds. Not built yet: using the
reading maps of an extension you import, and its panels kept in files beside the manifest. Both are
checked at import and not kept, which `ravine extensions import` says. A panel written in the manifest itself is shown.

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
| `presets.services` | the services of your Mac the extension asks to reach, at most 8: `{"id", "name", "port"}`, the id written as an extension's, the name as the other names, the port from 1024 to 65535 (`127.0.0.1` on your Mac), no id or port twice. Each is shown on a line of its own when you look at what enabling would change, and enabling never grants one |
| `rules` | rules that allow, hold or deny a request: `{"id", "when", "action", "ask"}`. A rule is on a host of `presets.hosts`, with `when` `{"host", "fact", "kind"}`, or on a service of `presets.services`, with `when` `{"service", "method", "path", "field"}` and no `host`, `fact` or `kind`. A rule that holds has an `ask`, the question the hold asks, and no other rule has one |
| `decoders` | file names of decoders beside the manifest, ending in `.rvn` |
| `panels` | file names of panels beside the manifest, ending in `.json`, or panels written in place with an `id` and a `title` |
| `tools` | empty: an extension of data only runs no program, so it uses no tool |

A rule on a service names the port in `service` (one of `presets.services`) and, to narrow it,
any of these, which a rule on a host does not take:

| Key | Holds |
|---|---|
| `method` | a method, capital letters, such as `POST` |
| `path` | a path prefix, starting with `/`, that reads the same to every host: no `.` or `..` segment, escaped or not, no `;`, no back slash and no escaped `/` or `\`, in visible ASCII |
| `field` | `{"key", "equals" or "prefix" or "suffix": [...]}`: a top-level key of the request's JSON body, and one comparison with 1 to 8 values of 1 to 64 visible ASCII bytes that hold no `"` or `\`. A body that is not one JSON object, is over 16 MiB, or has a top-level key holding a NUL names no key clearly: no allow matches it, and every hold or deny does. Otherwise an allow matches only when the body names the key once, as one string, and the string compares true with one of the values; a hold or a deny matches unless the body names the key once, as one string of 1 to 64 visible ASCII bytes, and the string compares true with none of them, capitals and small letters alike |

A rule that names only its `service` has no `method`, `path` or `field`, so it matches every call
to the service.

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
the same place. `ravine extensions import` and the app also say the line and what is wrong there.
Ravine refuses a manifest that:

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
- sets a rule on a service that `presets.services` does not name, gives a port outside 1024 to
  65535 or one that is not an integer, gives a rule a `service` and a `host`, `fact` or `kind`, or
  gives a rule on a host a `method`, `path` or `field`;
- writes a method that is not capital letters, a path that does not read the same to every host,
  or a `field` that has no key, names no comparison or two, or has no value, more than 8, a value
  twice or one that is empty, over 64 bytes or not visible ASCII;
- names a variable outside `A-Z`, `0-9` and `_`, or one programs read to find, load or start
  code, to know the user, or to choose their proxy or certificates, such as `PATH`,
  `NODE_OPTIONS`, `HTTPS_PROXY` or one beginning with `LD_` or `DYLD_`;
- lists one place, decoder or panel twice (`header:X-Key` and `header:x-key` are one place);
- names a secret's place in no form of the boundary's: `header:<name>`, `authorization:<scheme>`,
  `query:<name>`, `cookie:<name>`, `basic-password` or `path-segment`;
- puts a secret where the boundary puts none today. It puts one at `authorization:Bearer`,
  `authorization:token`, `header:x-api-key`, `header:x-goog-api-key`, `header:api-key`,
  `basic-password` and `query:key`;
- makes a rule on a host of another fact than `tool_declared`, the one a computer takes a rule on;
- gives a rule an action other than `allow`, `hold` or `deny`, or an `ask` where it does not hold;
- gives a rule an id that begins with `ask-`, which Ravine keeps for the rules your answers add;
- asks a question that holds a double quote or a backslash, or names a tool's kind longer than 64
  characters;
- points a decoder or panel at anything but a plain file name beside it, so neither `..` nor `/`;
- goes over a limit: 32 hosts, 8 secret templates, 8 services, 64 rules, 16 decoders, 16 panels,
  8 values of a field, a panel nesting 8 levels deep, the manifest 12 levels deep, or 4096 values;
- brings more than a computer takes of one extension: its hosts, its read hosts and its rules are
  at most 32 together;
- takes the id of an extension Ravine ships. When a later Ravine ships the id of one you imported
  before, yours is passed over, and the others are read as before.

The places a secret is put in today, the fact of a rule and the 32 together are checked at the
import: an extension imported before they were still loads.

An import sends the engine the manifest alone. Before that, `ravine extensions import` and the app
check the reading maps and the panels the manifest names, in the folder it is in, and the panels
written in it. When Ravine would refuse one, or when a map or a panel file is a link, nothing is
imported, and you are told the file, the line when it is known, and what is wrong. A file that is
not there or cannot be read is passed over. The engine does not make this check itself, so a manifest that reaches it
another way, such as through `ravine extensions import -`, which reads no file, is taken without its
files being read.

## Importing and enabling

Importing an extension changes nothing. Ravine keeps the manifest and shows what it would grant:
the hosts it allows and reads, its secret templates, each rule with its action and question, its
decoders and panels, that it needs no computer, and the SHA-256 of the manifest. No host, reading
default or rule is added to any computer. An import is kept as a file of its own, and Ravine never
writes over a file it did not import itself. When the file cannot be made to last, the import is
undone and refused (or, if it cannot be undone either, kept, and the failure is said); a removal
whose file is gone removes the extension even then.

Enabling it on a computer first shows what that computer could then do that it cannot do now:
the hosts it does not allow or read yet, the rules it does not have, and each service of your Mac
it asks to reach that the computer cannot reach yet. A service is only shown: enabling installs
rules and never grants a port. A rule whose id the
computer has from an earlier version of the extension, but which says something else, is a new
rule and replaces the old one. When the extension grants nothing new, it is enabled in one step
with nothing to show: a rule that holds or denies takes away rather than grants, but replacing a
hold or a deny grants. Enabling takes back the SHA-256 that was shown, so a manifest that changed
since is shown again before it is enabled. A secret template is never applied on its own:
it only fills the Add Secret form, and you type or paste the value.
