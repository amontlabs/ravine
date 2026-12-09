# Conversation text and provider-sent reasoning in the record

## The choice

An agent's part, 9 December 2026. Midway through a long session an agent edits its system
instructions or tool list, or finishes a run with a short reply after emitting plaintext thinking,
a provider-synthesized reasoning summary, or a large opaque reasoning item. `conversation-text-kept`
and `hidden-reasoning-stays-closed` settle the policy, and `message-identity-keyed` settles how
messages and instruction sections are keyed, yet no feature builds the actual text and reasoning
capture into the recorder, Traffic, receipts and `ravine`.

The options:

- Keep keyed-hash blob storage and three generic reasoning slots in the core recorder, filled by
  provider reading maps (recommended). Only the boundary and recorder see wire bytes as facts,
  strip secret values before writing (`secret-never-written-down`), deduplicate messages, top-level
  system instructions and tool definitions by keyed hash (`message-identity-keyed`,
  `bulky-content-once`), evict retained text right after recordings under `size-limit-on-the-record`
  (also keeping `size-limit-removes-no-line` once `record-size-limit` is taken), and render retained
  text and provider summaries apart from facts in Traffic, receipts and `ravine`
  (`report-never-stored-as-fact`, `never-shown-as-a-fact`). Every wire JSON field path lives in
  provider reading maps (`grammars-in-core-vocabularies-in-extensions`,
  `reading-maps-and-provider-extensions`), leaving zero provider field names in core. It costs disk
  space for retained prompt and reply text up to the configured record size limit.
- Hardcode provider JSON paths for messages, system prompts and reasoning in the core recorder. It
  costs core releases every time a provider adds or renames a reasoning field and violates
  `grammars-in-core-vocabularies-in-extensions`.
- Leave conversation text and reasoning storage to an extension. It costs boundary guarantees: an
  extension does not sit in the pre-write secret-scrubbing path on every read host or integrate
  with core keyed-hash deduplication and record eviction.

Recommended: take it. Core owns blob storage, secret scrubbing, eviction and three generic
reasoning slots (`reasoning_text`, `reasoning_summary`, `sealed_reasoning_bytes`), while provider
reading maps supply every wire JSON path.
