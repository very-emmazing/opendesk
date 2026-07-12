#!/usr/bin/env bash
# ═════════════════════════════════════════════════════════════════════════════
# setup-opendesk.sh — deploy openDesk onto the running cluster
#
# Automates README Step 4: clones (or updates) the openDesk deployment
# repository into .opendesk-deployment/ and runs its Helmfile against the
# cluster built by `mise run up`. The starter profile in
# opendesk/starter-values.yaml (video chat and mail backend disabled) is
# injected via helmfile's --state-values-file flag, so no file inside the
# upstream clone is ever modified — the clone stays pristine and updatable.
#
# Invoked via `mise run opendesk`. Safe to re-run at any time — helmfile
# converges the release set (also how you roll out values changes).
#
# Requirements: git, helmfile, kubectl (provisioned by `mise install`),
# MASTER_PASSWORD in the environment (mise loads it from .mise.local.toml),
# and kubeconfig.yaml at the repo root (written by `mise run up`).
#
# Overrides:
#   OPENDESK_DEPLOY_REPO  deployment repo URL
#                         (default: canonical openCode GitLab repo)
#   OPENDESK_DEPLOY_REF   tag/branch to deploy (default: default branch)
# ═════════════════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DEPLOY_REPO="${OPENDESK_DEPLOY_REPO:-https://gitlab.opencode.de/bmi/opendesk/deployment/opendesk.git}"
DEPLOY_REF="${OPENDESK_DEPLOY_REF:-}"
CLONE_DIR="${REPO_ROOT}/.opendesk-deployment"
STARTER_VALUES="${REPO_ROOT}/opendesk/starter-values.yaml"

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

for tool in git helm helmfile kubectl; do
  if ! command -v "${tool}" >/dev/null; then
    echo "ERROR: ${tool} not found on PATH — run \`mise install\`." >&2
    exit 1
  fi
done

# helmfile apply shells out to helm and needs the helm-diff plugin; catch a
# missing plugin here instead of deep inside the 35-chart apply.
if ! helm plugin list 2>/dev/null | grep -q '^diff'; then
  echo "ERROR: the helm-diff plugin is not installed (required by \`helmfile apply\`)." >&2
  echo "       Install it with: helmfile init" >&2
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
    # A previous run may have pinned a tag/commit (detached HEAD); return to
    # the remote default branch before fast-forwarding, or `git pull` aborts.
    if ! git -C "${CLONE_DIR}" symbolic-ref -q HEAD >/dev/null; then
      default_branch="$(git -C "${CLONE_DIR}" rev-parse --abbrev-ref origin/HEAD | cut -d/ -f2-)"
      git -C "${CLONE_DIR}" checkout --quiet "${default_branch}"
    fi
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
echo "Starter profile: ${STARTER_VALUES} (video chat + mail backend disabled)"
(
  cd "${CLONE_DIR}"
  helmfile --state-values-file "${STARTER_VALUES}" apply -e dev -n opendesk
)

# ── Next steps ────────────────────────────────────────────────────────────────
base_domain="$(sed -n 's/^[[:space:]]*base_domain[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "${REPO_ROOT}/root.hcl" | head -n1)"
base_domain="${base_domain:-od.heinle.eu.org}"

cat <<EOF

openDesk deployed. Next steps (README Step 5):
  Portal:          https://portal.${base_domain}
  Admin password:  kubectl -n opendesk get secret ums-nubus-credentials \\
                     -o jsonpath='{.data.administrator_password}' | base64 -d
  Pod status:      kubectl -n opendesk get pods
                   (allow 5-10 min for init containers/migrations to finish)
EOF
