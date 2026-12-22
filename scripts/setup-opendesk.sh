#!/usr/bin/env bash
# ═════════════════════════════════════════════════════════════════════════════
# setup-opendesk.sh — deploy openDesk onto the running cluster
#
# Automates README Step 4: clones (or updates) the openDesk deployment
# repository into .opendesk-deployment/ and runs its Helmfile against the
# cluster built by `mise run up`. The starter profile in
# opendesk/starter-values.yaml (video chat and mail transport disabled) is
# injected via helmfile's --state-values-file flag, so no file inside the
# upstream clone is ever modified — the clone stays pristine and updatable.
#
# Invoked via `mise run opendesk`. Safe to re-run at any time — helmfile
# converges the release set (also how you roll out values changes).
#
# Requirements: git; helm, helmfile, kubectl, yq (provisioned by `mise install`);
# the helm-diff plugin (installed automatically if missing);
# MASTER_PASSWORD in the environment (mise loads it from .mise.local.toml),
# and kubeconfig.yaml at the repo root (written by `mise run up`).
#
# Overrides:
#   OPENDESK_DEPLOY_REPO  deployment repo URL
#                         (default: canonical openCode GitLab repo)
#   OPENDESK_DEPLOY_REF   tag/branch to deploy (default: the release pinned below)
# ═════════════════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DEPLOY_REPO="${OPENDESK_DEPLOY_REPO:-https://gitlab.opencode.de/bmi/opendesk/deployment/opendesk.git}"
# Pinned release, tested with opendesk/starter-values.yaml. Bump deliberately:
# read the upstream docs/migrations-*.md first, then run `mise run opendesk`.
DEPLOY_REF="${OPENDESK_DEPLOY_REF:-v1.21.4}"
CLONE_DIR="${REPO_ROOT}/.opendesk-deployment"
STARTER_VALUES="${REPO_ROOT}/opendesk/starter-values.yaml"

# `helmfile apply` needs the helm-diff plugin. HELM_DIFF_VERSION is the version
# openDesk's release CI uses; anything >= HELM_DIFF_MIN is accepted (openDesk's
# docs/requirements.md).
HELM_DIFF_VERSION="3.15.0"
HELM_DIFF_MIN="3.11.0"

# ── Preconditions ─────────────────────────────────────────────────────────────
export KUBECONFIG="${REPO_ROOT}/kubeconfig.yaml"
if [[ ! -f "${KUBECONFIG}" ]]; then
  echo "ERROR: ${KUBECONFIG} not found — the cluster is not up." >&2
  echo "       Run \`mise run up\` first." >&2
  exit 1
fi

if [[ -z "${MASTER_PASSWORD:-}" ]]; then
  echo "ERROR: MASTER_PASSWORD is not set. It is the bootstrap password for" >&2
  echo "       all openDesk services (required by the openDesk Helmfile)." >&2
  echo "       Add it to the [env] section of .mise.local.toml, or export it." >&2
  exit 1
fi

# DOMAIN drives openDesk's global.domain and every service subdomain. Take it
# from root.hcl so it always matches the DNS records the platform unit created;
# unset, openDesk silently falls back to "opendesk.internal".
DOMAIN="$(sed -n 's/^[[:space:]]*base_domain[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "${REPO_ROOT}/root.hcl" | head -n1)"
if [[ -z "${DOMAIN}" ]]; then
  echo "ERROR: could not read base_domain from ${REPO_ROOT}/root.hcl." >&2
  exit 1
fi
export DOMAIN

for tool in git helmfile kubectl; do
  if ! command -v "${tool}" >/dev/null; then
    echo "ERROR: ${tool} not found on PATH — run \`mise install\`." >&2
    exit 1
  fi
done

# Also required by the openDesk deployment (its docs/requirements.md).
for tool in helm yq; do
  if ! command -v "${tool}" >/dev/null; then
    echo "ERROR: ${tool} not found on PATH — run \`mise install\`." >&2
    exit 1
  fi
done

helm_diff_version() { helm plugin list | awk '$1 == "diff" { print $2 }'; }
if [[ -z "$(helm_diff_version)" ]]; then
  echo "Installing the helm-diff plugin v${HELM_DIFF_VERSION} ..."
  helm plugin install https://github.com/databus23/helm-diff --version "v${HELM_DIFF_VERSION}"
