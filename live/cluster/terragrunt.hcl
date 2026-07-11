# ═════════════════════════════════════════════════════════════════════════════
# Unit: cluster
#
# Creates the Hetzner infrastructure: k3s nodes, private network, firewall, and
# the ingress Load Balancer, then writes the kubeconfig. Apply this first
# (Terragrunt does so automatically — the platform unit depends on it).
#
# Lifecycle hooks make start/stop fully automatic:
#   - before apply:   build the MicroOS snapshot with Packer if it is missing
#                     (kube-hetzner cannot create nodes without it).
#   - before destroy: delete runtime-created PVCs and sweep leftover Hetzner
#                     CSI volumes, which live outside OpenTofu state and would
#                     otherwise be orphaned and keep billing after teardown.
# ═════════════════════════════════════════════════════════════════════════════

include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "${get_repo_root()}/modules/cluster"

  before_hook "ensure_microos_snapshot" {
    commands = ["apply"]
    execute  = ["${get_repo_root()}/scripts/ensure-microos-snapshot.sh"]
  }

  before_hook "cleanup_runtime_storage" {
    commands = ["destroy"]
    execute  = ["${get_repo_root()}/scripts/cleanup-runtime-storage.sh"]
  }
}

inputs = {
  # Write the kubeconfig to a stable path at the repo root (NOT inside the
  # .terragrunt-cache copy, which is rebuilt on every run). Export this as
  # KUBECONFIG for kubectl / helmfile after apply.
  kubeconfig_path = "${get_repo_root()}/kubeconfig.yaml"
}
