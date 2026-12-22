# CLAUDE.md

Guidance for running commands in this repo.

## Commits

One commit per fixed issue or implemented feature. Never mix two unrelated changes in one commit (e.g. a bug fix and a config/domain change belong in separate commits, on separate branches/PRs when they are independent).

## Running Terragrunt / OpenTofu

Steps required to successfully run `terragrunt` commands here (each was a real failure mode — do them in order):

### 1. Load credentials into the shell

Secrets (`HCLOUD_TOKEN`, `TF_VAR_hcloud_token`, `TF_VAR_cloudflare_api_token`, `MASTER_PASSWORD`) live in Bitwarden; `fnox.toml` holds only the item names. Never print, log or ask for a resolved value. Run every command that needs them through `./scripts/with-secrets.sh <command>`. It asks for the Bitwarden master password in a terminal unless `BW_SESSION` is set; the lifecycle mise tasks already use it.

Non-secret account values (`TF_VAR_cloudflare_zone_id`, `TF_VAR_letsencrypt_email`, `TF_VAR_ssh_*_key_path`) live in `.mise.local.toml` and are **not** reliably injected by `mise exec`. Load them explicitly first:

```bash
eval "$(mise env -s bash)"
./scripts/with-secrets.sh terragrunt --working-dir live/cluster run -- plan
```

Without this, plan/apply/lock fail (missing token, or `file()` cannot read the SSH keys).

### 2. Use the Terragrunt 1.x CLI syntax

The repo is on Terragrunt **1.x** (pinned in `.mise.toml`). The old `run-all` / `--terragrunt-*` forms are gone:

- Any OpenTofu command goes through `run`: `terragrunt run -- plan`, `terragrunt run -- providers lock`, `terragrunt run -- show -json plan.out`.
- All units at once: `terragrunt --non-interactive --working-dir live run --all -- <cmd>`.
- Format: `terragrunt hcl fmt --check --diff`.
- Root config is `root.hcl` (units include it via `find_in_parent_folders("root.hcl")`), **not** `terragrunt.hcl`.

`terragrunt run -- <cmd>` printing `OpenTofu has no command named "run"` means the shell resolved an **old** terragrunt (0.67). Cause: a feature branch cut from an older `main` pins the old version via its `.mise.toml`. Fix: work from current `main`'s toolchain (`mise install`), or integrate the change onto current `main` before running.

### 3. `providers lock` on the platform unit

`live/platform` has a `dependency "cluster"` block. Running `terragrunt run -- providers lock` there fails with `no variable named "dependency"` unless `providers` is in the unit's `mock_outputs_allowed_terraform_commands` (it is — keep it). Lock generation only needs the provider list, so the mock outputs are safe.

Generate/refresh lock files (multi-platform), after any provider/module version change:

```bash
for unit in cluster platform; do
  ( cd "live/$unit" && terragrunt run -- providers lock \
      -platform=linux_amd64 -platform=linux_arm64 \
      -platform=darwin_amd64 -platform=darwin_arm64 )
done
```

### 4. Planning the cluster unit needs a MicroOS snapshot

`live/cluster` (kube-hetzner) resolves a MicroOS x86 snapshot at plan time (Hetzner image with label `microos-snapshot=yes`). If none exists the plan fails. Build it first:

```bash
./scripts/ensure-microos-snapshot.sh   # builds via Packer only if missing (~10 min)
```

On `apply` this runs automatically (Terragrunt `before_hook`); for a standalone `plan` run it by hand.

> kube-hetzner v3 defaults a *fresh* nodepool's OS to `leapmicro`. This repo pins `os = "microos"` on both nodepools (`modules/cluster/main.tf`) to match the Packer-built MicroOS snapshot. Do not remove it.

### 5. After a module/provider version bump

Re-init before validate/plan so the new versions are fetched:

```bash
( cd live/cluster && terragrunt init -upgrade -input=false && terragrunt validate )
```

### One-command lifecycle

Normal use goes through the mise tasks, which wrap the above:

- `mise run preflight` — read-only check of credentials, SSH key and server availability; also the first step of `up`.
- `mise run up` — build everything (snapshot auto-build → cluster → platform).
- `mise run opendesk` — deploy openDesk (pinned release + `opendesk/starter-values.yaml`), then verify it.
- `mise run verify` — read-only check that openDesk works; run it after every change to the deployment.
- `mise run down` — remove everything (PVCs + CSI volumes → platform → cluster).
- `mise run down-full` — also delete the MicroOS snapshot.

## GitHub / gh

The `gh` personal access token in this environment can **push** but cannot merge, edit, comment on, or close PRs (`Resource not accessible by personal access token`). To land a PR, merge its branch locally and push `main`:

```bash
git checkout main && git pull
git merge --no-ff origin/<branch> -m "Merge pull request #N: <title>"
git push origin main
```

The PR may still show OPEN afterwards (close it via the web UI).
