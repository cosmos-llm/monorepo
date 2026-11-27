# Changelog

## Unreleased

### Added

- Initial release, porting the adapters from the Ruby `cosmos-llm-predict` gem.
- `Adapter` trait: `format` and `parse` with defaults built from
  `format_instructions`, `render_inputs`, `render_demo_outputs`, and `extract`;
  `request_params` for extra request-body fields.
- `ChatAdapter`, laying fields out under `[[ ## name ## ]]` headers.
- `JsonAdapter`, asking for a single JSON object and finding it bare, fenced,
  or inside prose; `JsonAdapter::native` also sends the output schema as
  `response_format`.
- `AdapterPlugin` registry with built-ins `chat`, `json`, and `json_schema`;
  `adapter(name)` builds one by name.
- `AdapterError::Parse` carrying the failed reply, for correction turns.
- `json_stream` module for replies holding several JSON objects.
- `Message`, a minimal role/content message serializing like the client
  crate's.
- `cosmos-llm-adapter` CLI (`cli` feature) with `format`, `parse`, and
  `plugins` subcommands.
- `tagged` module: `TaggedStreamParser`, a streaming parser for XML-ish
  tagged replies driven by a `TaggedGrammar` IR. Tags declare typed
  attributes (string, boolean, integer and number ranges, enums; a number's
  maximum may come from an enclosing tag's attribute), allowed and required
  children, tags that must close first, a per-parent count, text or raw
  bodies, and a UTF-8 byte cap. `feed` and `finish` return `Open`, `Body`,
  `Close` and `Warning` events, identical under any chunking. CDATA is
  unwrapped and never searched for tags. Recoverable problems are warnings
  (`unknown_tag`, `value_clamped`, `duplicate_tag`, ...) unless the parser is
  `strict`; structural ones are `TaggedParseError`s.
- `TaggedAdapter`, registered as `tagged`: each output field in its own
  `<name>` tag, with CDATA when a value holds its own close tag.
- `trongo` feature, on by default: `trongo::from_trongo` / `to_trongo` for
  the IRs, with JSON and TrongoScript golden files for a critique-format
  grammar and its events.
