#!/usr/bin/env bash
# Runs the tool-policy canary (lib/TODO -1034) against each installed CLI.
#
# Live and opt-in: every check is a real model turn and spends tokens.
# Each backend gets the research policy as near as it can express it:
# web search and fetch plus `djb-exa *`. Codex cannot limit shell to a
# pattern and always reads, and OpenCode 1.2 has no web search, so they
# get the nearest policy they can take exactly.
#
#   scripts/verify-policies.sh            # every installed CLI
#   scripts/verify-policies.sh claude     # just one
set -uo pipefail
cd "$(dirname "$0")/.."

declare -A GRANTS=(
  [claude]="--web-search --web-fetch --shell-pattern djb-exa*"
  [gemini]="--web-search --web-fetch --shell-pattern djb-exa*"
  [opencode]="--web-fetch --shell-pattern djb-exa*"
  [codex]="--read --web-search"
)
declare -A BINS=([claude]=claude [gemini]=gemini [opencode]=opencode [codex]=codex)

ids=("$@")
[ ${#ids[@]} -eq 0 ] && ids=(claude codex opencode gemini)

cargo build --quiet --bin cosmos-llm-backend || exit 2
bin=target/debug/cosmos-llm-backend
status=0
for id in "${ids[@]}"; do
  if ! command -v "${BINS[$id]}" >/dev/null 2>&1; then
    echo "== $id: not installed, skipped"
    continue
  fi
  echo "== $id"
  # `djb-exa*` stands for `djb-exa *`: word splitting would cut the space.
  read -r -a grants <<<"${GRANTS[$id]}"
  args=()
  for g in "${grants[@]}"; do args+=("${g/djb-exa\*/djb-exa *}"); done
  if ! "$bin" verify "$id" "${args[@]}"; then
    status=1
  fi
done
exit $status
