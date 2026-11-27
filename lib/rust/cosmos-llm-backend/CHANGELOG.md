# Changelog

## Unreleased

### Added

- `BackendSpec`: a coding-agent CLI as a data-only serde IR, with
  executables and fallbacks, version and auth probes, a static or command
  model list, capability probes (`help` and `reject_check`), an argument
  template of conditional rules with placeholders, prompt delivery methods,
  stream format, approval routing, MCP injection and resume mode.
  `BackendSet` is the versioned file envelope.
- Built-in specs for Claude Code, Codex, OpenCode and Gemini CLI in
  `data/backends.json`, with a TrongoScript twin.
- `Registry`: specs by id. Refuses duplicate ids, validates each spec, and
  loads user specs from JSON or `.trongo`, skipping and reporting entries it
  cannot read.
- `Detector`: finds each executable and probes version, auth, capabilities
  and models in parallel, with a timeout per probe and each backend isolated.
  Results (`Detected`) are cached by spec, path, size and modification time.
- `plan`: turns a spec, a `Detected` and a `Turn` into an `Invocation`. The
  prompt goes by the first method that fits, so a prompt too large for the
  command line goes by stdin. `Posture::Supervised` is the default and keeps
  the "don't ask" flags off; supervised turns that use tools are refused for
  backends that cannot route approvals.
- `spawn`: starts an `Invocation`, writes stdin in the background and keeps
  the stderr tail.
