#!/usr/bin/env bash
# ═════════════════════════════════════════════════════════════════════════════
# verify-opendesk.sh — check that openDesk really works after a deployment
#
# `helmfile apply` succeeding does not mean the applications work. This checks
# what has silently broken before: certificate, pods, unexpected Load
# Balancers, the user/portal sync, the office integration and the public pages.
#
# Read-only. Invoked via `mise run verify` and at the end of `mise run opendesk`.
# Checks that need time after a fresh install are retried until VERIFY_TIMEOUT
# seconds (default 900) have passed in total.
#
# NOT covered: anything behind a login. Sign in once as a normal user.
# ═════════════════════════════════════════════════════════════════════════════
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export KUBECONFIG="${REPO_ROOT}/kubeconfig.yaml"
DOMAIN="$(sed -n 's/^[[:space:]]*base_domain[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "${REPO_ROOT}/root.hcl" | head -n1)"
DEADLINE=$((SECONDS + ${VERIFY_TIMEOUT:-900}))
failures=0

k() { kubectl --request-timeout=20s -n opendesk "$@"; }

# Every check prints its problem and returns 1, or prints nothing and returns 0.
check_nodes() {
  local bad
  bad="$(kubectl --request-timeout=20s get nodes --no-headers 2>&1 | awk '$2 != "Ready" {print $1, $2}')"
  [[ -z "${bad}" ]] || { echo "not ready: ${bad}"; return 1; }
}

# Pods must be ready. Pods of jobs are judged by the job: a job may succeed on a
# retry and leave failed pods behind. Jobs of CronJobs are ignored.
check_workloads() {
  local bad
  bad="$(k get pods,jobs -o json | jq -r '
    [.items[] | select(.kind == "Pod" and all(.metadata.ownerReferences[]?; .kind != "Job"))
      | select(any(.status.conditions[]?; .type == "Ready" and .status == "True") | not) | .metadata.name]
    + [.items[] | select(.kind == "Job" and all(.metadata.ownerReferences[]?; .kind != "CronJob"))
      | select(any(.status.conditions[]?; .type == "Complete" and .status == "True") | not) | "job/" + .metadata.name]
    + (if (.items | length) == 0 then ["nothing deployed"] else [] end)
    | join(", ")')" || { echo "cannot read pods"; return 1; }
  [[ -z "${bad}" ]] || { echo "not ready: ${bad}"; return 1; }
}

check_certificate() {
  [[ "$(k get certificate -o json | jq '(.items | length) > 0 and all(.items[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))')" == "true" ]] \
    || { echo "not issued yet: kubectl -n opendesk describe certificate"; return 1; }
}

# Each further LoadBalancer Service is a billed Hetzner Load Balancer.
check_load_balancers() {
  local extra
  extra="$(kubectl --request-timeout=20s get svc -A -o json \
    | jq -r '[.items[] | select(.spec.type == "LoadBalancer" and .metadata.name != "haproxy-ingress") | .metadata.name] | join(", ")')" \
    || { echo "cannot read services"; return 1; }
  [[ -z "${extra}" ]] || { echo "unexpected: ${extra}"; return 1; }
}

# Directory changes reach the portal and all applications through the LDAP
# notifier and listener. If the listener lags behind, tiles and users are missing.
check_directory_sync() {
  local written seen
  written="$(k exec ums-ldap-server-primary-0 -c main -- cat /var/lib/univention-ldap/last_id 2>/dev/null)"
  seen="$(k exec ums-provisioning-udm-listener-0 -c main -- cat /var/lib/univention-directory-listener/notifier_id 2>/dev/null)"
  [[ -n "${written}" && "${written}" -gt 0 && "${seen:-0}" -ge "${written}" ]] \
    || { echo "listener at ${seen:-?} of ${written:-?} changes"; return 1; }
}

# The portal rebuilds its data change by change; it has caught up once nothing
# is waiting in its queue, i.e. it logged no update for 30 seconds.
check_portal_data() {
  local recent
  recent="$(k logs ums-portal-consumer-0 -c main --since=30s 2>/dev/null)" || { echo "cannot read the portal consumer"; return 1; }
  ! grep -q 'Updating portal' <<<"${recent}" || { echo "portal is still processing changes"; return 1; }
}

