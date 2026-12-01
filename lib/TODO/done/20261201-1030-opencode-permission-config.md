# OpenCode can deny tools: lower a policy into its permission config

**Status:** Done in Rust and Ruby (`policy.rs`, `opencode_config` lowering). Live canary not yet run. · **Ruby:** `cosmos-llm-backend` · **Rust:** `cosmos-llm-backend` · **Priority:** P1 · **Size:** S

## What is wrong

`data/backends.json` gives OpenCode `"approvals": "none"` (line 123), which
`check_posture` (`src/launch.rs:326`) reads as "may act without asking, or
wait on a prompt". So a supervised turn on OpenCode is always refused, and
the only way to use it is `Posture::Unattended`, which allows every tool.

That is out of date. OpenCode has a permission system: each tool is `allow`,
`ask` or `deny`; `deny` removes the tool; `bash` takes per-command patterns
(`{"*": "deny", "djb-exa *": "allow"}`). The config can be passed per run in
the `OPENCODE_CONFIG_CONTENT` environment variable, which is merged over the
user's config, so nothing has to be written into the turn's working
directory. Both strings are in the 1.2.16 binary.

Found while wiring content-pipeline's stages to local harnesses
(`content-pipeline/lib/rust/llm-stage`): OpenCode was dropped from the plan
on the strength of the `none` label, and that was wrong.

## Unknown: which config shape 1.2.16 accepts

The September 2025 docs (`apps/cosmos-llm-research-harness-rs/old/ref/opencode/packages/web/src/content/docs/permissions.mdx`)
use an object:

```json
{ "permission": { "edit": "deny", "bash": { "*": "deny", "djb-exa *": "allow" }, "webfetch": "allow" } }
```

A newer rule-list shape has also been suggested:

```json
{ "permissions": [ { "action": "shell", "resource": "*", "effect": "deny" } ] }
```

The 1.2.16 binary contains `permissions`, `effect` and `resource`, so the
list form may be current, but it was not checked. OpenCode allows everything
by default, so a key it ignores **fails open**. Pick the shape with the
canary in `-1034`, never by reading docs alone.

## Proposal

1. Add an `env` lowering to the spec's tool policy (`-1031`): OpenCode
   renders the policy as JSON into `OPENCODE_CONFIG_CONTENT`. Keep the
   shape in data (`backends.json` / `.trongo`) so a format change is a data
   edit.
2. Change OpenCode's `approvals` to `denies` once the lowering exists:
   with an explicit allow/deny for every tool, nothing is left to `ask`, so
   nothing can hang on a prompt.
3. Check `pi` (line 151, also `none`) the same way and record what it
   supports, even if the answer is "nothing".

## Tests

- Golden: a policy of {web fetch, web search, `djb-exa *`} renders the
  expected `OPENCODE_CONFIG_CONTENT` for each supported shape.
- A supervised, tool-using turn on OpenCode with a policy is no longer
  refused; without one it still is.
- Live (opt-in, `-1034`): the canary passes on the installed OpenCode.

## Outcome

- **Shape.** Settled by reading the 1.2.16 binary's embedded source
  (`strings` on `.opencode-wrapped`, `packages/opencode/src/config/config.ts`):
  the config schema is `.strict()` and `permission` is the object form,
  `{edit, bash, webfetch}`, each `ask | allow | deny`, `bash` also a
  pattern record. There is no `permissions` list anywhere in that build.
  `tools: {name: bool}` switches tools off by name.
- **Tools in 1.2.16:** `bash edit webfetch glob grep list patch read write
  todowrite todoread task`. No web search, so a `web_search` grant is
  refused on OpenCode.
- **Lowering** names every built-in tool (on or off) and uses only `allow`
  and `deny`. It is merged with the MCP lowering into one
  `OPENCODE_CONFIG_CONTENT`. OpenCode's `approvals` is now `denies`.
- **Limit.** OpenCode deep-merges config, and `.opencode/agent/*.md` and
  per-agent `permission` blocks load after `OPENCODE_CONFIG_CONTENT`. A
  user's own `bash` allow rule (say `"git *": "allow"`) survives the merge,
  and no flag skips user config. The canary catches widening only for what
  it probes.
- **pi:** no permission system; stays `approvals: none`, no `tool_policy`.
