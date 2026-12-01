# Cross-language TODO: features from open-design

These files come from a survey of the AI-related parts of
[open-design](https://github.com/nexu-io/open-design), an AI design-agent
workspace in TypeScript. The checkout read was commit `10f3f96`
(2026-11-27), at `content-pipeline/inspirations/open-design`. It is not
yet under `external/`. Clone it to `external/open-design` if you want the
cited paths to resolve from here.

Most of these features belong in both the gems and the crates, so they live
here rather than in `ruby/TODO/` or `rust/TODO/`. Each file names its target
gem and crate.

## Conventions

- **File names** are `YYYYMMDD-HHMM-slug.md`, as in `ruby/TODO/`. Inside these
  files, `-1103` means a file in this directory. `ruby/TODO/-1073` and
  `rust/TODO/230` mean files in those trees.
- **Paths** to open-design are relative to its root. Daemon paths start at
  `apps/daemon/src/` unless they start with `packages/`, `docs/` or `specs/`.
- **Priority** uses the same P0–P3 scale as `ruby/TODO/README.md`.
- **Principles.** `rust/TODO/005-principles-ir-and-trongoscript.md` applies:
  every boundary is a data-only IR with JSON and trongo golden files. Ruby and
  Rust share the serde shape.
- Each file has a **Status** line. Update it as work proceeds. A finished
  file moves to `done/`.

## Index

### Prompt assembly (`cosmos-llm-context`)

| File | P | Summary |
|---|---|---|
| [1100](done/20261127-1100-prompt-plan-tiers-and-precedence.md) | P1 | Sort `PromptPlan` by stability, add head/tail positions, per-section precedence, and run-profile gating |
| [1101](done/20261127-1101-prompt-stack-digests-and-drift.md) | P1 | Per-section digests, cache-drift reasons, and proportional token blame |
| [1102](done/20261127-1102-intent-signal-latch.md) | P2 | Gate big sections on the user's own words, latched per conversation |
| [1103](done/20261127-1103-catalog-index-and-fetch.md) | P2 | Index in the prompt, `catalog_fetch` tool, inline when there are no tools |
| [1104](done/20261127-1104-rule-packs.md) | P3 | Rule fragments resolved by requires ∪ applies − exemptions |
| [1105](done/20261127-1105-skill-registry-roots-aliases-preflight.md) | P2 | Skill shadowing across roots, rename aliases, path preamble, auto-preflight |

### Memory (new `cosmos-llm-memory`)

| File | P | Summary |
|---|---|---|
| [1106](done/20261127-1106-memory-store.md) | P2 | Typed markdown facts; the index line is the on/off switch; read on, write off |
| [1107](done/20261127-1107-memory-extractor.md) | P3 | Extraction as a predict signature, with caps, dedupe and success-only idempotency |
| [1108](done/20261127-1108-feedback-to-rules-and-connector-memory.md) | P3 | Distill rules from feedback; explore MCP tools under a budget |
| [1109](done/20261127-1109-rule-self-check-scorecard.md) | P2 | Model emits a scorecard, a pure checker audits coverage |

### Evaluation and critique (`cosmos-llm-evaluate`, `-predict`)

| File | P | Summary |
|---|---|---|
| [1110](done/20261127-1110-judge-panel-critique-loop.md) | P2 | Weighted judge panel, blocking must-fix items, revise until it converges |
| [1111](done/20261127-1111-streaming-tagged-output-parser.md) | P2 | Grammar-driven streaming tag parser with byte caps, CDATA and soft warnings |
| [1112](done/20261127-1112-protocol-conformance-and-model-health.md) | P3 | Protocol conformance per model, TTL health registry, promote/hold/demote ratchet |
| [1113](done/20261127-1113-rule-lint-repair-loop.md) | P2 | Regex lint as a metric, findings rendered as a repair prompt, a `Refine` module |
| [1114](done/20261127-1114-eval-records-from-traces.md) | P3 | Turn traced runs into devset records with content refs and completeness reasons |
| [1115](done/20261127-1115-proposals-and-run-crystallization.md) | P3 | Suggested patches with provenance, gated by review or eval delta |

### Run reliability (`cosmos-llm`, `cosmos-llm-tool`)

| File | P | Summary |
|---|---|---|
| [1116](done/20261127-1116-failure-classification.md) | P1 | `RunFailure` with stage, mechanism, evidence level; shared provider-error pattern table |
| [1117](done/20261127-1117-side-effect-aware-retry-and-resume.md) | P1 | Never re-run after visible output or tool calls; resume with a "don't repeat" message |
| [1118](done/20261127-1118-tool-loop-guard.md) | P1 | Detect repeated failures; read-only successes don't count as progress |
| [1119](done/20261127-1119-output-integrity-stream-filters.md) | P2 | Fake `## user` guard, nonce-keyed markers, one hold-back scanner |
| [1120](done/20261127-1120-run-completion-verdict-and-output-contract.md) | P2 | Truncated / asked-user / done verdict; declared output must be written this run |
| [1121](done/20261127-1121-deadlines-and-best-so-far.md) | P3 | Total, per-step and idle deadlines; return the best candidate, labelled timed out |
| [1122](done/20261127-1122-redaction-and-egress-policy.md) | P1 | Ordered secret patterns, drop-by-default tool payloads, egress allowlist |

### Usage and tracing (`cosmos-llm`, new `cosmos-llm-observe`)

| File | P | Summary |
|---|---|---|
| [1123](done/20261127-1123-usage-provenance-and-reconciliation.md) | P1 | Inclusive/additive accounting, value sources, per-request ledger, cost status |
| [1124](done/20261127-1124-run-lifecycle-marks-and-phases.md) | P2 | TTFT, first visible output, tool occupancy as an interval union, versioned phases |
| [1125](done/20261127-1125-trace-exporters.md) | P2 | Exporters with stable event ids, shadow-compare migration, feedback scores, JSONL transcripts |

### Foreign agent backends (new `cosmos-llm-backend`)

open-design's biggest idea: drive the coding agent the user already has
(Claude Code, Codex, OpenCode, ACP agents) and normalize it into one stream.

| File | P | Summary |
|---|---|---|
| [1126](done/20261127-1126-agent-backend-registry-and-probing.md) | P2 | `BackendSpec` as data, parallel detection, capability probing, supervised by default |
| [1127](done/20261127-1127-backend-event-normalization.md) | P2 | JSON-lines framer, per-CLI normalizers into `AgentEvent`, streaming path scanner |
| [1128](done/20261127-1128-acp-client.md) | P2 | ACP over stdio, with permission requests routed to our approval layer |
| [1129](done/20261127-1129-codex-app-server-and-pi-rpc-drivers.md) | P3 | Codex app-server and pi RPC drivers |
| [1130](done/20261127-1130-native-resume-guard-and-reseed.md) | P2 | When a stored session is still valid; auto-reseed with the full transcript |
| [1131](done/20261127-1131-mid-turn-steering-via-stdin.md) | P3 | `inject(message)` on backends with an open input channel |
| [1132](done/20261127-1132-tool-bundle-and-mcp-injection.md) | P2 | Give a foreign agent our tools: per-backend MCP injection and an MCP tool server |
| [1133](done/20261127-1133-host-protocol-compat.md) | P3 | The reverse: `exec --protocol acp` and a JSONL host profile |

### Human input and UI

| File | P | Summary |
|---|---|---|
| [1134](done/20261127-1134-human-input-requests.md) | P2 | Typed questions with scope, timeout policy, schema-keyed answer cache, idempotent confirm |
| [1135](done/20261127-1135-ag-ui-encoder.md) | P3 | Encode `AgentEvent` as AG-UI, with a Rack/Rails SSE helper |
| [1136](done/20261127-1136-replayable-tool-calls.md) | P3 | Stored read-only calls that refresh data without the model |

### Media and research

| File | P | Summary |
|---|---|---|
| [1137](done/20261127-1137-media-capabilities-and-async-jobs.md) | P3 | Capability snapping, submit/poll/download jobs, `next_step` errors, template slots |
| [1138](done/20261127-1138-untrusted-web-research-tool.md) | P3 | `web_search` preset; all external text in an untrusted envelope |

### Local harnesses as restricted model calls (`cosmos-llm-backend`, `-predict`)

Found while wiring content-pipeline's stages to the CLIs a user has
installed.

| File | P | Summary |
|---|---|---|
| [1030](done/20261201-1030-opencode-permission-config.md) | P1 | OpenCode denies tools through `OPENCODE_CONFIG_CONTENT`; `approvals` is now `denies` |
| [1031](done/20261201-1031-restricted-tool-posture.md) | P1 | `ToolPolicy` allowlists, lowered per CLI, refused when not exact |
| [1032](done/20261201-1032-isolated-one-shot-turns.md) | P2 | Isolated turns: no user settings, no saved session, empty temp cwd |
| [1033](done/20261201-1033-backend-as-language-model.md) | P1 | `HarnessModel`: an installed CLI as a predict `LanguageModel` |
| [1034](done/20261201-1034-tool-restriction-canary.md) | P1 | A live canary per policy and executable; unverified policies refused |
| [1035](done/20261201-1035-predict-error-retryability.md) | P2 | `PredictError::is_retryable()` keeps the client's classification |

## Suggested first milestone

1122 → 1116 → 1117, 1118 → 1123 → 1100 → 1101.

Redaction comes first because every later item emits content to logs. The
next three make runs fail safely and visibly. The last three are cheap wins
on top of the `PromptPlan` that already exists in Rust. The backend set
(1126–1132) is the largest new capability and can start in parallel once
1127's `AgentEvent` additions are agreed.

## New packages proposed

| Package | Holds | Files |
|---|---|---|
| `cosmos-llm-memory` | store, extractor, rule distillation | 1106–1109 |
| `cosmos-llm-observe` | redaction middleware, exporters, eval records | 1114, 1122, 1125 |
| `cosmos-llm-backend` | foreign agent specs, detection, normalizers, ACP, drivers | 1126–1133 |

Everything else extends an existing gem or crate.

## Looked at and not adopted

- **`packages/metatool`.** It checks build-output freshness by hashing tool
  inputs, not LLM tooling.
- **Routine scheduler** (`routines.ts`). Its DST handling and slot-claim
  idempotency are good, but scheduling belongs to the host app (ActiveJob,
  cron). The lifecycle split (prepare / start / discard / discard-unstarted)
  is worth knowing if we ever build one.
- **Automated trace analysis.** It doesn't exist. The doc is a manual review
  guide, and datasets are listed as a gap there.
- **BYOK proxy tool loop** (`byok-tools.ts`, capped at 3 loops). Our loop
  already does this.
- **Fork titles, design QA (`qa/`), design-token suggestions, workspace header
  resolution.** These are app-level or design-specific.
