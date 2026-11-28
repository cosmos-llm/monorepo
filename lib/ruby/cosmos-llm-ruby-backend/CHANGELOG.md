# Changelog

## Unreleased

### Backend registry and probing (1126)

- New gem, the Ruby half of the Rust crate `cosmos-llm-backend`.
- `BackendSpec` and its parts (`ArgRule`, `Condition`, `AuthProbe`,
  `ModelSource`, `CapabilityProbe`, `PromptDelivery`, `ResumeSpec`,
  `Steering`) in the Rust serde shape. The built-in specs are the crate's
  `data/backends.json`, read through `DataFiles`. `validate` reports the same
  problems, in the same words, as Rust.
- `Registry` refuses duplicate ids, validates specs, and loads user specs
  from JSON. It skips and reports entries it cannot read.
- `Detector` probes every spec in parallel. Each version, auth, help,
  reject-check and model-list probe has its own timeout and runs in its own
  process group. Results are cached by spec, path, size and mtime.
- `Planner.plan` is pure and returns an `Invocation`. The prompt goes by the
  first allowed method that fits the platform's command-line limits.
  `:supervised` is the default posture and keeps the "don't ask" flags off.
- `BackendProcess.spawn` writes the prompt file, spawns the process and
  feeds stdin from a thread. `wait` returns the exit code and the stderr
  tail.
- `Approvals` builds `Cosmos::Llm::ApprovalRequest`s and reads an approver's
  answer as a `Cosmos::Llm::Decision`, for the protocol drivers that will
  route approvals.
- Tests round-trip `data/backends.json` and the crate's `turn`, `detected`
  and `invocation` goldens, plan the golden turn to the golden invocation,
  and port the crate's fake-CLI tests.
