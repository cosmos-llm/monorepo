# A posture between "no tools" and "every tool": an allowlist, lowered per CLI

**Status:** Done in Rust and Ruby (`policy.rs`, `launch.rs`). · **Ruby:** `cosmos-llm-backend` · **Rust:** `cosmos-llm-backend` · **Priority:** P1 · **Size:** M

## What is wrong

A turn has two choices today (`src/launch.rs:20-36`, `check_posture` at
`:326`):

- `Posture::Supervised`: for a `denies` backend (Claude Code, Codex, Gemini
  CLI), a tool-using turn is refused, so the agent gets no tools at all.
- `Posture::Unattended`: the spec's `unattended` args are added,
  `--permission-mode bypassPermissions` for Claude Code and
  `--dangerously-bypass-approvals-and-sandbox` for Codex. Every tool,
  shell included, with no sandbox.

The common real case sits between them: "you may search the web and run
these two commands, nothing else". content-pipeline's research stages need
exactly that: web search and fetch, plus `djb-exa *` and
`djb-outscraper *`, with no edits and no other shell. The only way to get it
today is to replace the built-in spec and reuse the `unattended` condition
to mean "allowlist", which works but hides a policy behind a flag that
means the opposite.

## Proposal

1. IR: `ToolPolicy { allow: [ToolGrant], deny_rest: true }` where
   `ToolGrant` is a portable name plus an optional pattern:
   `web_search`, `web_fetch`, `read`, `shell { pattern: "djb-exa *" }`,
   `edit`. Data-only, serde, with a trongo twin (`rust/TODO/005`).
2. `Turn::tools_policy(policy)`. A turn with a policy passes
   `check_posture` for a `denies` backend: the CLI denies anything not
   granted on its own, which is what `denies` means.
3. Lowering is data in each spec, a new `tool_policy` block mapping portable
   grants to flags or config:
   - Claude Code: `--allowedTools` with `WebSearch`, `WebFetch`,
     `Bash(djb-exa *)`; `--disallowedTools` / `--tools` for the rest.
   - Codex: its web search switch; `--sandbox read-only`. Codex cannot
     allow single shell commands, so a `shell { pattern }` grant is
     **refused**, not widened.
   - Gemini CLI: `--allowed-tools` (deprecated) or a policy-engine file.
   - OpenCode: `OPENCODE_CONFIG_CONTENT` (`-1030`).
4. A grant a backend cannot express exactly is an error at plan time. Never
   round up to a broader grant.

## Tests

- Golden args/env per backend for one policy.
- Codex with a `shell { pattern }` grant → `LaunchError::Refused` naming
  the grant.
- Supervised + policy is accepted for `denies` backends; supervised +
  tools without a policy is still refused.
- Live (opt-in): `-1034`.

## Outcome

- `ToolPolicy { allow, deny_rest }`, `ToolGrant`, spec `tool_policy`
  block (`lowering`, `grants`, `shell_patterns`, `always`, `args`,
  `native_tools`), `{policy_arg}` placeholder. Golden files:
  `tests/golden/tool_policy.json`, `tests/golden/policy_lowerings.json`.
- Claude Code: `--tools` + `--allowedTools` + `--permission-mode dontAsk`
  (`dontAsk` exists in 2.1.x and denies anything not pre-approved, which
  also covers a user default of `bypassPermissions`). MCP servers in the
  turn's bundle are pre-approved as `mcp__<name>`.
- Codex: `--search`, `--sandbox read-only`, `-c approval_policy="never"`.
  It always has a read-only shell, so `read` must be granted (`always`);
  patterned shell, `edit` and `web_fetch` are refused.
- Gemini CLI: a TOML policy file (schema read from 0.42's
  `policy/toml-loader.ts`): `deny *` at priority 998, allows at 999,
  shell as `commandPrefix` (so only `<prefix> *` patterns), bundle
  servers by `mcpName`. Written create-exclusive in `prompt_dir` or the
  temp dir, removed after the run.
- Unattended + policy is refused: the don't-ask flags would override it.
- A supervised turn without tools gets an empty policy where the spec can
  express it (all but Codex), so "no tools" really removes the built-ins.
