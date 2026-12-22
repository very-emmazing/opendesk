#!/usr/bin/env bash
# ═════════════════════════════════════════════════════════════════════════════
# with-secrets.sh — run one command with the secrets from fnox.toml
#
# Unlocks Bitwarden first unless BW_SESSION is set (asks for the master
# password), then lets fnox put the secrets into the environment of this one
# command. Nothing is printed or written to disk.
#
# The mise tasks that need secrets use it. By hand:
#   ./scripts/with-secrets.sh terragrunt --working-dir live/cluster run -- plan
# ═════════════════════════════════════════════════════════════════════════════
set -euo pipefail

if [[ $# -eq 0 ]]; then
  echo "Usage: $0 <command> [args...]" >&2
  exit 1
fi

for tool in fnox bw; do
  if ! command -v "${tool}" >/dev/null; then
    echo "ERROR: ${tool} not found on PATH — run \`mise install\`." >&2
    exit 1
  fi
done

if [[ -z "${BW_SESSION:-}" ]]; then
  if [[ ! -t 0 ]]; then
    echo "ERROR: Bitwarden is locked and there is no terminal to ask for the master password." >&2
    echo "       Run this in a terminal, or set BW_SESSION first." >&2
    exit 1
  fi
  echo "Unlocking Bitwarden ..." >&2
  BW_SESSION="$(bw unlock --raw)"
  export BW_SESSION
fi

# The command gets the secrets it needs, not the key to the whole vault.
exec fnox exec --if-missing error -- env -u BW_SESSION "$@"