# Nextcloud offers office files only after it fetched Collabora's capabilities.
check_office() {
  # shellcheck disable=SC2016  # PHP variables, not shell
  local code='require "/var/www/html/lib/base.php"; \OC_App::loadApp("richdocuments"); exit(count(\OCP\Server::get(\OCA\Richdocuments\Service\CapabilitiesService::class)->getCapabilities()) > 0 ? 0 : 1);'
  k exec deploy/opendesk-nextcloud-aio -- php -r "${code}" >/dev/null 2>&1 \
    || { echo "Nextcloud has not loaded Collabora's capabilities"; return 1; }
}

# IPv4 address of the ingress Load Balancer.
ingress_ip() {
  kubectl --request-timeout=20s -n haproxy-ingress get svc haproxy-ingress -o json \
    | jq -r '[.status.loadBalancer.ingress[]?.ip | select(. != null and (contains(":") | not))][0] // empty'
}

# Asks a public resolver over HTTPS: this machine may still cache old answers.
check_dns() {
  local ip name answer bad=""
  ip="$(ingress_ip)"
  [[ -n "${ip}" ]] || { echo "ingress has no IPv4 address"; return 1; }
  for name in "${DOMAIN}" "portal.${DOMAIN}"; do
    answer="$(curl -fsS -m 20 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=${name}&type=A" 2>/dev/null \
      | jq -r '[.Answer[]? | select(.type == 1) | .data] | join(",")')"
    [[ "${answer}" == "${ip}" ]] || bad+=" ${name}=${answer:-none}"
  done
  [[ -z "${bad}" ]] || { echo "expected ${ip}, got:${bad}"; return 1; }
}

# Talks to the Load Balancer directly, with normal certificate validation.
check_pages() {
  local ip path host code bad=""
  ip="$(ingress_ip)"
  [[ -n "${ip}" ]] || { echo "ingress has no IPv4 address"; return 1; }
  for path in portal:/univention/portal/ chat:/ files:/login projects:/login wiki:/ webmail:/appsuite/ office:/hosting/discovery; do
    host="${path%%:*}.${DOMAIN}"
    code="$(curl -sSL -m 20 --connect-to "::${ip}:" -o /dev/null -w '%{http_code}' "https://${host}${path#*:}" 2>/dev/null)"
    [[ "${code}" == "200" ]] || bad+=" ${path%%:*}=${code}"
  done
  [[ -z "${bad}" ]] || { echo "unexpected answer:${bad}"; return 1; }
}

# A stale DNS cache here is no fault of the deployment, so it only warns.
warn_local_dns() {
  local code
  code="$(curl -sS -m 20 -o /dev/null -w '%{http_code}' "https://portal.${DOMAIN}/" 2>/dev/null)"
  [[ "${code}" != "000" ]] || echo "  WARN  this machine cannot reach portal.${DOMAIN} yet, probably a stale DNS cache"
}

run() {
  local label="$1" problem
  shift
  until problem="$("$@")"; do
    if [[ ${SECONDS} -ge ${DEADLINE} ]]; then
      echo "  FAIL  ${label}: ${problem}"
      failures=$((failures + 1))
      return
    fi
    sleep 10
  done
  echo "  ok    ${label}"
}

echo "Verifying openDesk on ${DOMAIN} (waits up to ${VERIFY_TIMEOUT:-900}s for services to settle)"
run "nodes ready" check_nodes
run "pods and jobs" check_workloads
run "certificate issued" check_certificate
run "no extra Load Balancer" check_load_balancers
run "directory changes delivered" check_directory_sync
run "portal data up to date" check_portal_data
run "office in Nextcloud" check_office
run "public DNS" check_dns
run "public pages" check_pages
warn_local_dns

echo
if [[ ${failures} -gt 0 ]]; then
  echo "Verification failed: ${failures} problem(s)."
  exit 1
fi
echo "Verification passed. Not covered: anything behind a login."
