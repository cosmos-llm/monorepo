#!/usr/bin/env bash
# Records fresh streams from the coding-agent CLIs installed here, for the
# golden fixtures in tests/fixtures/<backend>/.
#
# Each recording runs a real turn, so it spends tokens on the account each
# CLI is logged in with, and runs tools in a scratch directory with the CLI's
# "don't ask" flags on. Review a recording before committing it: it may hold
# paths, account details or model output you do not want in the repository.
#
# Usage: scripts/record-fixtures.sh [claude|codex|opencode|gemini ...]
# Then:  UPDATE_FIXTURES=1 cargo test --test fixtures   # and review the diff

set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
stamp="$(date +%Y%m%d)"
prompt='Create hello.txt containing "hi", run ls, then say what you did in one sentence.'
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

record() {
  local id="$1"; shift
  local out="$here/tests/fixtures/$id/recorded-$stamp.jsonl"
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "skip $id: $1 not installed" >&2
    return
  fi
  mkdir -p "$(dirname "$out")"
  echo "recording $id -> $out" >&2
  (cd "$work" && printf '%s' "$prompt" | "$@" >"$out") || echo "$id exited $?" >&2
}

backends=("$@")
[ ${#backends[@]} -eq 0 ] && backends=(claude codex opencode gemini)

for id in "${backends[@]}"; do
  case "$id" in
    claude) record claude claude -p --output-format stream-json --verbose \
              --include-partial-messages --permission-mode bypassPermissions ;;
    codex) record codex codex exec --json --skip-git-repo-check \
             --dangerously-bypass-approvals-and-sandbox ;;
    opencode) record opencode opencode run --format json ;;
    gemini) record gemini gemini --output-format stream-json --approval-mode yolo ;;
    *) echo "unknown backend $id" >&2; exit 64 ;;
  esac
done
