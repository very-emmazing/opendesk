#!/usr/bin/env bash
# ═════════════════════════════════════════════════════════════════════════════
# preflight.sh — catch what would break `mise run up` before anything is built
#
# Read-only: it creates, changes and deletes nothing, and never prints secrets.
# Runs on its own (`mise run preflight`) and as the first step of `mise run up`.
#
# FAIL = `mise run up` would break or do something unexpected (exit 1).
# WARN = worth knowing, or only needed later for `mise run opendesk`.
#
# NOT checked: Hetzner's per-project limits (e.g. shared vCPU cores). The API
# does not expose them; exceeding one fails mid-build with
# `resource_limit_exceeded`. The cores needed are printed instead.
# ═════════════════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
failures=0
ok()   { echo "  ok    $*"; }
warn() { echo "  WARN  $*"; }
fail() { echo "  FAIL  $*"; failures=$((failures + 1)); }

# Value of an input: TF_VAR_<name> wins, as in Terragrunt, then root.hcl.
input() {
  local env_name="TF_VAR_$1"
  if [[ -n "${!env_name:-}" ]]; then
    echo "${!env_name}"
  else
    sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"?([^\"#[:space:]]+)\"?.*/\1/p" "${REPO_ROOT}/root.hcl" | head -n1
  fi
}

# GET <url> with a bearer token, kept out of the process list.
get() { curl -fsS -m 20 -H @<(printf 'Authorization: Bearer %s' "$1") "$2" 2>/dev/null; }

echo "Tools"
missing=""
for tool in tofu terragrunt packer kubectl jq curl ssh-keygen; do
  command -v "${tool}" >/dev/null || missing+=" ${tool}"
done
if [[ -n "${missing}" ]]; then
  fail "not on PATH:${missing} — run \`mise install\`"
  echo "Preflight failed."
  exit 1 # the checks below need jq and curl
fi
ok "all found"

echo "Settings (Bitwarden, .mise.local.toml)"
unset_vars=""
for name in TF_VAR_hcloud_token TF_VAR_cloudflare_api_token TF_VAR_cloudflare_zone_id TF_VAR_letsencrypt_email; do
  value="${!name:-}"
  [[ -z "${value}" || "${value}" == YOUR_* || "${value}" == "you@example.com" ]] && unset_vars+=" ${name}"
done
if [[ -n "${unset_vars}" ]]; then fail "missing or still a placeholder:${unset_vars}"; else ok "required values set"; fi

master="${MASTER_PASSWORD:-}"
if [[ -z "${master}" || "${master}" == "CHOOSE_A_STRONG_PASSWORD" ]]; then
  warn "MASTER_PASSWORD not set — needed later by \`mise run opendesk\`"
elif [[ ${#master} -lt 16 ]]; then
  warn "MASTER_PASSWORD is under 16 characters; every openDesk secret derives from it"
fi
if [[ -n "$(find "${REPO_ROOT}/.mise.local.toml" -perm +044 2>/dev/null || find "${REPO_ROOT}/.mise.local.toml" -perm /044 2>/dev/null)" ]]; then
  warn ".mise.local.toml is readable by other users — run \`chmod 600 .mise.local.toml\`"
fi

echo "SSH key"
public_key="${TF_VAR_ssh_public_key_path:-~/.ssh/id_ed25519.pub}"
private_key="${TF_VAR_ssh_private_key_path:-~/.ssh/id_ed25519}"
public_key="${public_key/#\~/${HOME}}"
private_key="${private_key/#\~/${HOME}}"
if [[ ! -r "${public_key}" || ! -r "${private_key}" ]]; then
  fail "no readable key pair at ${private_key} and ${public_key}"
elif ! derived="$(ssh-keygen -y -P "" -f "${private_key}" 2>/dev/null)"; then
  fail "${private_key} is passphrase-protected, too open (needs mode 600) or invalid"
elif [[ "$(awk '{print $1, $2}' <<<"${derived}")" != "$(awk '{print $1, $2}' "${public_key}")" ]]; then
  fail "${public_key} does not belong to ${private_key}"
else
  ok "key pair usable"
fi

echo "Cloudflare"
zone_name="$(input cloudflare_zone_name)"
if ! zone="$(get "${TF_VAR_cloudflare_api_token:-}" "https://api.cloudflare.com/client/v4/zones/${TF_VAR_cloudflare_zone_id:-}" | jq -er '.result.name')"; then
  fail "cannot read the zone — check TF_VAR_cloudflare_api_token and TF_VAR_cloudflare_zone_id"
elif [[ "${zone}" != "${zone_name}" ]]; then
  fail "zone ID belongs to ${zone}, but root.hcl expects ${zone_name}"
else
  ok "zone ${zone} readable"
fi

echo "Hetzner"
api="https://api.hetzner.cloud/v1"
token="${TF_VAR_hcloud_token:-}"
cluster="$(input cluster_name)"
location="$(input location)"
if ! servers="$(get "${token}" "${api}/servers?per_page=50" | jq -ce '.servers')"; then
  fail "cannot list servers — check TF_VAR_hcloud_token"
else
  ok "token works"
  cores=0

  # check_pool <label> <server name prefix> <type> <count>
  check_pool() {
    local label="$1" prefix="$2" type="$3" count="$4" existing other info
    existing="$(jq --arg p "${prefix}" '[.[] | select(.name | startswith($p))] | length' <<<"${servers}")"
    other="$(jq -r --arg p "${prefix}" --arg t "${type}" \
      '[.[] | select((.name | startswith($p)) and .server_type.name != $t) | .server_type.name] | unique | join(", ")' <<<"${servers}")"

    if [[ -n "${other}" ]]; then
      fail "${label}: running as ${other}, but configured as ${type} — \`up\` would change them (set the matching TF_VAR_*_type)"
    fi
    if [[ "${existing}" -gt "${count}" ]]; then
      fail "${label}: ${existing} running, but only ${count} configured — \`up\` would delete some"
    fi

    if ! info="$(get "${token}" "${api}/server_types?name=${type}" | jq -ce '.server_types[0] // empty')"; then
      fail "${label}: unknown server type ${type}"
      return
    fi
    cores=$((cores + count * $(jq '.cores' <<<"${info}")))
    if [[ "${existing}" -ge "${count}" ]]; then
      ok "${label}: ${existing} already running"
    elif jq -e --arg l "${location}" '.locations[] | select(.name == $l) | .available' <<<"${info}" >/dev/null; then
      ok "${label}: ${count} × ${type} available in ${location} (${existing} running)"
    else
      fail "${label}: ${type} is currently not available in ${location}"
    fi
  }
  check_pool "control plane" "${cluster}-cp-" "$(input control_plane_type)" 1
  check_pool "workers" "${cluster}-workers-" "$(input agent_type)" "$(input agent_count)"
  echo "        ${cores} vCPU cores needed in total — your Hetzner project limit must allow that"

  if ! snapshots="$(get "${token}" "${api}/images?type=snapshot&architecture=x86&label_selector=microos-snapshot=yes" | jq -e '.images | length')"; then
    fail "cannot list snapshots"
  elif [[ "${snapshots}" -eq 0 ]]; then
    warn "no MicroOS snapshot yet — \`up\` builds one first (~10 min)"
  else
    ok "MicroOS snapshot present"
  fi
fi

echo
if [[ "${failures}" -gt 0 ]]; then
  echo "Preflight failed: ${failures} problem(s). Nothing was changed."
  exit 1
fi
echo "Preflight passed."
