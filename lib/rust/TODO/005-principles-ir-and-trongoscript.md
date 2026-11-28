# 005 — Principles: IRs between modules, TrongoScript for config and data

These two rules apply to every file in this directory. Where a design below
conflicts with them, this file wins, and the other file should be fixed.

## 1. Modules talk through defined IRs

Every boundary between modules is a named intermediate representation: a
plain data type, defined once, owned by one crate. A module takes an IR in and
hands an IR out. It never reaches into another module's internals, and it
never passes a closure or trait object across a boundary where data would do.

The shape is a compiler pipeline. Front ends (config files, CLI flags,
markdown frontmatter, provider responses, user keystrokes) **lower into** an
IR. Back ends (provider wire JSON, the TUI renderer, the session log)
**lower out of** one. Passes in the middle (compaction, policy evaluation,
truncation) are functions IR → IR.

### Rules for an IR type

- **Data only.** `#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]`.
  No `Arc<dyn …>`, no handles, no borrowed lifetimes. If something needs a
  live resource, the IR carries an id and the receiver looks it up.
- **Owned by one crate**, the lowest one that needs it. Everyone else depends
  on that crate for the type.
- **`#[non_exhaustive]`** on public enums and structs, so adding a variant or
  field is not a breaking change.
- **Versioned when persisted or sent across processes.** The top-level
  envelope carries `v: u32`. Readers skip unknown variants with a warning
  instead of failing.
- **Serde shape is the contract.** Tagged enums (`#[serde(tag = "type")]`),
  `snake_case`, no `untagged` (it makes errors unreadable and order-dependent).
- **Golden files.** Each IR has a fixture in both JSON and TrongoScript under
  `tests/golden/`, and a round-trip test through both.
- **Inspectable from the shell.** In keeping with the existing crates' `cli`
  features, each crate that owns an IR can dump and load it (`… ir dump`, `…
  ir check FILE`), so a pipeline stage can be run or debugged on its own.
  `--format trongo` is the default for `dump`; `json` is available for `jq`.

### The IRs in this plan

