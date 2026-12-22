# ═════════════════════════════════════════════════════════════════════════════
# Root Terragrunt configuration
#
# Inherited by every unit under live/ via `include "root"`. Centralises:
#   - the OpenTofu binary (so `tofu` is used instead of `terraform`)
#   - state backend generation (local backend, persisted outside the cache)
#   - common, non-secret inputs shared across units
#
# Secrets and account-specific values are NOT defined here. They are supplied
# as TF_VAR_* environment variables and flow through automatically:
#   TF_VAR_hcloud_token, TF_VAR_cloudflare_api_token,
#   TF_VAR_cloudflare_zone_id, TF_VAR_letsencrypt_email
# Secrets come from Bitwarden (fnox.toml), the rest from .mise.local.toml.
# ═════════════════════════════════════════════════════════════════════════════

# Drive OpenTofu, not Terraform. Requires `tofu` on PATH (provided by mise).
terraform_binary = "tofu"

# ── State backend ─────────────────────────────────────────────────────────────
# Local backend for an ephemeral eval cluster. Terragrunt runs each unit from a
# copy in .terragrunt-cache, so the state path is pinned to a stable directory
# at the repo root (state/<unit>/terraform.tfstate) rather than inside the cache.
#
# state/ is .gitignored — local state contains plaintext secrets and resource
# IDs and must never be committed.
remote_state {
  backend = "local"

  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }

  config = {
    path = "${get_repo_root()}/state/${path_relative_to_include()}/terraform.tfstate"
  }
}

# ── Common inputs ─────────────────────────────────────────────────────────────
# Shared, non-secret tunables. Edit here to change them once for every unit.
# Units only declare the variables they actually use; OpenTofu silently ignores
# TF_VAR_* values for variables a given module doesn't declare, so it is safe to
# pass the full set to both units.
inputs = {
  cluster_name         = "opendesk-eval"
  location             = "nbg1"
  base_domain          = "od.heinle.eu.org"
  cloudflare_zone_name = "heinle.eu.org"

  # Node sizing — x86 only, never CAX/ARM.
  # Hetzner shared-x86 line: cx23 = 2 vCPU/4 GB, cx33 = 4/8, cx43 = 8/16,
  # cx53 = 16/32; cpx42 (AMD) = 8/16, used here because cx43 is often sold out.
  # Keep total agent RAM >= 32 GB (openDesk eval minimum).
  control_plane_type = "cx23"  # 2 vCPU / 4 GB  — k3s system only
  agent_type         = "cpx42" # 8 vCPU / 16 GB — openDesk workloads
  agent_count        = 3       # 3 × cpx42 = 24 vCPU / 48 GB total

  # Hetzner Load Balancer for ingress.
  lb_type = "lb11" # 5 Gbit/s, up to 25 targets

  # SSH key paths — override via TF_VAR_ssh_public_key_path in .mise.local.toml.
  # get_env() resolves at Terragrunt evaluation time (not tofu), so the value is
  # always concrete regardless of whether TF_VAR_* vars are pre-loaded in the shell.
  ssh_public_key_path  = get_env("TF_VAR_ssh_public_key_path", "~/.ssh/id_ed25519.pub")
  ssh_private_key_path = get_env("TF_VAR_ssh_private_key_path", "~/.ssh/id_ed25519")
}
