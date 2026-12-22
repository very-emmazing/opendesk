#!/usr/bin/env bash
# ═════════════════════════════════════════════════════════════════════════════
# cleanup-runtime-storage.sh — remove storage created at runtime by the CSI
# driver, so `terragrunt run --all destroy` is a COMPLETE removal.
#
# The IaC does not know about Hetzner block volumes created at runtime: when
# openDesk (or anything else) creates a PersistentVolumeClaim, the hcloud CSI
# driver provisions a Hetzner volume outside OpenTofu state. Destroying the
# cluster without removing them first leaves orphaned volumes that keep
# incurring hourly charges indefinitely.
#
# What this script does:
#   1. While the cluster is still reachable: delete the opendesk namespace and
#      all PVCs, so the CSI driver deletes the backing Hetzner volumes cleanly,
#      then wait for the CSI-backed PersistentVolumes to disappear.
#   2. Sweep the Hetzner API for any leftover volumes named "pvc-*" (the CSI
#      naming scheme) and detach + delete them. This also covers the case
#      where the cluster is already broken or unreachable.
#   3. With --with-snapshot: additionally delete the Packer-built MicroOS
#      snapshot(s) (label microos-snapshot=yes). By default the snapshot is
#      kept — it costs cents per month and makes the next build much faster.
#
# Invoked automatically as a Terragrunt before_hook on destroy of the cluster
# unit (live/cluster/terragrunt.hcl). Safe to run manually at any time.
#
# ASSUMPTION: the Hetzner project is dedicated to this cluster. The sweep in
# step 2 deletes EVERY volume in the project whose name starts with "pvc-".
#
# Requirements: curl, jq, kubectl (provisioned by `mise install`) and
# HCLOUD_TOKEN or TF_VAR_hcloud_token in the environment (run it through
# scripts/with-secrets.sh).
# ═════════════════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KUBECONFIG_FILE="${KUBECONFIG:-${REPO_ROOT}/kubeconfig.yaml}"

WITH_SNAPSHOT=false
if [[ "${1:-}" == "--with-snapshot" ]]; then
  WITH_SNAPSHOT=true
fi

TOKEN="${HCLOUD_TOKEN:-${TF_VAR_hcloud_token:-}}"
if [[ -z "${TOKEN}" ]]; then
  echo "ERROR: HCLOUD_TOKEN / TF_VAR_hcloud_token is not set." >&2
  echo "       Run this through ./scripts/with-secrets.sh." >&2
  exit 1
fi

api() { curl -fsS -H "Authorization: Bearer ${TOKEN}" "$@"; }
kc()  { kubectl --kubeconfig "${KUBECONFIG_FILE}" "$@"; }

# ── 1. In-cluster cleanup (best effort — the API sweep below is the backstop) ─
if [[ -f "${KUBECONFIG_FILE}" ]] && kc --request-timeout=10s get --raw /healthz >/dev/null 2>&1; then
  echo "Cluster reachable — deleting workload PVCs so the CSI driver removes the backing volumes..."
  kc delete namespace opendesk --ignore-not-found --wait --timeout=15m || true
  kc delete pvc --all --all-namespaces --wait --timeout=10m || true

  for _ in $(seq 1 30); do
    remaining="$(kc get pv -o json 2>/dev/null \
      | jq '[.items[] | select(.spec.csi.driver? == "csi.hetzner.cloud")] | length' || echo 0)"
    [[ "${remaining}" -eq 0 ]] && break
    echo "  waiting for ${remaining} CSI PersistentVolume(s) to be deleted..."
    sleep 10
  done
else
  echo "Cluster not reachable — skipping in-cluster cleanup, relying on the API sweep."
fi

# ── 2. API sweep: delete any leftover CSI volumes (name prefix "pvc-") ────────
echo "Sweeping the Hetzner project for leftover CSI volumes..."
found_any=false
for _ in $(seq 1 5); do # re-list until clean; per_page max is 50
  vol_ids="$(api "https://api.hetzner.cloud/v1/volumes?per_page=50" \
    | jq -r '.volumes[] | select(.name | startswith("pvc-")) | .id')"
  [[ -z "${vol_ids}" ]] && break

  found_any=true
  for id in ${vol_ids}; do
    echo "  deleting leftover volume ${id}..."
    # Detach first (async; ignore errors when already detached).
    api -X POST "https://api.hetzner.cloud/v1/volumes/${id}/actions/detach" >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
      # A transient API error must not abort the sweep — treat it as
      # "still attached" and keep polling.
      attached="$(api "https://api.hetzner.cloud/v1/volumes/${id}" 2>/dev/null | jq '.volume.server' || true)"
      [[ "${attached}" == "null" ]] && break
      sleep 2
    done
    # Best effort: a locked/stuck volume must not stop the remaining
    # deletions (it stays visible in the next re-list pass anyway).
    api -X DELETE "https://api.hetzner.cloud/v1/volumes/${id}" >/dev/null \
      || echo "  WARNING: could not delete volume ${id} (still attached or locked) — re-run this script." >&2
  done
done
if [[ "${found_any}" == "false" ]]; then
  echo "  none found."
fi

# Fail if anything is left: these volumes keep costing money, and `down` must
# not report success while they exist.
left="$(api "https://api.hetzner.cloud/v1/volumes?per_page=50" \
  | jq -r '[.volumes[] | select(.name | startswith("pvc-")) | .id] | join(" ")')"
if [[ -n "${left}" ]]; then
  echo "ERROR: CSI volumes still exist: ${left} — re-run this script." >&2
  exit 1
fi

# ── 3. Optional: delete the MicroOS snapshot(s) ───────────────────────────────
if [[ "${WITH_SNAPSHOT}" == "true" ]]; then
  echo "Deleting MicroOS snapshot(s) (label microos-snapshot=yes)..."
  img_ids="$(api -G \
    --data-urlencode "type=snapshot" \
    --data-urlencode "architecture=x86" \
    --data-urlencode "label_selector=microos-snapshot=yes" \
    "https://api.hetzner.cloud/v1/images" | jq -r '.images[].id')"
  if [[ -z "${img_ids}" ]]; then
    echo "  none found."
  else
    for id in ${img_ids}; do
      echo "  deleting snapshot ${id}..."
      api -X DELETE "https://api.hetzner.cloud/v1/images/${id}" >/dev/null
    done
  fi
fi

echo "Runtime storage cleanup complete."
