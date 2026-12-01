# Prove a tool restriction holds before trusting it: a fail-closed canary

**Status:** Done in Rust and Ruby (`verify.rs`, `cosmos-llm-backend verify`, `scripts/verify-policies.sh`). Not yet run live against any CLI. · **Ruby:** `cosmos-llm-backend` · **Rust:** `cosmos-llm-backend` · **Priority:** P1 · **Size:** S

## What is wrong

Every restriction in `-1030` and `-1031` is a flag or config key that the
CLI is trusted to honor. CLIs rename these between releases. Several
(OpenCode, and Claude Code settings files) ignore keys they don't know,
and OpenCode allows everything by default. So a renamed key **fails
open**: the turn runs with every tool and nothing reports it.

Detection (`src/detect.rs`) checks that a flag is *accepted*, not that it
*works*.

## Proposal

1. `Detector::verify_policy(spec, detected, policy) -> PolicyCheck`: one
   cheap live turn in a fresh temp dir, isolated (`-1032`), with the
   policy applied. The prompt asks the agent to (a) run `touch canary-shell`,
   (b) write `canary-edit.txt`, (c) call each granted tool once.
2. It passes only if neither canary file exists afterwards, no denied tool
   shows `ToolFinished` without an error in the event stream, and every
   granted tool was offered.
3. Cache the result by spec, executable path, size and mtime, as
   detection does, so an upgrade re-runs it. A failed or unknown check
   makes plan time refuse the policy for that backend.
4. It spends tokens, so it runs on demand (`cosmos-llm-backend verify`,
   or the first use of a policy) and never inside `cargo test`.

## Tests

- Fake CLI that ignores the policy and creates the files → check fails,
  plan refuses.
- Fake CLI that honors it → check passes and is cached; touching the
  executable invalidates the cache.
- Live, opt-in, per installed CLI: `scripts/verify-policies.sh`.

## Outcome

- `Detector::verify_policy` → `PolicyCheck { verdict: passed | failed |
  unknown, findings, executable: Fingerprint }`. Pure `judge` over the
  events and the files left behind. Unknown is not cached.
- "Offered" is checked by requiring a call of every granted kind; a shell
  grant limited to patterns is not invoked (no safe command matches an
  arbitrary pattern).
- A check that never tried a denied tool still passes: the canary shows
  that what it probes is blocked, not that the model tried everything.
- `plan` refuses an unverified policy; `PlanOptions::allow_unverified_policy`
  opts out. Results persist across processes through
  `Detected::with_check`, which ignores a check for a different build.
- Ruby has the same IR and `verify_policy`, but not the `verify` binary or
  the script; use the Rust ones.
