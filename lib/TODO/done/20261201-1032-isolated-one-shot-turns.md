# Isolated one-shot turns: no user settings, no saved session, empty cwd

**Status:** Done in Rust and Ruby (`launch.rs`, `process.rs`, spec data). Live check not yet run. · **Ruby:** `cosmos-llm-backend` · **Rust:** `cosmos-llm-backend` · **Priority:** P2 · **Size:** S

## What is wrong

A backend turn runs with the user's whole environment: their global
instructions (`~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md`), hooks, MCP
servers and plugins, and it saves a session to disk. That is right for
an interactive coding agent and wrong for a turn used as a model call
(`-1033`), where:

- the user's personal instructions leak into an unrelated prompt (an
  article draft picks up "never mention yourself in commit messages");
- hooks and MCP servers add latency, side effects and nondeterminism;
- every call leaves a session file behind.

The CLIs can turn all of this off; the specs cannot ask for it.

## Proposal

1. `Turn::isolated(true)`, a new `isolated` condition for argument rules,
   and spec data for each CLI:
   - Claude Code: `--setting-sources ""` (or `project` only),
     `--strict-mcp-config`, `--no-session-persistence`.
   - Codex: `--ignore-user-config` (auth still comes from `CODEX_HOME`),
     `--ephemeral`, `--skip-git-repo-check`.
   - Gemini CLI and OpenCode: what each supports; record the gaps.
2. `isolated` also makes the run use a fresh empty temp directory as cwd
   when the caller gives none, removed afterwards.
3. Authentication must keep working: isolation drops settings and
   instructions, not credentials. Test that explicitly per CLI.

## Tests

- Golden args per backend with `isolated`.
- Fake CLI: an isolated turn's cwd is empty and gone after the run.
- Live (opt-in): a turn asked to repeat its instructions doesn't show the
  user's global CLAUDE.md.

## Outcome

- `Turn::isolated`, conditions `isolated` and `no_tool_bundle`.
- Claude Code: `--setting-sources project --no-session-persistence`, and
  `--strict-mcp-config` only when the turn has no MCP bundle (the bundle
  arrives as `.mcp.json`, which strict mode would ignore).
- Codex: `--ignore-user-config --ephemeral`.
- **Gaps.** Gemini CLI 0.42 has no flag to skip user settings or
  `GEMINI.md`, and saves sessions. OpenCode has no flag to skip user
  config. Both still get the empty temp directory.
- An isolated turn with an empty `cwd` runs in a fresh directory made with
  `create_dir` (refusing one that exists) and removed after the run.
- Isolated + resume is `LaunchError::Invalid`.
- Auth is untouched by these flags (credentials are not settings), but this
  was checked only by reading help text, not live.
