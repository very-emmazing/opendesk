#!/usr/bin/env bash
# ═════════════════════════════════════════════════════════════════════════════
# ensure-microos-snapshot.sh — build the MicroOS snapshot iff it is missing
#
# kube-hetzner boots every node from an openSUSE MicroOS snapshot that must
# already exist in the Hetzner project (the module looks it up by the label
# microos-snapshot=yes). This script makes the build fully automatic: it checks
# the Hetzner API for the snapshot and runs the Packer build when it is absent,
# so a fresh `mise run up` needs no manual Packer step.
#
# Invoked automatically as a Terragrunt before_hook of the cluster unit
# (live/cluster/terragrunt.hcl). Safe to run manually at any time — it is a
# fast no-op when the snapshot already exists.
#
# Requirements: curl, jq, packer (provisioned by `mise install`) and
# HCLOUD_TOKEN or TF_VAR_hcloud_token in the environment (mise loads both
# from .mise.local.toml).
# ═════════════════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

for tool in curl jq packer; do
  if ! command -v "${tool}" >/dev/null; then
    echo "ERROR: ${tool} not found on PATH — run \`mise install\`." >&2
    exit 1
  fi
done

TOKEN="${HCLOUD_TOKEN:-${TF_VAR_hcloud_token:-}}"
if [[ -z "${TOKEN}" ]]; then
  echo "ERROR: HCLOUD_TOKEN / TF_VAR_hcloud_token is not set." >&2
  echo "       Copy .mise.local.toml.example to .mise.local.toml and fill it in." >&2
  exit 1
fi

count="$(curl -fsS -G \
  -H "Authorization: Bearer ${TOKEN}" \
  --data-urlencode "type=snapshot" \
  --data-urlencode "architecture=x86" \
  --data-urlencode "label_selector=microos-snapshot=yes" \
  "https://api.hetzner.cloud/v1/images" | jq '.images | length')"

if [[ "${count}" -gt 0 ]]; then
  echo "MicroOS x86 snapshot already present (${count} found) — skipping Packer build."
  exit 0
fi

echo "No MicroOS x86 snapshot found in the Hetzner project."
echo "Building one with Packer now (~10 min; boots a temporary cx23 server)..."
packer init "${REPO_ROOT}/packer"
HCLOUD_TOKEN="${TOKEN}" packer build "${REPO_ROOT}/packer"
echo "MicroOS snapshot built successfully."
