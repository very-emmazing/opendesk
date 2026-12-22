# openDesk on Hetzner Cloud — OpenTofu + Terragrunt IaC

Infrastructure-as-Code that provisions an ephemeral multi-node Kubernetes
cluster on Hetzner Cloud and prepares it as a platform for evaluating
[openDesk](https://zendis.de/opendesk) (the open workplace suite by ZenDiS).

The stack is built with **OpenTofu** (not Terraform), orchestrated by
**Terragrunt**, with the whole toolchain pinned via **mise**.

**What the IaC manages:**

| Layer | Where |
|---|---|
| MicroOS node snapshot | `packer/` — built automatically when missing (before-apply hook) |
| Hetzner nodes, network, firewall | `modules/cluster` (`hcloud` provider) |
| k3s cluster + cert-manager | `modules/cluster` → `kube-hetzner/kube-hetzner/hcloud` v3.4.0 |
| Hetzner Load Balancer (ingress) | `modules/cluster` (`hcloud_load_balancer`) |
| haproxy-ingress (Deployment, LB Service) | `modules/platform` (`helm_release`) |
| ClusterIssuer `letsencrypt-prod` + CF token Secret | `modules/platform` (`kubectl_manifest` + `kubernetes_secret_v1`) |
| Cloudflare DNS (`*.od.heinle.eu.org`, `od.heinle.eu.org`) | `modules/platform` (`cloudflare` provider) |
| Runtime CSI volume cleanup | `scripts/cleanup-runtime-storage.sh` — before-destroy hook |

**Lifecycle TL;DR:** `mise run up` builds everything from a bare Hetzner
project with no manual steps; `mise run down` removes everything again,
including the runtime-created block volumes that plain `destroy` would orphan.

**What it does NOT manage:**

openDesk itself is deployed by its own Helmfile in a separate step after the
infrastructure is up (`mise run opendesk`, which wraps
`scripts/setup-opendesk.sh` — see Step 4). Wrapping the 35+ openDesk Helm
charts in `helm_release` resources would be unmaintainable, so the Helmfile
step stays outside the IaC; only its invocation is scripted.

---

## Repository layout

```
.
├── .mise.toml                  # pinned toolchain + the `up` / `down` lifecycle tasks
├── .mise.local.toml.example    # template for account values (copy to .mise.local.toml)
├── fnox.toml                   # names of the Bitwarden items that hold the secrets
├── root.hcl                    # root Terragrunt config: tofu binary, state backend, common inputs
├── .github/workflows/          # CI: fmt + `terragrunt run --all validate` (validate.yml)
├── packer/                     # MicroOS snapshot template (built automatically when missing)
├── scripts/
│   ├── ensure-microos-snapshot.sh   # before-apply hook: Packer-build snapshot if absent
│   ├── cleanup-runtime-storage.sh   # before-destroy hook: delete PVCs + sweep CSI volumes
│   ├── preflight.sh                 # `mise run preflight`: read-only check before `up`
│   ├── with-secrets.sh              # runs a command with the secrets from Bitwarden
│   ├── setup-opendesk.sh            # `mise run opendesk`: clone deployment repo + helmfile apply
│   └── verify-opendesk.sh           # `mise run verify`: read-only check after the deployment
├── opendesk/
│   └── starter-values.yaml     # helmfile values fragment: video chat + mail transport disabled
├── modules/
│   ├── cluster/                # Hetzner nodes + network + Load Balancer + kubeconfig
│   └── platform/               # haproxy-ingress + cert-manager + Cloudflare DNS
└── live/
    ├── cluster/terragrunt.hcl  # cluster unit (carries the lifecycle hooks)
    └── platform/terragrunt.hcl # platform unit (depends on cluster)
```

### Why two units instead of one?

The Kubernetes / Helm / kubectl providers need a **live cluster API** to
configure themselves — which doesn't exist until the cluster module has run.
In a single state this forces the awkward two-phase
`tofu apply -target=… ` then `tofu apply` workaround.

Splitting into a `cluster` unit and a `platform` unit, with the platform unit
declaring a Terragrunt `dependency "cluster"`, removes that entirely:
`terragrunt run --all apply` builds the cluster first, then feeds its outputs
(API endpoint + credentials, Load Balancer ID/IP) straight into the platform
unit's providers. **This dependency-ordering is exactly where Terragrunt earns
its place** — a single unit would gain nothing from it.

---

## Step 0 — Install the toolchain with mise

All tools are pinned in [`.mise.toml`](./.mise.toml). Install
[mise](https://mise.jdx.dev) once, then let it provision everything:

```bash
# Install mise (see https://mise.jdx.dev/getting-started.html for other methods)
curl https://mise.run | sh

cd opendesk
mise trust          # approve this repo's .mise.toml
mise install        # installs opentofu, terragrunt, packer, kubectl, helm, helmfile, yq, jq

mise exec -- tofu version
mise exec -- terragrunt --version
```

Either prefix commands with `mise exec --`, or run `mise activate` in your
shell so the pinned binaries are on `PATH` automatically. The rest of this
README assumes the tools are active (plain `terragrunt`, `tofu`, `kubectl`).

> Versions in `.mise.toml` are pinned to exact patch versions (mise's aqua
> backend requires exact pins). Bump them deliberately when upgrading.

## Step 1 — Provide credentials

**Secrets** live in Bitwarden (or a self-hosted Vaultwarden), never in a file.
[`fnox.toml`](./fnox.toml) names the items; [fnox](https://fnox.jdx.dev/) reads
the values when a command needs them. Create three Login items with exactly
these names and put the secret in the **password** field:

| Bitwarden item | Password field |
|---|---|
| `openDesk IaC Hetzner` | Hetzner Console → Security → API Tokens → Create (Read & Write) |
| `openDesk IaC Cloudflare` | Cloudflare → My Profile → API Tokens → `Zone.DNS:Edit` scoped to `heinle.eu.org` |
| `openDesk IaC Master Password` | A strong password, e.g. `openssl rand -base64 32`. Seeds all openDesk secrets; keep it as long as the deployment exists |

```bash
bw config server https://<your-server>   # once per machine, only if self-hosted
bw login                                 # once per machine
```

The mise tasks that need secrets ask for the Bitwarden master password. To enter
it only once per shell: `export BW_SESSION="$(bw unlock --raw)"`. Run any other
command that needs secrets through `./scripts/with-secrets.sh <command>`.

**Account-specific, non-secret values** live in `.mise.local.toml`, which is
`.gitignored` and loaded by mise automatically:

```bash
cp .mise.local.toml.example .mise.local.toml
$EDITOR .mise.local.toml     # fill in the two required values
```

| Variable | Where to get it |
|---|---|
| `TF_VAR_cloudflare_zone_id` | Cloudflare → select `heinle.eu.org` → Overview → Zone ID |
| `TF_VAR_letsencrypt_email` | Any email for the ACME account |

You also need an SSH key pair (defaults to `~/.ssh/id_ed25519[.pub]`; override
with `TF_VAR_ssh_public_key_path` / `TF_VAR_ssh_private_key_path` in `.mise.local.toml`).

Non-secret tunables (cluster name, location, node sizes, LB type, base domain)
live centrally in [`root.hcl`](./root.hcl) — edit them there.

## Step 2 — Build the whole stack with one command

```bash
mise run up
```

That's it — the build is fully automatic. `mise run up` first runs a read-only
preflight check (`scripts/preflight.sh`, also available as `mise run
preflight`): credentials, SSH key pair, server type availability, and whether
running nodes still match the configuration. It stops before anything is built
if one of them would break the run. Hetzner's per-project limits cannot be
queried, so it only prints the vCPU cores needed. Then it runs
`terragrunt --non-interactive --working-dir live run --all -- apply`,
and a Terragrunt `before_hook` on the cluster unit makes it self-contained:

0. **MicroOS snapshot check** (`scripts/ensure-microos-snapshot.sh`) — the
   kube-hetzner module boots nodes from an openSUSE MicroOS snapshot that must
   exist in your Hetzner project. The hook checks for it via the Hetzner API
   and, only on the very first run, builds it with Packer (**~10 min**, using a
   temporary server that Packer cleans up afterwards). Subsequent runs skip
   this instantly.
1. **cluster** (~5–10 min) — creates the Hetzner servers, boots MicroOS,
   installs k3s + Hetzner CCM/CSI + cert-manager, provisions the Load
   Balancer, and writes `kubeconfig.yaml` to the repo root.
2. **platform** (~3–5 min) — installs haproxy-ingress (LoadBalancer Service
   bound to the LB), the `letsencrypt-prod` ClusterIssuer, and the Cloudflare
   A records for `*.od.heinle.eu.org` / `od.heinle.eu.org`.

Total: **~10–15 minutes** (~20–25 on the very first run, when the snapshot is
built).

To review plans interactively instead, run
`./scripts/with-secrets.sh terragrunt --working-dir live run --all -- apply` yourself and confirm each
prompt. To work on a single unit:

```bash
./scripts/with-secrets.sh terragrunt --working-dir live/cluster apply
./scripts/with-secrets.sh terragrunt --working-dir live/platform apply
```

> Planning the **platform** unit before the cluster exists requires the cluster
> to be applied first (its providers need a live API). `run --all apply` handles
> this ordering for you. For a from-scratch dry run, apply `cluster` first,
> then plan the platform unit.

## Step 3 — Verify the platform

```bash
export KUBECONFIG="$(pwd)/kubeconfig.yaml"   # written by the cluster unit

kubectl get nodes
# Expected: 4 nodes (1 control-plane + 3 agents), STATUS=Ready

kubectl get storageclass
# Expected: hcloud-volumes (default)  — local-path should NOT appear

kubectl get ingressclass
# Expected: haproxy (default)

kubectl -n cert-manager get clusterissuer letsencrypt-prod
# Expected: READY=True  (may take 30–60 s for ACME registration)

kubectl -n haproxy-ingress get svc
# Expected: haproxy-ingress  TYPE=LoadBalancer  with the Hetzner LB EXTERNAL-IP
```

## Step 4 — Deploy openDesk

> openDesk ships as a Helmfile orchestrating 35+ Helm charts with its own
> environment layering; the IaC intentionally does not manage it. Its
> deployment is scripted separately in `scripts/setup-opendesk.sh`.

```bash
# MASTER_PASSWORD, the bootstrap password for all openDesk services, comes from
# Bitwarden (Step 1).

mise run opendesk
```

The script clones the openDesk deployment repository into
`.opendesk-deployment/` (gitignored; updated on re-runs), points `KUBECONFIG`
at the `kubeconfig.yaml` written by `mise run up`, sets `DOMAIN` from
`base_domain` in `root.hcl`, and runs `helmfile apply -e dev -n opendesk`.
At the end it loads the office integration in Nextcloud and runs `mise run
verify`, a read-only check of pods, certificate, user and portal sync, office
and the public pages. Re-run it any time — helmfile converges the release set, which is also how
values changes are rolled out. Overrides:
`OPENDESK_DEPLOY_REPO` (deployment repo URL) and `OPENDESK_DEPLOY_REF`
(tag/branch to deploy, default: the release pinned in the script).

**Starter profile — video chat, mail transport and virus scanning omitted.** The
script injects
[`opendesk/starter-values.yaml`](./opendesk/starter-values.yaml) via helmfile's
`--state-values-file` flag, which disables Jitsi (video conferencing),
Postfix (sending and receiving mail) and ClamAV (virus scanning)
without modifying any file inside the clone. Without ClamAV, files uploaded to
Nextcloud are not checked for malware; the profile also empties
`antivirus.icap.host` so that Nextcloud and Open-Xchange do not contact the
missing scanner. Calls in Element are off too (`service.type.matrixRTC:
ClusterIP`, `replicas.matrixRTCSfu: 0`): they would need a second, billed Load Balancer with UDP, which
Hetzner's do not support. The profile also requests a single wildcard certificate
(`certificate.wildcard: true`; openDesk's default lists every subdomain
instead). Open-Xchange stays enabled for calendar and address book. It needs
Dovecot to start at all, so Dovecot stays enabled too, but without Postfix no
mail is sent or received, including notification and password-reset emails. All
`apps.<name>.enabled` toggles and their defaults are listed in the deployment
repo's `helmfile/environments/default/opendesk_main.yaml.gotmpl` — cross-check
the keys against your checked-out version.

No other overrides are needed: openDesk's defaults for the ingress class
(`haproxy`), the storage class (cluster default, here `hcloud-volumes`) and the
certificate issuer (`letsencrypt-prod`) already match this cluster.

Manual equivalent, if you prefer doing it by hand (`IAC_REPO` is your checkout
of **this** repository — named `opendesk-deployment` for the clone to avoid
colliding with this repo's directory name):

```bash
git clone https://gitlab.opencode.de/bmi/opendesk/deployment/opendesk.git opendesk-deployment
cd opendesk-deployment

export IAC_REPO="/path/to/this-iac-repo"
# Base domain for all service subdomains (default: opendesk.internal).
export DOMAIN=od.heinle.eu.org
# Seeds ALL openDesk secrets; no default. Keep it: the same seed reproduces
# the same secrets.
export MASTER_PASSWORD="<choose-a-strong-password>"
export KUBECONFIG="${IAC_REPO}/kubeconfig.yaml"

helmfile --state-values-file "${IAC_REPO}/opendesk/starter-values.yaml" \
  apply -e dev -n opendesk
```

The portal will be reachable at **https://portal.od.heinle.eu.org** once the
Let's Encrypt wildcard certificate has been issued (usually 1–2 minutes after
cert-manager starts the DNS-01 challenge).

---

## Step 5 — Post-portal configuration

Everything below happens **after** `https://portal.od.heinle.eu.org` loads in the
browser. Nothing here requires touching the IaC.

### 5.1 Retrieve the auto-generated admin password

openDesk generates credentials on first deploy and stores them in a Kubernetes
secret:

```bash
export KUBECONFIG="/path/to/opendesk/kubeconfig.yaml"

kubectl -n opendesk get secret ums-nubus-credentials \
  -o jsonpath='{.data.administrator_password}' | base64 -d
```

Log in with username `Administrator` and that password. **Change it immediately**
after first login.

### 5.2 Verify the wildcard certificate issued

cert-manager runs the Let's Encrypt DNS-01 challenge in the background. Confirm
it completed before trusting any service:

```bash
kubectl -n cert-manager get clusterissuer letsencrypt-prod
# READY=True required

kubectl -n opendesk get certificate
# All certificates should show READY=True
```

If a certificate is stuck, inspect
`kubectl -n opendesk describe certificate <name>` for the ACME challenge status.

### 5.3 Create users

openDesk has no self-registration. The admin must create accounts manually.
Three options in order of effort:

| Method | When to use |
|---|---|
| Portal UI → Administrator → Users → Create | A handful of test accounts |
| openDesk User Importer script (UDM REST API) | Bulk import from a CSV |
| LDAP/UCS federation via Keycloak | Existing corporate directory |

For an eval, create at least one non-admin test user and confirm the end-user
login flow works.

### 5.4 Change OpenProject's default password

OpenProject ships with its own local admin account (`admin` / `admin`)
independent of the central SSO. Log in via the portal → OpenProject tile, then
go to **Avatar → Administration** and change the password before anyone else
reaches it.

### 5.5 Configure SMTP — not applicable to the starter profile

**With the starter profile (`opendesk/starter-values.yaml`) this step is
skipped**: Postfix is disabled, so there is nothing to point at a smarthost.
Password-reset emails, OpenProject notifications, and calendar invites are
simply not sent.

To add mail later: re-enable `postfix` in
`opendesk/starter-values.yaml`, and remove both the `clamavSimple` toggle and
the `antivirus` block to turn virus scanning back on (Postfix expects the ClamAV
milter by default). Then add the smarthost to the same file (keys: openDesk's
`helmfile/environments/default/smtp.yaml.gotmpl`):

```yaml
smtp:
  host: "your-smarthost.example.com"
  port: 587
  username: "user"
```

The password comes from the environment, not from the values file. Set
`SMTP_PASSWORD` by adding a secret of that name to `fnox.toml`, then reapply with
`mise run opendesk`.

### 5.6 Configure a TURN server for video calls — not applicable to the starter profile

**With the starter profile this step is skipped**: Jitsi is disabled, so there
is no video conferencing to wire up. Element text chat works without a TURN
server.

If you re-enable Jitsi later: Element (chat) and Jitsi (video) both require a
TURN/STUN server to establish peer-to-peer connections through NAT. Without
it, video calls fail for most users. This is the single most common reason
calls don't work on a fresh install. Add the TURN server to
`opendesk/starter-values.yaml` (keys: openDesk's
`helmfile/environments/default/turn.yaml.gotmpl`):

```yaml
turn:
  transport: "udp"
  server:
    host: "turn.your-domain.example.com"
    port: "3478"
```

The shared secret comes from `TURN_CREDENTIALS` in the environment
(add a secret of that name to `fnox.toml`).

You can run [coturn](https://github.com/coturn/coturn) on any small VM, or use
a hosted TURN service, then reapply with `mise run opendesk`.

### 5.7 Verify core functionality (smoke test)

```bash
kubectl -n opendesk get pods
# All pods should be Running or Completed — allow 5–10 min for init containers
# (database migrations, OpenProject seeder, etc.) to finish first
```

Then run through this checklist before declaring the environment ready:

- [ ] Admin login at `https://portal.od.heinle.eu.org`
- [ ] Test-user login — SSO flows to each tile without a second password prompt
- [ ] Nextcloud: file upload and download
- [ ] Element: send a chat message
- [ ] OpenProject: create a project and a task
- [ ] Open-Xchange: create a calendar event and an address-book contact

With the starter profile, expected gaps (not failures): webmail opens
but sends and receives nothing (no Postfix), no Jitsi tile / no video calls in Element,
and no notification or password-reset emails are delivered. If you re-enable
those components later, also verify: Jitsi meeting start (audio/video only
reliable once TURN is configured, 5.6) and password-reset email delivery
(needs SMTP, 5.5).

### 5.8 Optional / production-only steps

| Topic | What |
|---|---|
| **External IdP** | Federate Keycloak with Azure AD / Okta via OIDC or SAML. Keycloak admin console: `https://keycloak.od.heinle.eu.org/admin` (user: `kcadmin`, password in the `ums-keycloak` pod env). |
| **Matrix federation** | openDesk ships with Matrix federation off. The toggle lives in the deployment repo's environment values (see its docs for the key in your version); set it via `opendesk/starter-values.yaml` to let Element users chat across Matrix servers. |
| **Separate mail domain** | By default addresses are `user@od.heinle.eu.org`. A dedicated `mail.od.heinle.eu.org` subdomain can be configured for outbound mail identity. |
| **Monitoring** | openDesk exposes Prometheus metrics. Add a Prometheus + Grafana stack separately; nothing is wired up by default. |
| **Backups** | All state lives in hcloud-volumes PVCs. Set up snapshot schedules in the Hetzner console or deploy Velero before going beyond eval. |

---

## Teardown — complete removal with one command

```bash
mise run down
```

`mise run down` runs `terragrunt --non-interactive --working-dir live run --all
-- destroy`, tearing the units down in reverse dependency order
(platform → cluster).
A `before_hook` on the cluster unit (`scripts/cleanup-runtime-storage.sh`)
solves the classic orphaned-volume trap automatically:

**The IaC does not know about Hetzner block volumes created at runtime.** When
openDesk deploys, the Hetzner CSI driver creates a block volume in your Hetzner
project for each PersistentVolumeClaim — outside OpenTofu state. Destroying the
cluster without removing them first leaves orphaned volumes that keep incurring
hourly charges and cannot be imported into state retroactively.

The pre-destroy hook therefore, before the cluster is torn down:

1. Deletes the `opendesk` namespace and all PVCs (while the cluster is still
   alive, so the CSI driver deletes the backing volumes cleanly), and waits for
   the CSI-backed PersistentVolumes to disappear.
2. Sweeps the Hetzner API for any leftover volumes named `pvc-*` and
   detaches + deletes them — this backstop also works when the cluster is
   already broken or unreachable.

> **Assumption:** the Hetzner project is dedicated to this cluster. The sweep
> deletes every `pvc-*`-named volume in the project. Do not point this repo at
> a project shared with other workloads.

The Packer-built MicroOS snapshot is **kept** by default — it costs cents per
month and makes the next `mise run up` ~10 minutes faster. For truly complete
removal including the snapshot:

```bash
mise run down-full
```

After `mise run down-full` the Hetzner project is completely empty (after
`mise run down`, only the MicroOS snapshot remains). Locally, only the
gitignored `state/` directory is left behind.

Manual equivalent, if you prefer doing it by hand:

```bash
./scripts/with-secrets.sh ./scripts/cleanup-runtime-storage.sh   # or --with-snapshot
# platform first, then cluster:
./scripts/with-secrets.sh terragrunt --working-dir live run --all -- destroy
```

---

## Prerequisites

| Requirement | Notes |
|---|---|
| mise | Provisions the pinned toolchain (`mise install`) |
| OpenTofu ≥ 1.10.1 | Installed by mise; driven by Terragrunt (`terraform_binary = "tofu"`) |
| Terragrunt ~ 1.2 | Installed by mise; orchestrates the units + lifecycle hooks |
| Packer + jq | Installed by mise; used by the automatic snapshot build / cleanup scripts |
| Helm 3.20.0, Helmfile 1.3.2, yq 4.52.4 | Installed by mise; same versions as openDesk's release CI. openDesk requires Helm ≥ 3.17.3 and < 4 (not 3.18.0 or 3.20.1), Helmfile ≥ 1.0.0, yq ≥ 4.52.4 |
| helm-diff ≥ 3.11.0 | Helm plugin; `mise run opendesk` installs v3.15.0 if it is missing |
| Hetzner Cloud account | **Dedicated project** recommended; API token with Read & Write scope |
| Cloudflare account | Zone `heinle.eu.org` managed in Cloudflare |
| Cloudflare API token | Scope: `Zone.DNS:Edit` on `heinle.eu.org` only |
| SSH key pair | Used by the module to bootstrap k3s via cloud-init |
| openDesk Helmfile repo | Cloned automatically by `mise run opendesk` into `.opendesk-deployment/` |

### Node sizing note

The cluster uses a split control-plane / worker topology:

| Role | Default type | vCPU | RAM | Count |
|---|---|---|---|---|
| Control-plane | `cx23` | 2 | 4 GB | 1 |
| Agent (worker) | `cpx42` | 8 | 16 GB | 3 (default) |
| **Total worker capacity** | | **24** | **48 GB** | |

The openDesk evaluation minimum is 12 vCPU / 32 GB. Three `cpx42` agents
provide 24 vCPU / 48 GB — roughly 2× the minimum, with comfortable headroom for
all 35+ openDesk services. The control-plane node runs only k3s system
components and does not contribute to workload capacity.

Adjust `agent_count` or `agent_type` in [`root.hcl`](./root.hcl) if
you need more or less capacity. Hetzner's shared-x86 line for reference:
`cx23` = 2 vCPU / 4 GB, `cx33` = 4 / 8, `cx43` = 8 / 16, `cx53` = 16 / 32,
`cpx42` (AMD) = 8 / 16. `cx43` is cheaper but often sold out.
**Keep total agent RAM at 32 GB or more** — e.g. 2 × `cx43` (16 vCPU / 32 GB)
is the cheapest configuration that still meets the minimum; 3 × `cx33` (24 GB)
does NOT.

**ARM instances (CAX / Ampere) are NOT supported.** openDesk ships x86-only
container images and Python wheels. Using a CAX node will result in
crash-looping pods. Both `control_plane_type` and `agent_type` have validation
rules that reject any value starting with `cax`.

---

## Configuration reference

Common, non-secret tunables are set in [`root.hcl`](./root.hcl);
account-specific values are set in `.mise.local.toml` (see
[`.mise.local.toml.example`](./.mise.local.toml.example)), which mise injects
as environment variables automatically. Secrets come from Bitwarden through
[`fnox.toml`](./fnox.toml) (Step 1).

| Setting | Source | Default | Description |
|---|---|---|---|
| `TF_VAR_hcloud_token` | env | — | Hetzner Cloud API token (secret) |
| `TF_VAR_cloudflare_api_token` | env | — | Cloudflare token, Zone.DNS:Edit on heinle.eu.org (secret) |
| `TF_VAR_cloudflare_zone_id` | env | — | Cloudflare Zone ID for heinle.eu.org |
| `TF_VAR_letsencrypt_email` | env | — | Email for the ACME account |
| `ssh_public_key_path` | root.hcl (env override) | `~/.ssh/id_ed25519.pub` | SSH public key for node access |
| `ssh_private_key_path` | root.hcl (env override) | `~/.ssh/id_ed25519` | SSH private key for cloud-init bootstrap |
| `cluster_name` | root.hcl | `opendesk-eval` | Prefix for Hetzner resource names |
| `control_plane_type` | root.hcl | `cx23` | Control-plane server type (x86 only) |
| `agent_type` | root.hcl | `cpx42` | Worker server type (x86 only, ≥ 32 GB total agent RAM) |
| `agent_count` | root.hcl | `3` | Number of worker nodes |
| `lb_type` | root.hcl | `lb11` | Hetzner Load Balancer type for ingress |
| `location` | root.hcl | `nbg1` | Hetzner datacenter (Nuremberg) |
| `base_domain` | root.hcl | `od.heinle.eu.org` | Base domain for openDesk |
| `cloudflare_zone_name` | root.hcl | `heinle.eu.org` | Cloudflare zone root domain |
| `firewall_ssh_source` | env (optional) | `["0.0.0.0/0","::/0"]` | CIDRs allowed to reach SSH (22). Restrict to your IP. |
| `firewall_kube_api_source` | env (optional) | `["0.0.0.0/0","::/0"]` | CIDRs allowed to reach the Kubernetes API (6443). |
| `enable_automatic_upgrades` | env (optional) | `false` | Automatic k3s/OS upgrades + kured reboots. Off for eval. |

---

## Hardening the eval cluster

The defaults keep the workflow friction-free, but two knobs are worth setting
for anything beyond a throwaway smoke test:

**Restrict SSH and the Kubernetes API.** By default the kube-hetzner module
opens ports 22 and 6443 to the whole Internet. Lock them to your operator IP by
adding to `.mise.local.toml`:

```toml
TF_VAR_firewall_ssh_source      = '["203.0.113.7/32"]'
TF_VAR_firewall_kube_api_source = '["203.0.113.7/32"]'
```

> The kube-API list must include **every** host that runs `terragrunt` against
> the platform unit (its kubernetes/helm/kubectl providers connect to 6443). If
> your IP is dynamic, or you apply from CI, either widen the CIDR or leave 6443
> open.

**Automatic upgrades** are off by default (`enable_automatic_upgrades = false`)
so a node never reboots mid-demo on a short-lived eval. For a cluster that
lives for weeks and should self-patch, set `TF_VAR_enable_automatic_upgrades =
"true"`.

---

## Continuous integration

[`.github/workflows/validate.yml`](./.github/workflows/validate.yml) runs on
every push and pull request. It installs the pinned toolchain with mise and
checks:

- `tofu fmt` and `terragrunt hcl fmt` formatting;
- `terragrunt run --all validate` across both units.

Validation is fully offline: the platform unit validates against the mock
cluster outputs in [`live/platform/terragrunt.hcl`](./live/platform/terragrunt.hcl),
so CI never touches a real Hetzner or Cloudflare account and needs no secrets.

---

## Provider lock files

Each unit commits a `.terraform.lock.hcl` (`live/cluster/` and `live/platform/`)
so provider versions **and checksums** are pinned reproducibly — every
contributor and CI run resolves byte-identical providers, matching the
mise-pinned tool philosophy. Terragrunt copies the lock file generated in its
cache back into the unit directory automatically.

Regenerate them after changing a provider constraint (from a machine with
network access to the provider registry — CI or your workstation):

```bash
# Records hashes for every platform a contributor or CI runner might use, so
# `tofu init` never needs to reach the registry to re-verify on another OS/arch.
for unit in cluster platform; do
  ( cd "live/$unit" && terragrunt run -- providers lock \
      -platform=linux_amd64 -platform=linux_arm64 \
      -platform=darwin_amd64 -platform=darwin_arm64 )
done

git add live/cluster/.terraform.lock.hcl live/platform/.terraform.lock.hcl
git commit -m "Update provider lock files"
```

> Generate these **after** the provider version constraints are final (e.g.
> after a provider major-version bump merges), so the recorded checksums match
> what everyone will install.

---

## Architecture decisions

### Why OpenTofu and not Terraform?

OpenTofu is the open-source, community-governed fork of Terraform under the
Linux Foundation, MPL-licensed without the BUSL restrictions. The configuration
is otherwise compatible; Terragrunt is told to invoke the `tofu` binary via
`terraform_binary = "tofu"` in [`root.hcl`](./root.hcl).

### Why Terragrunt (and only here)?

Terragrunt is used for exactly one reason: to split the stack into a `cluster`
unit and a `platform` unit and order them via a `dependency` block, so the
Kubernetes/Helm providers always see a live API. It also keeps the state
backend and common inputs DRY across units. It is **not** used to wrap a single
monolithic module — that would add indirection without benefit.

### Why mise for tooling?

Pinning the whole toolchain — OpenTofu, Terragrunt, Packer, kubectl, helm,
helmfile, yq and jq — in `.mise.toml` gives every contributor and CI runner
byte-identical tool versions with a single `mise install`, instead of "works on
my machine" version drift. The same file also defines the `up` / `down` /
`down-full` lifecycle tasks (`mise run …`).

### Why haproxy-ingress with Deployment + Hetzner Load Balancer?

openDesk's own documentation recommends haproxy-ingress. A Deployment (2
replicas) with `service.type=LoadBalancer` is used instead of a DaemonSet with
`hostNetwork: true`. The Hetzner cloud controller manager (CCM) wires the
Service to a pre-provisioned `hcloud_load_balancer` (in the cluster module) and
manages LB targets and port forwarding automatically.

Benefits over the single-node DaemonSet approach:
- **Stable IP**: the LB IP exists before any node; DNS never needs updating if
  nodes are replaced.
- **No node firewall changes**: the LB routes via the cluster's private network
  (`use-private-ip: "true"`); ports 80/443 do not need to be open on
  individual nodes.
- **High availability**: two haproxy replicas (the scheduler normally spreads
  them across workers, though no hard anti-affinity is enforced); LB
  health-checks remove unhealthy targets automatically.

The `lb11` type costs ~€6/month — a reasonable trade-off for the stability
benefits on a multi-node eval cluster.

### Why `hcloud-volumes` only (no `local-path`)?

openDesk's OpenProject component runs an init container ("seeder") that writes
to a PVC with sticky-bit ownership semantics. `local-path` uses a simple
`hostPath` bind-mount that doesn't honour cross-UID sticky-bit ownership; the
seeder job crashes with "permission denied". `hcloud-volumes` (ext4 block
devices) correctly handle this.

### Why DNS-01 and not HTTP-01?

Let's Encrypt only issues wildcard certificates (`*.od.heinle.eu.org`) via DNS-01.
HTTP-01 is limited to exact hostnames.

### Why is `proxied = false` on Cloudflare records?

Two reasons: (1) DNS-01 ACME challenge TXT record lookups must resolve
directly — Cloudflare's proxy intercepts and can mask TXT records. (2)
WebSocket connections used by Collabora Online, Nextcloud Talk, and Element
are broken by Cloudflare's free-tier 100-second proxy timeout.
