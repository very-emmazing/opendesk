variable "hcloud_token" {
  description = "Hetzner Cloud API token (Read & Write scope). Create at https://console.hetzner.cloud → Security → API Tokens. Pass via TF_VAR_hcloud_token (never commit it)."
  type        = string
  sensitive   = true
}

variable "ssh_public_key_path" {
  description = "Path to the SSH public key file that will be registered on the cluster nodes."
  type        = string
  default     = "~/.ssh/id_ed25519.pub"
}

variable "ssh_private_key_path" {
  description = "Path to the SSH private key used by the kube-hetzner module to bootstrap k3s on the nodes via cloud-init / SSH. The key is never stored in state."
  type        = string
  default     = "~/.ssh/id_ed25519"
}

variable "cluster_name" {
  description = "Logical name for the cluster. Used as a prefix for Hetzner Cloud resource names (servers, networks, firewalls, load balancers)."
  type        = string
  default     = "opendesk-eval"
}

variable "control_plane_type" {
  description = <<-EOT
    Hetzner Cloud server type for the control-plane node.

    MUST be an x86/Intel instance — ARM (CAX/Ampere) is NOT supported by
    openDesk. Several openDesk container images and Python wheels ship x86-only
    binaries and will crash-loop on ARM nodes.

    The control-plane node only runs k3s system components (API server,
    scheduler, controller-manager, etcd). cx23 (2 vCPU / 4 GB) is sufficient.
  EOT
  type        = string
  default     = "cx23"

  validation {
    condition     = !startswith(lower(var.control_plane_type), "cax")
    error_message = "ARM/Ampere instances (CAX prefix) are not supported by openDesk. Use an x86 type such as cx23."
  }
}

variable "agent_type" {
  description = <<-EOT
    Hetzner Cloud server type for the agent (worker) nodes.

    MUST be an x86/Intel instance — ARM (CAX/Ampere) is NOT supported by
    openDesk. Several openDesk container images and Python wheels ship x86-only
    binaries and will crash-loop on ARM nodes.

    cpx42 provides 8 vCPU / 16 GB RAM per node. With the default 3 agents the
    cluster has 24 vCPU / 48 GB available for workloads — well above the
    openDesk evaluation minimum of 12 vCPU / 32 GB.

    CAUTION: cx33 is only 4 vCPU / 8 GB. Three cx33 agents (24 GB total) fall
    below the openDesk RAM minimum; keep total agent RAM at 32 GB or more.
  EOT
  type        = string
  default     = "cpx42"

  validation {
    condition     = !startswith(lower(var.agent_type), "cax")
    error_message = "ARM/Ampere instances (CAX prefix) are not supported by openDesk. Use an x86 type such as cpx42."
  }
}

variable "agent_count" {
  description = "Number of agent (worker) nodes. Three cpx42 nodes provide 24 vCPU / 48 GB, comfortably above the openDesk evaluation minimum of 12 vCPU / 32 GB."
  type        = number
  default     = 3

  validation {
    condition     = var.agent_count >= 1
    error_message = "At least one agent node is required — all openDesk workloads run on the agent pool."
  }
}

variable "lb_type" {
  description = "Hetzner Load Balancer type for the ingress LB. lb11 (5 Gbit/s, 25 targets) is sufficient for an evaluation cluster."
  type        = string
  default     = "lb11"
}

variable "location" {
  description = "Hetzner Cloud datacenter location for the nodes, network, and load balancer."
  type        = string
  default     = "nbg1"
}

variable "kubeconfig_path" {
  description = "Absolute path where the cluster kubeconfig is written. Set by Terragrunt to a stable location outside the .terragrunt-cache directory so kubectl/helmfile can find it after apply."
  type        = string
  default     = "kubeconfig.yaml"
}

# ── Firewall exposure ─────────────────────────────────────────────────────────
# kube-hetzner opens SSH (22) and the Kubernetes API (6443) to the whole
# Internet by default (["0.0.0.0/0", "::/0"]). For an eval cluster driven from
# one operator's machine, restrict these to that machine's public IP. Setting
# both to a /32 (+ /128) removes the two largest exposed attack surfaces.
#
#   TF_VAR_firewall_ssh_source='["203.0.113.7/32"]'
#   TF_VAR_firewall_kube_api_source='["203.0.113.7/32"]'
#
# The kube-API list MUST include every source that runs Terragrunt against the
# platform unit (the kubernetes/helm/kubectl providers connect to 6443). If you
# apply from CI with a dynamic runner IP, leave the API open or add the runner
# egress range. The default preserves the module's open behaviour so nothing
# breaks until you deliberately lock it down.
variable "firewall_ssh_source" {
  description = "CIDR list allowed to reach SSH (port 22) on the nodes. Defaults to open; set to your operator IP (e.g. [\"203.0.113.7/32\"]) to lock it down."
  type        = list(string)
  default     = ["0.0.0.0/0", "::/0"]
}

variable "firewall_kube_api_source" {
  description = "CIDR list allowed to reach the Kubernetes API (port 6443). Defaults to open; must include every host that runs Terragrunt against the platform unit."
  type        = list(string)
  default     = ["0.0.0.0/0", "::/0"]
}

# ── Automatic upgrades ────────────────────────────────────────────────────────
# kube-hetzner enables automatic k3s and OS upgrades by default, and kured
# reboots nodes to apply kernel updates. On a short-lived eval cluster an
# unattended reboot mid-demo is disruptive and buys little, so this defaults to
# false. Set true for clusters that live for weeks and should self-patch.
variable "enable_automatic_upgrades" {
  description = "Enable kube-hetzner's automatic k3s + OS upgrades (and the kured reboots that apply them). Defaults to false — recommended off for an ephemeral eval, on for long-lived clusters."
  type        = bool
  default     = false
}