fi
helm_diff_installed="$(helm_diff_version)"
if [[ "$(printf '%s\n' "${HELM_DIFF_MIN}" "${helm_diff_installed}" | sort -V | head -n1)" != "${HELM_DIFF_MIN}" ]]; then
  echo "ERROR: helm-diff >= ${HELM_DIFF_MIN} is required, found: ${helm_diff_installed:-none}." >&2
  echo "       Remove it, then re-run: mise exec -- helm plugin uninstall diff" >&2
  exit 1
fi

if [[ ! -f "${STARTER_VALUES}" ]]; then
  echo "ERROR: ${STARTER_VALUES} not found." >&2
  exit 1
fi

# ── Clone or update the openDesk deployment repository ────────────────────────
if [[ -d "${CLONE_DIR}/.git" ]]; then
  echo "Updating existing openDesk deployment clone in ${CLONE_DIR} ..."
  git -C "${CLONE_DIR}" fetch --tags origin
  if [[ -n "${DEPLOY_REF}" ]]; then
    git -C "${CLONE_DIR}" checkout --quiet "${DEPLOY_REF}"
    # Fast-forward when the ref is a branch; a detached tag/commit is fine as-is.
    git -C "${CLONE_DIR}" symbolic-ref -q HEAD >/dev/null \
      && git -C "${CLONE_DIR}" pull --ff-only origin "${DEPLOY_REF}"
  else
    git -C "${CLONE_DIR}" pull --ff-only
  fi
else
  echo "Cloning openDesk deployment repository into ${CLONE_DIR} ..."
  git clone "${DEPLOY_REPO}" "${CLONE_DIR}"
  [[ -n "${DEPLOY_REF}" ]] && git -C "${CLONE_DIR}" checkout --quiet "${DEPLOY_REF}"
fi
echo "Deploying revision: $(git -C "${CLONE_DIR}" describe --tags --always)"

# ── Deploy via helmfile ───────────────────────────────────────────────────────
# --state-values-file merges the starter profile OVER the environment defaults
# (helmfile/environments/default/opendesk_main.yaml.gotmpl in the clone), which
# is where apps.<name>.enabled toggles live.
echo "Applying openDesk Helmfile (environment: dev, namespace: opendesk) ..."
echo "Domain: ${DOMAIN}"
echo "Starter profile: ${STARTER_VALUES} (video chat + mail transport disabled)"
(
  cd "${CLONE_DIR}"
  helmfile --state-values-file "${STARTER_VALUES}" apply -e dev -n opendesk
)

# ── Office integration ────────────────────────────────────────────────────────
# Nextcloud asks Collabora for its capabilities once an hour, and the first time
# usually before Collabora is up. Until then it offers no office files. Run that
# job now that both are ready. Not fatal: Nextcloud retries, and verify reports it.
echo "Connecting Nextcloud to Collabora ..."
kubectl -n opendesk rollout status deploy/collabora deploy/opendesk-nextcloud-aio --timeout=10m
# shellcheck disable=SC2016  # expanded inside the pod
kubectl -n opendesk exec deploy/opendesk-nextcloud-aio -- sh -c '
  cd /var/www/html &&
  id="$(php occ background-job:list --class="OCA\\Richdocuments\\Backgroundjobs\\ObtainCapabilities" --output=json | sed -n "s/.*\"id\":\"\([0-9]*\)\".*/\1/p")" &&
  php occ background-job:execute "$id" --force-execute' >/dev/null \
  || echo "WARN: could not refresh it; Nextcloud retries within an hour." >&2

# ── Verify ────────────────────────────────────────────────────────────────────
"${REPO_ROOT}/scripts/verify-opendesk.sh"

# ── Next steps ────────────────────────────────────────────────────────────────
cat <<EOF

openDesk deployed. Next steps (README Step 5):
  Portal:          https://portal.${DOMAIN}
  Admin password:  kubectl -n opendesk get secret ums-nubus-credentials \\
                     -o jsonpath='{.data.administrator_password}' | base64 -d
  Pod status:      kubectl -n opendesk get pods
  Check again:     mise run verify
EOF