| IR | Owner | Produced by | Consumed by | Doc |
|---|---|---|---|---|
| `CompletionRequest`, `Message`, `ContentBlock` | `cosmos-llm` | thread, compactor | providers (lowered to wire JSON) | 010 |
| `StreamChunk`, `ThinkingDelta` | `cosmos-llm` | providers | accumulator, loop | 020, 060 |
| `ModelInfo` | `cosmos-llm` | provider APIs, built-in table, config | budget, policy, tool selection | 050 |
| `ToolSpec` (schema half of `ToolDefinition`) | `cosmos-llm-tool` | tool crates, `.trongo` definitions | loop, providers | 060 |
| `AgentEvent`, `ToolOutcome` | `cosmos-llm-tool` | loop, tools | core, session log, frontends | 060 |
| `ApprovalRequest`, `Decision` | `cosmos-llm-tool` | loop | policy, frontends | 080 |
| `FileDiff`, `TurnChanges` | `cosmos-llm-coding-tools` | edit tools, tracker | UI, undo, session log | 110, 130 |
| `ShellCommandIr` (parsed command tree) | `cosmos-llm-coding-tools` | shell parser | policy | 150 |
| `PolicySpec` | `cosmos-llm-agent-core` | config | policy engine | 150 |
| `PromptPlan` (ordered sections + cache hints) | `cosmos-llm-context` | instruction loader, env probe | renderer → `CompletionRequest` | 190 |
| `RunProfile`, `ProfilePredicate` | `cosmos-llm-context` | core (tools, mode) | `PromptPlan::prepare` | ../TODO/-1100 |
| `PlanDigest`, `CacheDrift`, `TokenBlame` | `cosmos-llm-context` | `PromptPlan::digest` | session log (`Record::PromptDigest`), diagnostics | ../TODO/-1101 |
| `IntentSignal`, `Detector`, `SectionKey`, `Utterance`, `SignalLatch` | `cosmos-llm-context` | config; host (messages lowered to utterances); `SignalLatch::update` | `RunProfile::signals`, `PromptPlan::gate_on_signals`, conversation store | ../TODO/-1102 |
| `Catalog`, `CatalogEntry`, `BodyRef` | `cosmos-llm-context` | config, skill/reference loaders | `Catalog::lower` → `PromptSection`; `catalog_fetch` (`cosmos-llm-tool`) | ../TODO/-1103 |
| `RulePack`, `CheckRef`, `RuleSet`, `RuleRequest`, `ResolvedRules` | `cosmos-llm-context` | `<root>/<slug>.md` files, config | `ResolvedRules::to_section` → `PromptSection` (kind `rule_pack`); strict mode for a repo lint | ../TODO/-1104 |
| `TaggedGrammar`, `TaggedEvent`, `ParserWarning` | `cosmos-llm-adapter` | grammar files; `TaggedStreamParser` | predict adapters (`TaggedAdapter`), critique consumers | ../TODO/-1111 |
| `Panel`, `Judgment`, `Round`, `CritiqueReport` | `cosmos-llm-evaluate` | panel files; `Panel::close_round`, `Panel::conclude` | predict's `Critique`, `metrics::critique_*` | ../TODO/-1110 |
| `Transcript`, `ShipClaim` | `cosmos-llm-predict` | `critique::lower_transcript` (from `TaggedEvent`s) | callers of a one-call critique | ../TODO/-1110 |
| `LintPack`, `LintRule`, `Finding` | `cosmos-llm-evaluate` | pack files; `Linter::run` | `metrics::lint`, `repair_message`, predict's `Refine` | ../TODO/-1113 |
| `UntrustedContent`, `Citation` | `cosmos-llm-tool` | tools returning external text (`webfetch`, `web_search`) | `untrusted::render_tool_value` (via `Executor::limit_result`) → keyed blocks in the tool result; grounding checks | ../TODO/-1138 |
| `SearchRequest`, `SearchResults`, `SearchSource`, `Summary`, `SearchError`, `WebSearchConfig` | `cosmos-llm-tool` | `SearchProvider` impls; config | `web_search` tool → `UntrustedContent` envelopes | ../TODO/-1138 |
| `MediaCapability`, `MediaRequest`, `Snapped`, `Adjustment`, `Modalities` | `cosmos-llm` | `ModelInfo` (table, models.dev snapshot, OpenRouter listings); callers | `MediaRequest::snap` → `JobBackend::submit` | ../TODO/-1137 |
| `Job`, `JobStatus`, `JobProgress`, `WaitOptions`, `MediaError`, `PollTimeout` | `cosmos-llm` | `JobBackend` impls; config; `MediaClient::wait` | hosts (task stores, `interrupt_in_flight`), progress sinks, error cards | ../TODO/-1137 |
| `PromptTemplate`, `TemplateSource`, `Slot`, `TemplateError` | `cosmos-llm` | `<root>/{image,video}/*.json` (`media::load_dir`) | `PromptTemplate::render` → `MediaRequest::prompt` | ../TODO/-1137 |
| `StreamWarning`, `MarkerProtocol`, `Marker` | `cosmos-llm` | `integrity` stream filters | loop (`AgentEvent::StreamWarning`, `::Marker`), completion verdict | ../TODO/-1119 |
| `Completion`, `CompletionEvidence`, `RunVerdict` | `cosmos-llm-tool` | `Completion::assess` (loop, or from events) | `RunOutcome`, `AgentEvent::RunVerdict`, `classify_run`, `exec` exit code | ../TODO/-1120 |
| `OutputContract`, `DeliverableCheck`, `RunWrites` | `cosmos-llm-tool` | host config; `OutputContract::check`; loop or `FileTracker::run_writes` | `RunVerdict`, `classify_run` | ../TODO/-1120 |
| `Deadlines`, `DeadlineHit`, `RoundsOutcome`, `Candidate` | `cosmos-llm-tool` | config; the loop's deadline clock; `run_rounds` | loop (`AgentEvent::DeadlineReached`, `RunOutcome::deadline`), candidate producers | ../TODO/-1121 |
| `Rubric`, `RubricRule`, `Scorecard`, `Coverage` | `cosmos-llm-evaluate` | rubric files; memory's `rubric_from_snapshot`; `rubric::split` (from a reply) | `Rubric::prompt_text` → memory's `rubric_section`; `rubric::check`, `metrics::rubric_adherence` | ../TODO/-1109 |
| `Observation`, `Outcome`, `ConformanceReport` | `cosmos-llm-evaluate` | predict's `Protocol::observe` / `Conformance::run` | `DailyStat::from_report`, predict's `record_health` | ../TODO/-1112 |
| `DailyStat`, `RatchetPolicy`, `RatchetDecision` | `cosmos-llm-evaluate` | conformance reports, config | `ratchet::evaluate` → whoever sets a module's default model | ../TODO/-1112 |
| `HealthMark` | `cosmos-llm` | `ModelHealth::mark` (conformance, failure classes, manual) | fallback routing (`first_healthy`), persistence (`marks`/`load`) | ../TODO/-1112 |
| `RunTimeline`, `Mark`, `Phase` | `cosmos-llm-tool` | loop (from its own events) | `RunOutcome`, `AgentEvent::Timeline`, diagnostics | ../TODO/-1124 |
| `TraceEvent`, `Delivery`, `DeliveryState`, `Feedback`, `TranscriptLine` | `cosmos-llm-observe` | `TraceBuilder`, `Feedback`, `Transcript` (all redacting) | exporters, eval records | ../TODO/-1125 |
| `EvalRecord`, `RecordValue`, `Reason`, `ObjectRef`, `Sensitivity` | `cosmos-llm-observe` | `RecordBuilder`, `EvalRecorder` (from `AgentEvent`s), `ObjectStore::put` (all masking) | evaluate's `Dataset::from_records` | ../TODO/-1114 |
| `Exclusion`, `ExclusionReason` | `cosmos-llm-evaluate` | `Dataset::build` | callers auditing a devset built from records | ../TODO/-1114 |
| `SourcePacket`, `PacketMessage`, `Compression`, `CrystallizeCaps` | `cosmos-llm-observe` | `SourcePacket::from_messages`, `crystallize::from_run` (masking) | proposal drafters (predict signatures), `SourceRef` provenance | ../TODO/-1115 |
| `Proposal`, `ProposalTarget`, `Patch`, `SourceRef`, `ReviewPolicy`, `Review`, `ProposalBook` | `cosmos-llm-evaluate` | drafters; `ReviewPolicy::review*`, `gate` | `Proposal::apply_text` / `apply_demos` → memory, skills, signatures; stores | ../TODO/-1115 |
| `MemoryEntry`, `MemoryIndex`, `MemoryConfig`, `MemorySnapshot`, `RenderOptions` | `cosmos-llm-memory` | `<id>.md` / `MEMORY.md` / `.config.json` | `render` → `PromptSection` (kind `memory`), extractors | ../TODO/-1106 |
| `MemoryEntryDraft`, `ExtractionInput`, `ExtractionAttempt` | `cosmos-llm-memory` | `Extractor` (from a predict reply and a chat turn) | the store, `extraction.attempt` observers | ../TODO/-1107 |
| `FeedbackNote`, `RuleDraft`, `Distillation` | `cosmos-llm-memory` | `FeedbackNote::from_feedback` (observe's `Feedback`); `heuristic_rules`, `RuleDistiller` (predict) | `RuleDraft::to_proposal` → evaluate's `Proposal`; `apply_proposal` → the store | ../TODO/-1108 |
| `ConnectorTool`, `ArgHints`, `Synthesized`, `ExploreBudget`, `ExplorePlan`, `ExploreReport`, `ConnectorAttempt` | `cosmos-llm-memory` | `ConnectorTool::from_mcp` (MCP `tools/list`); config; `ToolArgSynth::from_schema`, `plan`, `Explore::run` | `ConnectorMemory` (predict) → drafts / the store | ../TODO/-1108 |
| `CompactionPlan` | `cosmos-llm-agent-core` | budget check | compactor | 160, 170 |
| `Record` (session log line) | `cosmos-llm-agent-core` | thread driver | log writer, replay | 200 |
| `Op`, `Event` | `cosmos-llm-agent-core` | frontends / core | core / frontends | 210 |
| `AgentSpec`, `CommandSpec`, `HookSpec` | `cosmos-llm-agent-core` | `.trongo` / markdown files | core | 230, 240 |
| `SkillRegistry`, `SkillRoot`, `SkillSpec`, `SkillSet` | `cosmos-llm-agent-core` | config; `SKILL.md` folders (`SkillRegistry::load`) | `SkillSet::lower` → `PromptSection` (via `Catalog`); `load_skill` tool; core | ../TODO/-1105 |
| `AgUiFrame`, `AgUiEvent`, `AgUiKind` | `cosmos-llm-agent-core` | `AgUiEncoder` (from `AgentEvent`) | AG-UI frontends over SSE (`exec --output ag-ui`) | ../TODO/-1135 |
| `ReplayableCall`, `OutputMapping`, `ReplayResult` | `cosmos-llm-tool` | `ReplayableCall::record` from a `ToolOutcome`; stored reports | `replay::refresh` (no model) | ../TODO/-1136 |
| `ToolBundle`, `McpServerSpec`, `McpTransport`, `McpLowering`, `InjectedFile` | `cosmos-llm-backend` | host (`Turn::tools`, `ServerHandle::bundle`); `mcp::lower` per `McpInjection` | `plan` → `Invocation` (files, env, `{mcp_arg}`, ACP `mcpServers`) | ../TODO/-1132 |
| `ProfileCommand`, `ProfileFrame`, `ProfileLine`, `HostRequest` | `cosmos-llm-agent-core` | open-design's host (JSONL lines); `HostRequest` from ACP `session/new`/`load` or a profile `execute` | `host::profile::serve_profile`, `host::acp::serve_acp`, a `CoreFactory` | ../TODO/-1133 |

`ToolDefinition` today mixes the IR (name, description, parameters) with the
handler closure. Split it: `ToolSpec` is the IR, and `ToolDefinition` is
`ToolSpec` + handler. Providers, policies and session logs only ever see
`ToolSpec`.

The same goes for prompts. Rather than build the system prompt as a string,
190 builds a `PromptPlan`, and rendering to text happens last. Compaction,
caching (030) and token estimates (160) all work on the plan, where the
section boundaries are still visible.

## 2. TrongoScript for configuration and intermediate data

[TrongoScript](https://github.com/durable-oss/trongoscript) (vendored for
reading at `external/trongoscript`) is the default format wherever this plan
needs configuration, definitions, or a human-readable form of intermediate
data.

### Why it fits the IR rule

TrongoScript values *are* `serde_json::Value`
(`trongoscript/src/value.rs`). So:

- **Config → IR:** evaluate a `.trongo` file to a `Value`, then
  `serde_json::from_value::<PolicySpec>(v)`. No adapter layer. The IR's serde
  shape is the config schema.
- **IR → text:** `serde_json::to_value(&ir)` →
  `trongoscript::trongo_fmt` prints it as data literals (`{:type :edit :path
  "src/lib.rs"}`). That output is inert: evaluating it yields the same value.
  This is the readable dump format for every `ir dump` command and golden
  file.
- **Logic where config needs it:** `(if (= env "ci") …)`, `include`,
  functions that produce families of agent definitions, prompt templates in
  the template mode. All of it evaluates to plain data before any module sees
  it, so no module has to know TrongoScript exists.

### Where it is used

| Use | Format | Doc |
|---|---|---|
| Main config (`~/.config/cosmos/config.trongo`, `<repo>/.cosmos/config.trongo`) | `.trongo`, evaluated → `CoreConfig` IR | throughout |
| Model overrides | `.trongo` → `ModelInfo` | 050 |
| Permission rules | `.trongo` → `PolicySpec` | 150 |
| Agent and command definitions | `.trongo` (markdown body allowed via `read-file`) | 230, 240 |
| Hooks config | `.trongo` → `HookSpec` | 230 |
| System prompt templates | TrongoScript template mode | 190 |
| IR dumps, golden files, fixtures | trongo data literals | all |
| `exec --output trongo` | trongo data literals per event | 220 |

### Where it is not

- **Hot paths and machine-only channels.** Provider wire format is whatever
  the provider demands. The in-process event channel passes Rust values, not
  text. The session log (200) stays JSONL because it is append-only and
  crash-tolerant line by line. A `trongo convert` or `ir dump` gives the
  readable view.
- **Compatibility formats.** `AGENTS.md`/`CLAUDE.md` are markdown. Hook stdin
  payloads stay JSON so Claude Code hook scripts work unchanged; a hook can
  opt in to trongo with `:payload-format :trongo`.
- **TOML/JSON still load.** `trongo embed` already handles TOML/YAML/JSON
  trees with `!trongo` snippets. Accept `config.toml` too, and lower it into
  the same IR. A user with a five-line config should not have to learn a Lisp.

### Sandbox posture

TrongoScript has no ambient network, subprocess or write capability, and reads
only through a host-built `Sandbox`. That is what makes evaluating
`<repo>/.cosmos/*.trongo` from a cloned repository safe. Keep it so:

- Mount only `<repo>/.cosmos/` and `~/.config/cosmos/`, read-only. Never `/`
  or the whole repo.
- Host builtins exposed to config are pure lookups. None may run a command,
  write a file, or open a socket. Anything that needs a capability goes in a
  hook (230), which is trust-gated.

### Host builtins the core registers

The stdlib has `include`, `read-file`, `map`, `concat`, `str` and so on, but
nothing host-specific. The examples in 150, 190 and 240 assume these, which
the core adds with `EvalConfig::with_host_builtin`:

| Builtin | Returns | Notes |
|---|---|---|
| `(env "NAME")` | string or nil | Allowlist of variables (`CI`, `HOME`, `USER`, `TERM`, `COSMOS_*`); secrets like `*_API_KEY` are never visible. |
| `(render "file.erb" data)` | string | Runs the trongoscript template renderer on a sandboxed file with `data` in scope. |
| `(git :branch)`, `(git :root)` | string or nil | Read from data gathered before evaluation; no subprocess during eval. |
| `(model-info "id")` | map or nil | From the 050 table. |
| `(platform)` | map | `{:os … :arch … :shell …}`. |

`git` and `platform` read a snapshot taken before evaluation starts. That keeps
evaluation pure and repeatable, and keeps it in line with the no-subprocess
rule.
- Evaluation has a time and size limit (`SandboxLimits`), so a hostile
  `.trongo` cannot hang startup.

### Dependency

`trongoscript` is on crates.io (`trongoscript = "0.1"`), so any crate here can
depend on it by version. A local `[patch.crates-io]` pointing at
`external/trongoscript` is fine while co-developing, but is never committed to
`main` (same rule as the harness's `PLAN/010.030.000-dependencies.md`).

Even so, keep the layering:

- **IR types never mention trongoscript.** They are plain serde types. A
  consumer of `cosmos-llm` who only wants the client does not pay for a DSL,
  and an IR stays loadable from JSON with no evaluator involved.
- **Library crates** (`cosmos-llm`, `cosmos-llm-tool`,
  `cosmos-llm-coding-tools`, `cosmos-llm-context`) take `trongoscript`
  behind a `trongo` feature, on by default. It provides
  `from_trongo`/`to_trongo` helpers for their IRs, `--format trongo` on their
  CLIs, and trongo golden files.
- **`cosmos-llm-agent-core`** depends on it unconditionally. It owns config
  evaluation, the sandbox, and the host builtins below.

## Checklist for every TODO file

- [ ] Each new boundary has a named IR type, listed in the table above.
- [ ] Each config surface lowers from `.trongo` (and TOML) into an IR.
- [ ] Each IR has JSON + trongo golden files.
- [ ] No IR carries a closure, a trait object, or a borrowed reference.
