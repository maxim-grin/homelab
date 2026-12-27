# Rebuilding from bare metal

The repository alone is not enough. Terraform and
Ansible recreate the machines and their configuration, but the Proxmox host
underneath them — repositories, users, the API token, resource pools and
the VM template every machine clones — is set up by `scripts/pve-bootstrap.sh`,
not Terraform, and the template blocks every `terraform apply` until it
exists.

**Before you replace the disk,** run the
[off-box checklist](runbooks/backups-and-recovery.md#before-an-ssd-swap).
It takes fresh dumps of prod's jobboard and directive-copilot databases,
for copies off the machine, and checks that the workstation-only files and
the vault passwords are in place. It does not copy the shortener's links,
which cannot be regenerated.

**What has been exercised, and what has not.** On 2026-09-27 an
unintended apply (#47) rebuilt all three dev VMs from the blank template;
the cluster was recreated by the playbooks in "Rebuild order" and the
jobboard database restored from its old volume on `nfs-01` — see
"Rebuilding dev only". A full run from a fresh Proxmox install on a new
disk has not been done; the bootstrap script has stub tests and has not
been run end to end on a fresh host, so that run is the final test.

## What git does not contain

### 1. Proxmox host preparation

None of this is in Terraform; it all precedes the first apply. Run
`scripts/pve-bootstrap.sh` on the new host, as root. It is standalone, so
fetch just that file, read it, and run it with `--dry-run` first, which
prints every command that would change something and changes nothing:

```bash
wget https://raw.githubusercontent.com/maxim-grin/homelab/main/scripts/pve-bootstrap.sh
less pve-bootstrap.sh
bash pve-bootstrap.sh --dry-run
bash pve-bootstrap.sh
```

Name steps to run only those, for example
`bash pve-bootstrap.sh pools talos-template`. The steps are `repos`,
`users`, `pools`, `glance`, `pve-exporter`, `lxc-template`, `ubuntu-template`
and `talos-template`, run in that order by default. The script warns if the node is not named
`pve` (every tfvars file assumes it).

What to expect from a run:

- It prompts for the admin username (or reads `ADMIN_USER`) and, if that
  Linux user does not exist yet, for its password twice. The password is
  never echoed, stored or logged; it goes straight to `chpasswd`.
- It prints the API token secret **once**, when it creates the token.
  Proxmox cannot show it again, so copy it into `pm_api_token_secret`
  immediately. If the token already exists the script says so and leaves
  it; to rotate it, `pveum user token remove terraform@pve terraform` and
  re-run the `users` step.
- It ends by listing the tfvars values it knows: `pm_api_token_id`,
  `debian_lxc_template` and `clone_template_ubuntu`.
- Every step checks what exists first, so it is safe to re-run: on a
  configured host each step reports what it skipped. The one exception is
  the `TerraformProv` role, whose privileges are set again on every run and
  reported as changed. It never destroys a template.

What the steps do, and why:

**Repositories (`repos`).** The enterprise repos (Proxmox and Ceph) fail
without a subscription, so the script sets `Enabled: false` in every
`.sources` file that points at `enterprise.proxmox.com` and adds the
no-subscription one (Proxmox 9 uses deb822 `.sources` files, suite
`trixie`), then runs `apt update`. A failing `apt update` only prints a
warning; the run continues.

**Admin user (`users`)**, for SSH and the web UI: a Linux user in the
`sudo` group, the matching `<user>@pam` Proxmox user, and the
`Administrator` role on `/`.

**Terraform user, role and token (`users`).** A dedicated user with a narrow
role rather than a root token. `terraform@pve` is created with no password,
since only its token is used, and gets the `TerraformProv` role on `/`. The
token is `terraform@pve!terraform`; that id goes into `pm_api_token_id`.
The script creates it with `--privsep 0`, because a privilege-separated
token carries none of the user's permissions and every call would be
refused.

**Resource pools (`pools`)**, which Terraform expects and does not create:
`VM`, `Ubuntu-K8s`, `LXC` and `Talos-K8s`, each with an ACL that lets the
Terraform user place VMs into it. The role carries no `Pool.*` privileges;
granting it on each pool path is what makes pool assignment work.

The `LXC` pool holds the five LAN service containers in
`environments/shared`, and they are created from the Debian 13 LXC template
the `lxc-template` step downloads (`pveam update`, then the newest
`debian-13-standard` template); without the pool's ACL, their placement
fails. `Talos-K8s` is for prod, see section 2b.

### 2. The cloud-init VM template — a hard blocker

`dev.tfvars` sets `clone_template_ubuntu = "ubuntu-cid-tp"`, and every VM in
`terraform/environments/dev/main.tf` is `full_clone = true` from it. On a
fresh host `terraform apply` fails immediately with a template-not-found
error, so the `ubuntu-template` step of `scripts/pve-bootstrap.sh` builds
it.

The step builds the template for Ubuntu 24.04 (noble) as vmid 5000, named
`ubuntu-cid-tp`: it downloads the cloud image into
`/var/lib/vz/template/cache`, checks it against Ubuntu's `SHA256SUMS`,
installs `qemu-guest-agent` into the image with `virt-customize`, imports
the disk to `local-lvm` and converts the VM to a template. Cloud images go
in the cache directory; `/var/lib/vz/dump` is for backups and
`/var/lib/vz/images` for live VM disks. An existing template is skipped. If
vmid 5000 exists but is not a template, the step stops rather than touch it.

**Both open questions were answered on 2026-09-09.** Recorded here so a
rebuild does not re-derive them.

**Cloud-init bus — benign, no change needed.** The template attaches its
drive at `ide2`, while `terraform/modules/ubuntu-vm/main.tf:64` declares
`ide3`. On a Terraform-created VM the result is a single drive on the bus
the module declares:

```
$ qm config 100 | grep -E '^(ide|scsi|agent|boot)'
agent: 1
boot: order=scsi0
ide3: local-lvm:vm-100-cloudinit,media=cdrom
scsi0: local-lvm:vm-100-disk-0,cache=none,discard=on,iothread=1,size=20G,ssd=1
scsihw: virtio-scsi-single
```

No `ide2` survives the clone. The two settings never conflict in practice,
so the template can keep using `ide2`.

**QEMU guest agent — was absent; fixed in the template on 2026-09-09.**
Rebuilding `ubuntu-cid-tp` from a `virt-customize`d image worked: a VM
cloned from it afterwards answers `qm agent <vmid> ping`. New clones
inherit the agent. **The VMs created before that rebuild still do not have
it** — see the ad-hoc Ansible command below. The original diagnosis follows,
because it explains what to look for if this recurs.

**QEMU guest agent — absent, and worth fixing.** The config above sets
`agent: 1`, but the guest never runs one:

```
$ qm agent 100 ping
QEMU guest agent is not running
```

Ubuntu cloud images do not ship `qemu-guest-agent`, and neither the
template build nor any Ansible role installs it. Proxmox is therefore told
to expect an agent that never answers. What that costs:

- `qm shutdown` falls back to ACPI instead of asking the guest to shut down
  cleanly, so a busy VM can be cut off mid-write.
- Proxmox cannot report guest IPs or filesystem usage — the VM's Summary
  page shows no addresses.
- Backups cannot `fs-freeze`, so snapshots are crash-consistent rather than
  clean.
- `ubuntu-vm` sets `agent_timeout = 300`. Applies have not visibly stalled,
  but the provider has a five-minute budget to wait on something that will
  never reply.

The script installs the agent in the image, so a template built from it
inherits the agent.

**Rebuilding an existing template.** Editing the image changes nothing on
an existing host: `qm importdisk` copied the disk when the template was
built, so the template holds its own copy and a later edit to the `.img`
never reaches it. The script skips a template that exists, so to rebuild
it, destroy it and re-run the step:

```bash
qm destroy 5000     # safe: every VM clones with full_clone = true and
                    # holds an independent copy, and ubuntu_vm_1 sets
                    # clone_template = null so it never clones at all
bash pve-bootstrap.sh ubuntu-template
```

The script has no in-place option; customising the template's disk where it
sits is possible by hand but not worth the care it needs.

For the VMs that already exist, install the agent in place — they are all
reachable over SSH:

```bash
ansible all -i inventories/dev/hosts.yaml -e @secret.yaml --ask-vault-pass \
  -b -m apt -a "name=qemu-guest-agent state=present update_cache=true"
```

The alternative is setting `qemu_agent = 0` on the modules and accepting no
guest-reported IP. That is worse: the modules already take their addresses
from the static `ipconfig0`, so the agent costs nothing and buys clean
shutdowns and working backups.

`scsihw` differs too — `virtio-scsi-pci` here versus `virtio-scsi-single` in
the module — but that one is harmless: the module sets it explicitly on
every clone, so the template's value is overridden.

The two-step `qm importdisk` + `qm set --scsi0` form is what the script
uses, because it is known to work. Newer Proxmox can replace the pair with
a single `qm set <vmid> --scsi0 local-lvm:0,import-from=<path>`.

### 2b. The Talos pool and template

Only the prod cluster needs these. Neither is created by Terraform. The
`pools` step creates `Talos-K8s` and grants `terraform@pve` `TerraformProv`
on it; the role carries no `Pool.*` privileges, so without the per-pool ACL
placement fails.

**Template.** The `talos-template` step builds `talos-tp` as vmid 5001: the
Image Factory `nocloud` disk image with the `qemu-guest-agent` extension,
downloaded into `/var/lib/vz/template/iso`, decompressed, imported into a
VM on `local-lvm` and converted to a template. Talos has no SSH and no
package manager, so the guest agent comes from the image, not from a
playbook. Image Factory publishes no checksum for the image (the schematic
id is content-addressed), so the script says so and verifies nothing. As
with the Ubuntu template, an existing template is skipped, and a vmid 5001
that is not a template stops the step.

The version and schematic are constants at the top of the script,
`TALOS_VERSION` and `TALOS_SCHEMATIC` (today `v1.14.2` and
`ce4c980550dd2ab1b17bbf2b08801c7eb59418eafe8f279833297925d67c7515`; the
schematic is the one for `siderolabs/qemu-guest-agent`). They must match
`talos_version` and `talos_schematic_id` in
`terraform/environments/prod/variables.tf`; `scripts/check-talos-pins.sh`
compares them and CI fails if they differ.

**Changing the Talos version.** The template holds a copy of the image, so
a new version means a new template. Destroy the old one, change
`TALOS_VERSION` (and `TALOS_SCHEMATIC`, if the extension list changed) in
the script and the defaults in `variables.tf` together, then re-run the
step:

```bash
qm destroy 5001
bash pve-bootstrap.sh talos-template
```

`terraform@pve` can already clone it because the `TerraformProv` role is
granted on `/` (section 1), so no per-template ACL is needed. Confirm with
`qm config 5001`: `agent: enabled=1`, `scsi0` on `local-lvm`, `ide2` a
cloudinit drive, and no `ipconfig0` on the template itself.

### 3. Proxmox host assumptions Terraform makes

Beyond the users, pools and template above, Terraform assumes these exist
and creates none of them:

| Assumption     | Value       | Used by                                        |
| -------------- | ----------- | ---------------------------------------------- |
| Node name      | `pve`       | `pm_target_node` in `dev.tfvars`               |
| Storage        | `local-lvm` | every `disk_storage`, and the cloud-init drive |
| Network bridge | `vmbr0`     | every `network_bridge`                         |

A pool or storage that does not exist is a hard failure, not a warning. The
API token cannot be exported, so a rebuilt host always needs a fresh one
written into `dev.tfvars`.

### 4. Files that live only on the workstation

None of these are in git, by design. They survive an SSD replacement because
they are on the operator's workstation, not the server — but they do not
survive losing the workstation, and they are what the rebuild needs.

| File                                         | Contains                                                             | If lost                                                                                                                  |
| -------------------------------------------- | -------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| `terraform/environments/dev/dev.tfvars`        | Proxmox API token, cloud-init password, SSH key paths, every VM's IP | Recreate from the committed `dev.tfvars.example`, then fill in the secrets                                               |
| `terraform/environments/shared/shared.tfvars`  | Proxmox API token, cloud-init password, `nfs-01`'s IP                | Recreate from `shared.tfvars.example`; every value is also in `dev.tfvars`                                               |
| `~/.ssh/homelab_dev`                         | The key every VM trusts                                              | No SSH to any VM. Cloud-init injects the _public_ half at create time, so a new key means recreating every VM            |
| `terraform/environments/dev/terraform.tfstate` | Local backend, 67 KB                                                 | See below                                                                                                                |
| `terraform/environments/shared/terraform.tfstate` | Local backend for `nfs-01`                                        | See below                                                                                                                |
| `terraform/environments/prod/prod.tfvars`      | Proxmox API token and the Talos node map                             | Recreate from the committed `prod.tfvars.example`, then fill in the token                                                |
| `terraform/environments/prod/terraform.tfstate` | Local backend; holds the Talos cluster's PKI and the kubeconfig     | The cluster cannot be managed or reached any more: rebuild it                                                            |
| The ansible-vault password                   | Unlocks `ansible/secret.yaml`                                        | `secret.yaml` is unrecoverable. It holds `host_ips`, `proxmox_vm_ids`, `nfs_server_ip`, `user_name`, `vault_kv` and the SSH key path |
| The Vault unseal key                         | Unseals `vault-02` after every reboot                                | No unseal, ever. Vault stays sealed, AVP renders nothing, every app reading a `<path:...>` degrades. A rebuilt Vault is initialised fresh and gets a new key |
| The Vault root token                         | Auth for `vault kv`, seeding, and configuring auth methods           | Nothing already stored in Vault is lost, but re-seeding or reconfiguring k8s auth needs a new root token from a fresh `vault operator init`. A rebuild does exactly that, so the old token is not needed afterwards |
| `~/.homelab-ca/`                             | The CA that signs Vault's TLS certificate                            | Regenerable: delete, re-run the vault role, refresh the `vault-ca` ConfigMap. No data is lost.                                              |

`secret.yaml` itself **is** committed, encrypted — that part is safe. The
password is not, and should not be. Keep it in a password manager.

### 5. Terraform state after a disk replacement

Each state file lists VMs that no longer exist. Terraform will try to
reconcile against a machine that is gone and produce confusing errors.

After the SSD is replaced, discard it rather than fighting it:

```bash
for env in shared dev prod; do
  cd terraform/environments/$env
  rm terraform.tfstate terraform.tfstate.backup
  terraform init
  terraform apply -var-file=$env.tfvars    # creates everything fresh
  cd -
done
```

`prod` needs the pool and the `talos-tp` template from section 2b first, and
its `prod.tfvars` and `backend.tf` from the workstation.

This is safe _because_ nothing in Proxmox survives the disk swap. Never do it
against a live environment.

## What is destroyed and not backed up

Apart from Vault and the PKI/etcd, everything in the first table lived on
the 20 GB NFS export, which lives on the SSD; Vault's data lives on
`vault-02`'s own data disk, also on the SSD. Nothing here is backed up off
the machine by itself.

**As of 2026-09-08 every row of the first table was empty.** Prod has
volumes of its own now (second table), and replacing the disk loses what is
on them unless it is copied off first.

| Data                   | Where                      | State on 2026-09-08 | Reproducible once populated?              |
| ---------------------- | -------------------------- | ------------------- | ----------------------------------------- |
| Grafana dashboards     | `grafana-storage`, 10Gi    | none built          | No — hand-built dashboards are lost       |
| Prometheus metrics     | `prometheus-storage`, 20Gi | empty               | No, and not worth keeping                 |
| Kubernetes PKI, etcd   | control-plane VM           | n/a                 | Regenerated by `kubeadm`                  |
| Vault data             | Raft at `/var/lib/vault/raft`, `vault-02`'s data disk | seeded once above | **Not needed after a lost disk**: step 7 initialises a fresh Vault and step 12 re-seeds it from `secret.yaml`, then step 11 re-writes `kv-prod/argocd/clusters/dev`. Daily raft snapshots land in `/srv/nfs/backups` on `nfs-01`, 14 kept — same SSD, so they cover a bad upgrade or a deleted secret, not a lost disk. That path: "Restoring Vault from a snapshot" below |

Prod data, all on `nfs-01`'s prod share
([Check the off-box set](runbooks/backups-and-recovery.md#check-the-off-box-set)):

| Data | Volume | Reproducible? |
| ---- | ------ | ------------- |
| jobboard database | `data-postgres-0` in `jobboard`, 5Gi | No |
| shortener links | `shortener-data`, 1Gi | No, and no dump or off-box copy is documented ([ADR 0033](decisions/0033-shortener-sqlite-on-nfs.md)) |
| directive-copilot database | `data-postgres-0` in `directive-copilot`, 10Gi | Today yes: [ingest](runbooks/checks.md#ingest-the-directives) recreates its documents and chunks from the PDFs in the app's image. Data that cannot be rebuilt arrives with later app features |
| directive-copilot dumps | `postgres-backup`, 5Gi; nightly, newest 14 | Copies of that database on the same disk: not protection against losing the disk ([ADR 0035](decisions/0035-directive-copilot-data-on-nfs.md)) |
| directive-copilot embedding model | `ollama-models`, 2Gi | Yes: Ollama pulls it again when the volume is empty |
| Grafana database | Grafana's volume in `monitoring`, 5Gi | Dashboards committed under `argocd/apps/grafana-dashboards` come back from git; anything made only in the UI does not |
| Prometheus metrics | Prometheus's volume in `monitoring`, 20Gi | No, and not worth keeping |

A backup CronJob writing to an NFS share does **not** survive the disk: the
shares are on it. Any backup worth having has to leave the machine.

## Disk capacity, measured 2026-09-09

`local-lvm` is an LVM thin pool, so `qm` prints an overcommit warning on
every volume it creates. The numbers behind it, from
`lvs -o lv_name,lv_size,data_percent,metadata_percent pve`:

| | |
| --- | --- |
| Pool `pve/data` | 141.23 GiB, **21.4% used** (~30 GiB), metadata 1.8% |
| Declared volume sizes | 143.5 GiB — overcommitted by 2.3 GiB, i.e. 1.6% |
| Free in the volume group | 16 GiB |

The warning is technically accurate and practically irrelevant at this
ratio: if every volume filled to its declared size at once the pool would
be 2.3 GiB short, not tens of gigabytes. Enabling the protection it
suggests is still cheap — set
`activation/thin_pool_autoextend_threshold = 80` and
`thin_pool_autoextend_percent = 20` in `/etc/lvm/lvm.conf` — but it can
only grow into the VG's 16 GiB, so it buys one small extension rather
than safety.

Three later changes moved those numbers, all deliberate overcommit:
`nfs-01` gained two 50 GiB data disks on 2026-09-23 (one per share, see
`terraform/environments/shared`), the three k8s nodes went from the
module's 10 GiB default to 30 GiB the same day — on 10 GiB disks
`/var/lib/containerd` alone reached 3.8 GiB and kubelet evicted pods —
and `nfs-01` gained a third, 10 GiB `scsi3` disk for a `backups` share
exported to `vault-02` for Vault's raft snapshots — a daily timer on `vault-02`
keeps 14 snapshots there.
Measured after the first two, `pvesm status` reported `local-lvm` 30.2%
used with 98 GiB available. The pool itself is still 141 GiB; declared
sizes now far exceed it and keep drifting further above it with each
addition, so watch actual use rather than the declared total, and act at
about 80%.

**Disk sizes only go up.** `disk_size` in a module can be raised; it cannot
be lowered. Proxmox has no shrink operation — `qm resize` grows only — and
the provider's attempt to detach and re-add the disk fails outright:

```
scsi0:hotplug problem - can't unplug bootdisk 'scsi0'
```

Worse, that failed apply still wrote the smaller value into
`terraform.tfstate`, so Terraform believed `claude-code` had a 20 GiB disk
while Proxmox kept the 60 GiB one, and a subsequent `plan` showed no
difference. If it happens, restore the real value in the module and run
`terraform apply -refresh-only -var-file=dev.tfvars`, which resyncs state
from the API without touching infrastructure.

Growing works, but needs a second step inside the guest — the virtual disk
gets bigger and the filesystem does not follow on its own:

```bash
# after raising disk_size and applying
growpart /dev/sda 1
resize2fs /dev/sda1
```

Genuinely reducing a VM's disk means recreating it:
`terraform apply -replace='module.<name>.proxmox_vm_qemu.ubuntu_vm'`, then
re-running that host's playbook. Weigh that against what the space is worth:
the pool is 21% used, so a 60 GiB allocation using 4.9 costs nothing but an
inflated warning.

**The pressure is per-VM, not pool-wide.** The Kubernetes nodes have 30
GiB roots (raised from 10 after evictions) and are the tightest. Container
image churn is what fills them, and a full
node root does not fail politely — kubelet begins evicting pods and
garbage-collecting images. Watch the two dev nodes long before worrying about
the pool.

Two allocations are simply wasteful and inflate the warning for nothing:
`claude-code` was given 60 GiB and uses 4.9, and `ubuntu` (vmid 100) holds
20 GiB at 0.0% because it has never booted.

## Rebuild order

Each step depends on the one above it. Every `ansible-playbook` command
runs from `ansible/`, and every one needs `-e @secret.yaml
--ask-vault-pass`: host addresses, the SSH user and the key path all come
from `secret.yaml`.

1. **Install Proxmox VE** on the new SSD. Node name must be `pve` or
   `dev.tfvars` needs updating.
2. **Prepare the host** — section 1: run `scripts/pve-bootstrap.sh`. It
   swaps the enterprise repo for no-subscription, adds the admin user,
   creates `terraform@pve` with the `TerraformProv` role and an API token,
   creates the `VM`, `Ubuntu-K8s`, `LXC` and `Talos-K8s` pools with their
   ACLs, creates the read-only `glance@pve` API token for Glance (the
   `glance` step), creates the read-only `pve-exporter@pve` token (the
   `pve-exporter` step: prod's Prometheus scrapes Proxmox through
   pve-exporter for the thin-pool `data%` (the alert, `ProxmoxThinPoolNearlyFull`,
   reads it; step 19.5); its secret goes into the
   `kv-prod` seed `monitoring/pve-exporter` in `secret.yaml`), and downloads the Debian 13 LXC template. Put the
   Terraform token in `dev.tfvars`, the template name the script prints in
   `shared.tfvars` as `debian_lxc_template`, and Glance's token id and
   secret in `secret.yaml` (step 15).
3. **Build the cloud-init template** — section 2. The same script builds it
   (the `ubuntu-template` step, part of a full run) under the name
   `clone_template_ubuntu` expects.
4. **`terraform apply`, `shared` first, then `dev`** —
   `terraform/environments/shared` with `-var-file=shared.tfvars` creates
   `nfs-01` (vmid 103) with its OS disk and the `nfs-dev`, `nfs-prod` and
   `nfs-backups` data disks, `vault-02` (vmid 105) with its data disk, and
   the five LAN service containers (vmids 140–144);
   `terraform/environments/dev` with `-var-file=dev.tfvars` creates
   `claude-code`. The dev cluster is destroyed
   ([ADR 0034](decisions/0034-dev-destroyed-prod-grown.md)): skip its parts,
   which are the second command of step 5, step 6, step 11 and the CoreDNS
   pin in step 12.
5. **Storage** — the first formats and mounts all three data disks on
   `nfs-01` and exports `nfs-dev` to the dev nodes; the second (default
   dev inventory) prepares the clients. Storage first, because everything
   else claims PVCs from it. `nfs-prod` is exported only to the prod
   workers, so `host_ips` in `secret.yaml` needs `talos-w1`
   (`$PROD_W1_IP`) and `talos-w2` (`$PROD_W2_IP`) before this play runs.
   Prod nodes do not exist yet on a first pass: re-run the play with
   `-i inventories/shared` once they do. Check with `showmount -e` on
   `nfs-01`: the prod path lists exactly those two addresses, the dev
   path is unchanged.

   ```bash
   ansible-playbook -i inventories/shared playbooks/nfs_server.yaml -e @secret.yaml --ask-vault-pass
   ansible-playbook playbooks/nfs_setup.yaml -e @secret.yaml --ask-vault-pass
   ```

6. **kubeadm cluster** — OS preparation, control plane and worker join, in
   one run:

   ```bash
   ansible-playbook playbooks/site.yaml -e @secret.yaml --ask-vault-pass
   ```

   The workers join with a command the control-plane play creates with
   `set_fact`, which exists only for the length of one `ansible-playbook`
   run. `join_workers.yaml` on its own therefore always fails; to re-run
   the join, pass both playbooks to one invocation:
   `ansible-playbook playbooks/cluster_init.yaml playbooks/join_workers.yaml
   -e @secret.yaml --ask-vault-pass`.
7. **Build `vault-02`** — install the collections it needs, then install
   Vault on the VM:

   ```bash
   ansible-galaxy collection install -r requirements.yml
   ansible-playbook -i inventories/shared playbooks/vault.yaml -e @secret.yaml --ask-vault-pass
   ```

   Then, by hand on `vault-02` (Ansible never sees the unseal key or root
   token, and should not):

   ```bash
   # the role put the CA in the host's trust store, so HTTPS just works
   export VAULT_ADDR=https://${VAULT_IP:?}:8200
   vault operator init -key-shares=1 -key-threshold=1
   ```

   Record the unseal key and the root token in the password manager now —
   there is no recovery from losing the unseal key, ever. Then, still on
   `vault-02`:

   ```bash
   export VAULT_ADDR=https://${VAULT_IP:?}:8200
   vault operator unseal
   ```

   Configuring and seeding `vault-02` is the "Configure and seed
   `vault-02`" step below.
8. **No ArgoCD on dev.** Dev is a spoke of the prod hub: its apps come
   from the prod hub's `apps` ApplicationSet, not from an ArgoCD of its
   own. Nothing to install here; the hub is built in step 17 and dev is
   registered with it in step 11.
9. **Removed.** The `cluster_secrets` playbook created a `grafana-admin`
   Secret that nothing on dev reads: dev runs no Grafana, and its
   monitoring namespace belongs to the hub's apps. Nothing to run here.
10. **No AppProject on dev.** The `homelab` AppProject lives on the prod
    hub, where `kubectl apply -f argocd/base/projects.yaml` is step 17's
    bootstrap (the same command is also the only recovery if it is ever
    deleted). Dev has no ArgoCD and no AppProject CRD, so nothing to apply
    here. (Numbering kept so other steps' references hold.)
11. **Hand dev to the hub** — skip for now and return after step 17
    (the hub does not exist before it; steps 12-16 run first, as listed).
    The hub has ArgoCD by then, so register dev with it and let the `apps` ApplicationSet generate
    `dev-ingress-nginx`, `dev-nfs-provisioner`, `dev-cert-manager`,
    `dev-cert-manager-issuers` and `dev-jobboard`. The commands are the
    runbook entry "Register dev with the prod hub"
    ([runbook](runbooks/playbooks-and-terraform.md#register-dev-with-the-prod-hub)),
    including its hard refresh of `clusters-dev`. The set also generates
    `dev-monitoring-secrets` and `dev-kube-prometheus-stack`: a Prometheus
    in agent mode that remote-writes to the hub, with the credential from
    `kv-dev/monitoring/remote-write`. Sync `dev-monitoring-secrets` first
    (it owns the `monitoring` namespace), and pin
    `prometheus.mgryn.cc` in CoreDNS before that
    ([Pin names in CoreDNS](runbooks/playbooks-and-terraform.md#pin-names-in-coredns)).
    If an app sits `OutOfSync` on `waiting for completion of hook`,
    `argocd app terminate-op <app> --grpc-web`, then sync it. Never delete
    a `dev-*` Application, `clusters-dev` or the `apps` set by hand to
    reset the hub: their finalizers delete the workloads once dev is
    reachable.

    ArgoCD syncs the jobboard manifests as soon as this applies, and
    `argocd/apps/jobboard/dev/kustomization.yaml` names a specific published
    version. That version must already exist in GHCR: the app repo publishes
    only from a `v<version>` git tag. If it does not, the pod sits in
    `ImagePullBackOff` until someone cuts the tag, and recovers on its own
    once the image appears — the manifests are correct either way. This is
    the one ordering hazard that used to be silent: with `:latest` the pod
    would happily start the *previous* build instead.

    Applications whose manifests carry `<path:...>` placeholders show
    `Unknown` with a `ComparisonError` until `vault-02` is unsealed and
    seeded (step 12) and the hub's registration of dev is in place; that
    is a missing prerequisite, not a wiring fault, and clears on Argo's
    next poll.
12. **Configure and seed `vault-02`** — finish step 7 above. Dev needs
    no Kubernetes auth in Vault: AVP runs on the hub, authenticates with
    the hub's own (prod) auth and reads `kv-dev` for dev's apps. So this
    run creates the KV mounts and seeds them with
    `vault_configure_k8s_auth=false`; the prod auth mount is step 17.6.
    Commands: [Configure and seed KV](runbooks/playbooks-and-terraform.md#configure-dev).
    Then pin `vault.mgryn.cc` in CoreDNS
    ([runbook](runbooks/playbooks-and-terraform.md#pin-names-in-coredns))
    and add a DNS-only Cloudflare record, `vault.mgryn.cc` → `$VAULT_IP`.
13. **The workstation VM:**

    ```bash
    ansible-playbook playbooks/workstation.yaml -e @secret.yaml --ask-vault-pass
    ```

14. **Names.** No name needs an `/etc/hosts` entry: dev has no Grafana or
    Prometheus UI, and `grafana.mgryn.cc` and `prometheus.mgryn.cc` are the
    hub's public records.

    `jobs.mgryn.cc` is a DNS-only Cloudflare record
    holding the prod workers' IPs. If they changed in this rebuild, update
    that record in Cloudflare instead. Its certificate is prod's: it re-issues on its own once step 17 has
    seeded `kv-prod/cert-manager/cloudflare`. `aerc.mgryn.cc`
    (directive-copilot) is the same kind of record, with the same rule.

    `vault.mgryn.cc`, like `jobs.mgryn.cc`, is a DNS-only Cloudflare record pointing at `vault-02`
    (`$VAULT_IP`), not a node. Vault is not behind ingress-nginx, so
    it stays reachable at `https://vault.mgryn.cc:8200` (verify with
    `--cacert ~/.homelab-ca/ca.crt`) even when the cluster itself is down
    — which is exactly when an operator needs to check whether it is
    sealed.

15. **LAN services** — from `ansible/`:

    ```bash
    ansible-playbook -i inventories/shared playbooks/lan_services.yaml -e @secret.yaml --ask-vault-pass
    ```

    Each service's play is added as its role lands.

    **Pi-hole** needs `pihole_admin_password` in `secret.yaml`. Check it
    from the workstation before pointing anything at it:
    `dig @$PIHOLE_IP example.com +short` answers, and
    `dig @$PIHOLE_IP doubleclick.net +short` returns `0.0.0.0`. If it
    instead returns a real address, the installer's own `pihole-FTL`
    started before gravity finished building and is stuck holding a
    stale database handle — `systemctl restart pihole-FTL` on the
    container fixes it; the role now restarts FTL and self-heals this on
    its own re-runs, so seeing it at all here means the very first run
    was interrupted before it could.

    The role returns before FTL is serving again (the restart is a
    handler), so a scripted check right after a run, such as the `dig`
    above, should retry for about 10 seconds before it calls a failure.

    A half-finished install (interrupted before `/usr/local/bin/pihole`
    exists) is safe to resume: re-running the play retries the
    installer from scratch. If it instead insists Pi-hole is already
    installed but nothing works, `pihole -r` (reconfigure) or removing
    `/usr/local/bin/pihole` and re-running the play forces a clean one.

    **Traefik** needs `traefik_cloudflare_api_token` (its own token:
    Zone → DNS → Edit and Zone → Zone → Read on `mgryn.cc`) and
    `traefik_dashboard_users` in `secret.yaml`, and a DNS-only Cloudflare
    record `*.hl.mgryn.cc` → `$TRAEFIK_IP`. Issue from staging first
    (`-e traefik_cert_resolver=letsencrypt-staging`), then re-run without
    it — switching resolvers is just re-running with or without that
    flag; the role removes the *other* resolver's ACME storage file each
    run, so it is a clean re-issue rather than a resurrected stale
    certificate. Production allows five failed validations per hostname
    per hour. If Traefik's journal shows `Invalid format for Authorization
    header`, the token in `secret.yaml` is malformed (stray quotes or
    whitespace). Wait for issuance before checking — `journalctl -u
    traefik -f` until a certificate is obtained, ~1-2 minutes; curling
    immediately after the run only shows TRAEFIK DEFAULT CERT. Once
    issued, `curl -v https://pihole.hl.mgryn.cc/admin/` from the
    workstation shows a Let's Encrypt certificate for `*.hl.mgryn.cc`.

    **Gatus** needs `gatus_telegram_token`, `gatus_telegram_chat_id`,
    `gatus_basic_user`, `gatus_basic_password` and
    `gatus_basic_password_bcrypt` in `secret.yaml` (the comments in
    `secret.yaml.example` say where each comes from, including the
    `argocd account bcrypt --password '<password>'` command for the
    hash) and `~/.homelab-ca/ca.crt` on the workstation, which
    `playbooks/vault.yaml` created. Re-run the Traefik play too, for the
    `status.hl.mgryn.cc` route. Check: `https://status.hl.mgryn.cc` asks
    for the Gatus login, and after it shows every endpoint green, and
    `pct stop 140` on the host sends a Telegram alert within about two
    minutes (two check intervals), `pct start 140` a recovery. An outage
    sends one message per failing endpoint, not one per host: stopping
    Pi-hole sends two (Pi-hole DNS and `pihole.hl.mgryn.cc`), a Traefik
    outage one per `*.hl` name — each followed by its own recovery.

    **LAN Orangutan** needs `orangutan_password` in `secret.yaml`.
    Re-run the Traefik and Gatus plays too, for `lan.hl.mgryn.cc` and its
    check. Check: `https://lan.hl.mgryn.cc` asks for that password and,
    within five minutes, lists the LAN's devices with MAC addresses and
    vendors. The package also leaves its own unused
    `/etc/lan-orangutan/config.ini`; the service reads
    `/etc/orangutan/config.ini`, so run the CLI as `runuser -u orangutan --
    env ORANGUTAN_DATA_DIR=/var/lib/orangutan orangutan list --config
    /etc/orangutan/config.ini`.

    **Glance** needs, before its play:

    - a read-only Proxmox token: the `glance` step of `pve-bootstrap.sh`
      creates `glance@pve` with the built-in `PVEAuditor` role and the
      token `glance`; the id `glance@pve!glance` and the secret it prints
      once go into `secret.yaml` as `glance_proxmox_token_id` and
      `glance_proxmox_token_secret`. If the token already exists its
      secret cannot be shown again: `pveum user token remove glance@pve
      glance`, then re-run `bash pve-bootstrap.sh glance`;
    - Pi-hole's application password, kept from before the rebuild — both
      `pihole_app_password` and `pihole_app_pwhash` are in `secret.yaml`,
      and the Pi-hole play applies the hash. Only if they were lost:
      log in to Pi-hole's API with the admin password, `GET /api/auth/app`,
      keep `.app.password` and `.app.hash`, and re-run the Pi-hole play.

    Re-run the Pi-hole, Traefik and Gatus plays too. Check:
    `https://home.hl.mgryn.cc` shows every VM and container, Pi-hole's
    statistics and Gatus's endpoints. If the Services widget shows ERROR
    for every hostname while the IP-based widgets work, the container is
    resolving through the router first: `pct exec 142 -- cat
    /etc/resolv.conf` should list `1.1.1.1` first, and `pct exec 142 --
    getent hosts vault.mgryn.cc` should answer. See "Stale resolv.conf
    after a nameserver change" in `docs/operations.md`.

    **Pi-hole for clients** — last, once Gatus is watching Pi-hole: the
    router cannot hand out a DNS server, so set `$PIHOLE_IP` as the only
    DNS server in the network settings of each device that should use it
    (see "Pointing a device at Pi-hole" in `docs/operations.md`).

16. **The Talos prod cluster** — section 2b first. Then, from the operator's
    workstation, in `terraform/environments/prod`:

    ```bash
    cp prod.tfvars.example prod.tfvars   # fill in the token and the node map
    cp backend.tf.example backend.tf
    terraform init
    terraform apply -var-file=prod.tfvars
    terraform output -raw kubeconfig > ~/.kube/talos-prod
    KUBECONFIG=~/.kube/talos-prod kubectl get nodes
    ```

    Done when `kubectl get nodes` shows three Ready nodes: `talos-prod-cp1`,
    `talos-prod-w1` and `talos-prod-w2`. The cluster has no workloads yet;
    the platform apps arrive in step 18.

    Right after the apply returns, `kubectl get nodes` prints `No resources
    found`: the API server answers but the kubelets have not registered.
    Retry for a few minutes. If a node is still missing after about ten,
    `talosctl -n <ip> health` and `talosctl -n <ip> services` (with
    `talosconfig` fetched as below) or `qm terminal <vmid>` on `pve` show
    what it is waiting for.

    The nodes request their kubelet serving certificates from the cluster
    CA, and nothing approves them until step 17 has ArgoCD syncing the
    approver ([ADR 0036](decisions/0036-metrics-server-verified-tls.md)).
    Until then `kubectl logs` and `exec` should fail and `talosctl health`
    may stall (expected from source, not proven). If you need them first,
    for instance to debug ArgoCD,
    [approve by hand](runbooks/checks.md#approve-a-kubelet-serving-certificate-by-hand)
    (that entry uses `$PROD_KC`; at this step set
    `PROD_KC=~/.kube/talos-prod`).

    If the apply fails on the config step with `UnattendedInstallConfig
    config is incompatible with v1alpha1 config (.machine.install)`, a
    patch in `talos.tf` sets the deprecated `machine.install`. Talos 1.14
    takes the installer image and disk from the `UnattendedInstallConfig`
    document, so patch that instead (ADR
    [0021](decisions/0021-talos-prod-via-terraform-provider.md)). The
    VMs already exist, so fix the patch and apply again with the same
    state.

    The cluster's PKI exists only in `terraform.tfstate`, so a lost state
    means rebuilding the cluster, as for every other environment after an SSD
    replacement. Fetch `talosconfig` the same way as `kubeconfig` if you need
    `talosctl`: `terraform output -raw talosconfig > ~/.talos/config`.

    **Resizing a node.** An untargeted apply also pushes any unapplied
    machine config change to all three nodes; while `talos.tf` carries the
    `serverTLSBootstrap` patch and a running node lacks it, do
    [Turn on kubelet serving certificates](runbooks/playbooks-and-terraform.md#turn-on-kubelet-serving-certificates)
    before resizing. Edit `memory` in `talos_nodes` and apply. The VM
    keeps running with the old size until restarted, because the module sets
    `automatic_reboot = false`. One node at a time: `kubectl drain`, then
    `qm reboot <vmid>` on `pve` (a guest-level `talosctl reboot` does not pick
    up the new size), then `kubectl uncordon`. The control plane is the
    exception to "one node at a time, drained": it is the only one, so its
    resize takes the API down for a few minutes (workloads keep running);
    skip the drain when the API is already unreachable. Give it 4096 MiB:
    at 2048 the API server stopped answering under ArgoCD's server-side
    apply of the monitoring chart (2026-10-06).

17. **Bootstrap the prod hub** — ArgoCD on the Talos cluster, with Vault's
    prod auth ([ADR 0024](decisions/0024-hub-in-prod.md)). Every command
    runs on the operator's workstation, which needs `helm`, `kubectl` and
    the python `kubernetes` package for the Ansible controller's Python.
    Ansible has no SSH target on Talos; it talks to the cluster API
    through a kubeconfig. Helm 3.22 and Helm 4 both work: the role turns
    off the chart's `redisSecretInit` hook Job, whose wait timed out
    under Helm 4, and creates the `argocd-redis` Secret itself only when
    it is missing; on Helm 4 it deploys with `--server-side=false`, so its
    NodePort patch to the chart's `argocd-server` Service does not fail
    the next upgrade with a field-manager conflict. Helm 4 also needs
    `kubernetes.core` 6.5.0 or later (`ansible-galaxy collection install
    -r ansible/requirements.yml` brings the pinned 6.6.0); Helm 3 needs
    nothing extra. A cluster installed while the hook was on keeps its
    ServiceAccount, Role and RoleBinding, harmless leftovers:
    `kubectl -n argocd delete sa,role,rolebinding argocd-redis-secret-init`.

    Prerequisites:

    - Prod nodes at 4G memory and `nfs-prod` exported to the prod
      workers.
    - The hub manifests are on `main`. `root-prod` reads `main`, so
      anything not merged is invisible to it.
    - `kv-prod` seeded. Step 17.7 below resolves a `kv-prod` placeholder, and
      nothing else seeds it. With the `kv-prod` block of `secret.yaml`
      filled in (see `secret.yaml.example`), seed from `ansible/`;
      `vault_configure` stays false:

      ```bash
      ansible-playbook -i inventories/shared playbooks/vault.yaml \
        -e @secret.yaml --ask-vault-pass -e vault_seed=true \
        -e vault_token=<root token>
      ```

      The play also re-runs the install, TLS and service tasks, which are
      idempotent; a service restart would seal Vault, so check
      `vault status` afterwards. Check the seed on `vault-02` without
      printing the password:
      `vault kv get -field=admin-user kv-prod/monitoring/grafana` prints
      `admin`.

    1. Extract the kubeconfig into a mode-600 temp file. It is a sensitive
       Terraform output and is never kept on disk beyond this run:

       ```bash
       cd terraform/environments/prod
       umask 077; PROD_KC="$(mktemp)"
       terraform output -raw kubeconfig > "$PROD_KC"
       cd ../../../ansible
       ```

    2. Retired: dev's ArgoCD no longer exists, so there is no rename to
       do first. (Numbering kept; other steps cite 17.7.)

    3. Deploy ArgoCD. `prod_kubeconfig` is required; the play fails fast
       without it:

       ```bash
       ansible-playbook playbooks/argocd-prod.yaml -e @secret.yaml \
         -e prod_kubeconfig="$PROD_KC" --ask-vault-pass
       kubectl --kubeconfig "$PROD_KC" -n argocd get pods
       ```

       Done when every pod is `Running` or `Completed` and `repo-server`
       is not stuck in `Init`.

    4. Apply the AppProject and the app-of-apps by hand, as on dev
       (steps 10 and 11); the `argocd` role does not apply them:

       ```bash
       kubectl --kubeconfig "$PROD_KC" apply -f ../argocd/base/projects.yaml
       kubectl --kubeconfig "$PROD_KC" apply \
         -f ../argocd/environments/prod/applications/app-of-apps.yaml
       ```

    5. Wait for `argocd-config` to be `Synced`. It creates the
       `vault-auth` ServiceAccount and Secret that Vault's prod auth
       reads. This is the chicken-and-egg: Vault's prod auth needs that
       Secret, and Applications with `<path:...>` placeholders sync only
       after Vault is configured. `argocd/base` has no placeholders, so
       `argocd-config` syncs without AVP.

    6. Configure Vault's prod auth mount. Prod's reviewer JWT and CA come
       from the kubeconfig, not SSH, so `inventories/dev` is not needed
       for a prod-only run; `vault_seed` is not needed either:

       ```bash
       ansible-playbook -i inventories/shared playbooks/vault.yaml \
         -e @secret.yaml --ask-vault-pass -e vault_configure=true \
         -e vault_token=<root token> \
         -e '{"vault_k8s_cluster_names":["prod"]}' \
         -e vault_prod_kubeconfig="$PROD_KC"
       ```

       Done when `vault read auth/kubernetes-prod/config` on `vault-02`
       shows `kubernetes_host https://$PROD_CP1_IP:6443`. Placeholder
       Applications read `Unknown` until this runs and clear on Argo's
       next poll.

    7. Prove AVP end to end. First wait for
       `prod-kubelet-serving-cert-approver` to be `Healthy`, because `exec`
       and `logs` fail until then:

       ```bash
       kubectl --kubeconfig "$PROD_KC" -n argocd get application prod-kubelet-serving-cert-approver
       ```

       If it does not get there,
       [approve by hand](runbooks/checks.md#approve-a-kubelet-serving-certificate-by-hand).
       ArgoCD renders only from git and no
       committed manifest carries a `kv-prod` placeholder, so run the
       plugin directly in the repo-server's `avp` sidecar, which has the
       `AVP_*` and `VAULT_*` variables (`envFrom` the
       `argocd-vault-plugin-config` Secret) and the binary at
       `/usr/local/bin/argocd-vault-plugin`. It logs in to Vault's
       `kubernetes-prod` mount with the pod's ServiceAccount token. The
       field is `admin-user`, not the password, so nothing sensitive is
       printed. Nothing is committed or applied:

       ```bash
       kubectl --kubeconfig "$PROD_KC" -n argocd exec -i \
         deploy/argocd-repo-server -c avp -- \
         argocd-vault-plugin generate - <<'EOF'
       apiVersion: v1
       kind: ConfigMap
       metadata:
         name: avp-check
         annotations:
           avp.kubernetes.io/path: kv-prod/data/monitoring/grafana
       data:
         user: <admin-user>
       EOF
       ```

       Expect a ConfigMap whose `user` is `admin`. Failure shows as a
       non-zero exit with an error from Vault or the login, the same one
       an Application reports as `ComparisonError`. Check `vault status`
       on `vault-02` first (sealed Vault), then that `kv-prod` is seeded
       and step 6 ran.

    8. Check the UI. Prod has no ingress controller until step 18, so use the
       NodePort: `http://$PROD_W1_IP:32080` (or `$PROD_W2_IP`, or HTTPS on
       `32443`) shows the login page.

    9. Delete the kubeconfig: `rm "$PROD_KC"`.

18. **Prod platform apps rollout** — storage, TLS, ingress and monitoring
    on the Talos cluster, delivered by `root-prod` from `main`
    ([ADR 0024](decisions/0024-hub-in-prod.md)). Run from the operator's
    workstation; kubectl commands use a `$PROD_KC` extracted as in step
    17.1 (`rm "$PROD_KC"` when done).

    Prerequisites: step 17 done, and `kv-prod` seeded with
    `cert-manager/cloudflare` (the Cloudflare token), `monitoring/grafana`
    (the admin login), `monitoring/alertmanager` (the Telegram bot
    token and chat id) and `monitoring/pve-exporter` (its token and the
    Proxmox address, step 19; the alerting apps are already on
    `main`), `monitoring/remote-write` (the receiver's `htpasswd`
    line, without which `monitoring-secrets` cannot render; `kv-dev`
    holds the plain pair,
    [runbook](runbooks/playbooks-and-terraform.md#seed-the-remote-write-credential)),
    `monitoring/directive-copilot-db` (the `metrics_reader` database
    password, without which `monitoring-secrets` cannot render either),
    `jobboard/db` and `jobboard/ghcr` (database password and URL, cookie
    secret, image pull secret;
    [seed check](runbooks/checks.md#check-the-prod-jobboard-seed)), and
    `directive-copilot/db`, `directive-copilot/llm` and
    `directive-copilot/auth` (database password; LiteLLM master key and
    OpenRouter key; session signing key);
    the seed data is `secret.yaml`'s `kv-prod` and `kv-dev` blocks.

    An Application with an unseeded path or field renders nothing: it
    shows a `ComparisonError` (sync `Unknown`), none of its manifests are
    applied, not only the Secret, and it syncs on its own once the value
    is seeded. Applications that need its namespace or CRDs can use up
    their retries meanwhile (18.2).

    1. Names. In Cloudflare add four DNS-only (grey cloud) A records:
       `argocd` and `grafana`, each to `$PROD_W1_IP` and to `$PROD_W2_IP`.
       Dev has no Grafana or ArgoCD UI of its own.

    2. The platform apps are on `main`, which `root-prod` reads. Watch:

       ```bash
       kubectl --kubeconfig "$PROD_KC" -n argocd get applications
       ```

       Expect `argocd-config`, the `clusters` Secret Application
       (`clusters-dev` too, only with dev rebuilt) and the set's Applications, named `prod-<dir>` (`prod-nfs-provisioner`,
       `prod-cert-manager`, `prod-cert-manager-issuers`,
       `prod-ingress-nginx`, `prod-monitoring-secrets`,
       `prod-kube-prometheus-stack`, `prod-jobboard`,
       `prod-kubelet-serving-cert-approver`, `prod-metrics-server`,
       `prod-directive-copilot`, `prod-shortener`,
       `prod-grafana-dashboards`, `prod-pve-exporter`, `prod-alerts`; the
       last two are verified in step 19), all `Synced` and `Healthy` after
       about 3 minutes plus chart and image pulls. For directive-copilot run
       [Check directive-copilot](runbooks/checks.md#check-directive-copilot),
       reading its backup warning first. One ApplicationSet generates
       them ([ADR 0026](decisions/0026-uniform-apps.md)); the set's
       Applications carry no sync waves, since the set, not a parent
       sync, creates them. They all start at once and each retries
       (limit 10, 30s doubling to 5m: about 37 minutes), which covers the
       missing cert-manager CRDs for the issuers and the `monitoring`
       namespace that `monitoring-secrets` owns for the monitoring
       chart. On a from-scratch bootstrap the retries can run out, so
       expect to need one manual sync below. Moving an existing app into
       the set is [Roll an app into the set](runbooks/checks.md#roll-an-app-into-the-set).

       After a sealed or briefly unreachable Vault, `monitoring-secrets`
       and `cert-manager-issuers` show a `ComparisonError` and sync on
       their own once it is unsealed. `monitoring` needs the namespace
       `monitoring-secrets` creates, so it can stay `Sync failed` with its
       finite retries used up (after the roughly 37 minutes). Unseal
       (`vault status` on `vault-02`), then start a sync by hand with a
       logged-in CLI
       ([Log in to the ArgoCD CLI](runbooks/access.md#log-in-to-the-argocd-cli)),
       or the Sync button in the UI:

       ```bash
       argocd app sync <name> --grpc-web
       ```

       Both keep the Application's `syncPolicy.syncOptions`
       (`ServerSideApply`, `CreateNamespace`). A `kubectl` patch of the sync
       operation keeps neither, so its apply is client-side, which writes a
       Secret's values into its `last-applied-configuration` annotation. Use it
       only for an Application that renders no Secret, such as `prod-alerts`,
       and never for `prod-monitoring-secrets` and the others listed with the
       command in
       [Sync an Application by hand](runbooks/checks.md#sync-an-application-by-hand).
       A hard refresh (`argocd.argoproj.io/refresh=hard`) is not enough: it
       re-compares but does not retry a sync whose retries are exhausted.

    3. Storage: `kubectl --kubeconfig "$PROD_KC" get pvc -A`. Expect
       `Bound` on `nfs-prod` for Prometheus (20Gi) and Grafana (5Gi), none
       `Pending`. `nfs-prod` is the default StorageClass.

    4. Certificates: `kubectl --kubeconfig "$PROD_KC" get certificate -A`.
       Expect `READY` `True` for `grafana-tls` in `monitoring`. If one
       stays `False`, debug with the staging issuer first: point the
       Ingress annotation `cert-manager.io/cluster-issuer` at
       `letsencrypt-staging`. Production allows 5 failed validations per
       hostname per hour. `kubectl describe certificate` and `kubectl get
       challenges -A` show the reason.

    5. Pod Security: `kubectl --kubeconfig "$PROD_KC" get ds -A`. Expect
       `ingress-nginx` `READY` equal to `DESIRED` at 2 (the two workers;
       it has no control-plane toleration) and the node exporter at 3 (one
       per node, control plane included). A pod Talos's default `baseline` policy refused
       shows as a `FailedCreate` event, in `kubectl -n ingress-nginx
       describe ds ingress-nginx-controller` or the node exporter's
       namespace `monitoring`; both namespaces are labelled `privileged`.

    6. Serving, from the workstation:

       ```bash
       curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: grafana.mgryn.cc' https://$PROD_W1_IP/
       curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: grafana.mgryn.cc' https://$PROD_W2_IP/
       ```

       Expect `302` or `200` from both. Then in Grafana
       (`https://grafana.mgryn.cc`, login `admin` and the `kv-prod` password)
       Connections, Data sources, Prometheus, Save & test shows
       `Connection successful`.

    7. ArgoCD's own certificate. The play puts the `letsencrypt-prod`
       annotation on the Ingress (`argocd_ingress_cluster_issuer`). First
       rollout: step 17 ran with code that had no annotation, so re-run
       the play now that the issuers are Ready. Full rebuild: step 17
       already ran with it, cert-manager issues once the issuer exists,
       and no re-run is needed; `kubectl --kubeconfig "$PROD_KC" get
       certificate -n argocd` shows it. If it shows nothing, re-run:

       ```bash
       ansible-playbook playbooks/argocd-prod.yaml -e @secret.yaml \
         -e prod_kubeconfig="$PROD_KC" --ask-vault-pass
       kubectl --kubeconfig "$PROD_KC" get certificate -n argocd
       ```

       Expect `argocd-server-tls` `READY` `True`, then
       `https://argocd.mgryn.cc` loads with a Let's Encrypt certificate.

    8. Gatus checks for the two new names, from `ansible/`:

       ```bash
       ansible-playbook -i inventories/shared playbooks/lan_services.yaml \
         -e @secret.yaml --ask-vault-pass --limit gatus
       ```

       Expect `argocd.mgryn.cc` and `grafana.mgryn.cc` green at
       `https://status.hl.mgryn.cc`, in group `prod`.

    9. Host headroom: `free -m` on `pve`; `available` stays above
       1000 MiB.

    **Cleaning up retained volumes.** `nfs-prod` has `reclaimPolicy:
    Retain` and `archiveOnDelete: "true"`. Deleting a PVC leaves the PV
    `Released` and its data directory under `/srv/nfs/prod` on `nfs-01`.
    Nothing deletes them: `kubectl delete pv <name>`, then remove the
    directory on `nfs-01` once the data is not wanted.

    **jobboard.** `prod-jobboard` starts with an empty database. Once
    its Application is `Healthy`, restore the newest prod dump with
    [Restore the dump into prod-jobboard](runbooks/backups-and-recovery.md#restore-the-dump-into-prod-jobboard);
    its `kv-prod/jobboard/*` seed comes from `secret.yaml` in step 17.

    **directive-copilot.** `prod-directive-copilot` also starts with an
    empty database: its migration Job enables the `vector` extension, and
    Ollama pulls the embedding model again. Before doing anything with
    older dumps, read
    [Dump directive-copilot's database](runbooks/backups-and-recovery.md#dump-directive-copilots-database).
    It holds no directives until you
    [ingest them](runbooks/checks.md#ingest-the-directives).

    Then, with the database created or restored and the `metrics_reader`
    role in it (a directive-copilot migration creates it without a
    login), set its password and allow login; Grafana's
    `directive-copilot` data source signs in with it. At the `\password`
    prompt, enter `kv-prod` `monitoring/directive-copilot-db` `password`
    from `secret.yaml`:

    ```bash
    kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec -it postgres-0 -- \
      psql -U copilot -d copilot \
      -c '\password metrics_reader' -c 'ALTER ROLE metrics_reader LOGIN'
    ```

19. **Alerting rollout** — the Proxmox exporter, scrapes and alert rules,
    delivered by `root-prod` from `main`
    ([ADR 0024](decisions/0024-hub-in-prod.md)). Run from the operator's
    workstation, with `$PROD_KC` extracted as in step 17.1
    (`rm "$PROD_KC"` when done). Prerequisite: step 18 done. On a full
    rebuild everything here is already on `main`: do 2 and 3, then 4 on.

    1. The Applications `pve-exporter` and `alerts` need
       the CRDs of `kube-prometheus-stack` and the namespace
       `monitoring-secrets` owns; with no sync waves they rely on the
       set's finite retry for the race. Until Vault holds
       `monitoring/pve-exporter`, `pve-exporter` shows a `ComparisonError`: expected and harmless. AVP fails at
       comparison, not at sync, so no retry is consumed, and it syncs on
       its own once Vault is seeded. A sealed Vault is handled as in
       step 18.2.

    2. The exporter's Proxmox token. The script step only reaches the
       host from `main`, so refresh the script on the Proxmox host first
       (the download in section 1), then, as root, run the step alone:

       ```bash
       wget -O pve-bootstrap.sh https://raw.githubusercontent.com/maxim-grin/homelab/main/scripts/pve-bootstrap.sh
       bash pve-bootstrap.sh pve-exporter
       ```

       It creates `pve-exporter@pve` with the `PVEAuditor` role (read
       only) and a token named `pve-exporter`, prints the token secret
       once, then prints the user and token name as separate fields. If
       the secret was not copied, delete the token (`pveum user token
       remove pve-exporter@pve pve-exporter`) and run the step again.

    3. Seed Vault. In `secret.yaml`'s `kv-prod` block, under
       `monitoring/pve-exporter`, set `PVE_USER` (`pve-exporter@pve`),
       `PVE_TOKEN_NAME` (`pve-exporter`, the name alone, not
       `pve-exporter@pve!pve-exporter`), `PVE_TOKEN_VALUE` (the printed
       secret) and `PVE_TARGET` (the Proxmox host's address). Then seed
       Vault with the command in step 17's prerequisites.

    4. Targets. Expect `pve-exporter` and `alerts` `Synced` and `Healthy`
       within a few minutes:

       ```bash
       kubectl --kubeconfig "$PROD_KC" -n argocd get applications
       kubectl --kubeconfig "$PROD_KC" -n monitoring get pod -l app.kubernetes.io/name=pve-exporter
       kubectl --kubeconfig "$PROD_KC" -n monitoring port-forward \
         svc/monitoring-kube-prometheus-prometheus 9090
       ```

       The `pve-exporter` pod is `Ready`. On `http://localhost:9090/targets`
       the pve-exporter, `monitoring/ingress-nginx-controller` and
       `monitoring/cert-manager-controller` targets are `UP`. A
       pve-exporter target that is `DOWN` (an HTTP 500 or a timeout; a
       wrong token and a wrong `PVE_TARGET` look alike from Prometheus)
       is explained by the exporter's log:
       `kubectl --kubeconfig "$PROD_KC" -n monitoring logs deploy/pve-exporter`.

    5. The pool alert, `ProxmoxThinPoolNearlyFull` (over 80% for 10m,
       `severity: warning`), with `ProxmoxPoolMetricsAbsent` for when the
       series disappear. The series were observed on the live Prometheus
       on 2026-10-05: `pve_disk_size_bytes` and `pve_disk_usage_bytes` with
       `id="storage/pve/local-lvm"`, and their ratio (57.65%) matched the
       pool's `lvs` Data% (57.77%). On a rebuild, confirm the same series
       exist before trusting the alert:
       ```bash
       kubectl --kubeconfig "$PROD_KC" -n monitoring port-forward \
         svc/monitoring-kube-prometheus-prometheus 9090
       curl -sG localhost:9090/api/v1/query --data-urlencode \
         'query=pve_disk_usage_bytes{id=~"storage/.+/local-lvm"} / pve_disk_size_bytes{id=~"storage/.+/local-lvm"}'
       ```
       Compare the ratio with `lvs -o lv_name,data_percent pve` on the
       Proxmox host (the `data` volume); they agree to within a point.

    6. Prove Telegram. With Alertmanager port-forwarded
       (`svc/monitoring-kube-prometheus-alertmanager 9093`), `Watchdog`
       is firing:

       ```bash
       amtool alert query --alertmanager.url=http://localhost:9093 | grep Watchdog
       amtool alert add testalert severity=warning namespace=monitoring \
         --alertmanager.url=http://localhost:9093
       ```

       Expect a Telegram message headed `TICKET testalert in monitoring`
       within about 2 minutes (30s group wait plus delivery). `Watchdog`
       itself never reaches Telegram. Let the test alert expire on its
       own: it resolves after Alertmanager's resolve timeout (about 5
       minutes) and a `RESOLVED` message follows a group interval (5
       minutes) later. Do not silence it to clean up: a silenced alert
       resolves while muted and no `RESOLVED` is sent. No message: the
       checklist in `docs/operations.md`, "A Telegram message does not
       arrive".

    7. Record the thin pool's `data%` (`lvs -o lv_name,data_percent pve`,
       the `data` volume) and `free -m` on `pve`, with `available` above
       1000 MiB. On 2026-10-05: `data%` 57.77, metadata 2.98, `available`
       2974 MiB.

20. **Done means Gatus is green** — Argo `Synced` and a finished play prove
    configuration, not service. Open `https://status.hl.mgryn.cc`: every
    endpoint (groups `infra`, `dns`, `lan` and `prod`, and the router)
    must be green and stay green for 5 minutes, the alert threshold's two
    intervals with margin. Gatus checks from outside both clusters, so it
    sees what ArgoCD cannot: ingress, DNS and certificates.

    A red endpoint is a gap in this guide, not a flake: fix the cause,
    write the missing step into the guide, and re-check. Gatus runs on
    the host it watches, so it can only judge once its own LXC is back
    (step 15's Gatus play). Dev has no Gatus checks yet; see
    [Dev checks in Gatus](operations.md#dev-checks-in-gatus-not-yet).

Expect steps 10 and 11 to be the confusing ones: ArgoCD reads `main` from
GitHub, not the local checkout, so anything uncommitted is invisible to it.

### Restoring Vault from a snapshot

For a bad upgrade, a deleted secret, or a `vault-02` rebuilt on its own
while `nfs-01` and its snapshots survive. A lost SSD takes the snapshots
with it and does not use this: it rebuilds Vault fresh (step 7) and
re-seeds it from `secret.yaml` (step 12), so no old key or snapshot is
needed.

Snapshot files are `vault-<UTC timestamp>.snap` in `/srv/nfs/backups` on
`nfs-01`. Restoring one needs the unseal key and root token the snapshot
was taken under — not any key or token generated afterward.

On a fresh `vault-02` (after its own `vault operator init` and
`vault operator unseal`, step 7 above):

```bash
vault operator raft snapshot restore -force <file>
```

then unseal with the **original** unseal key and log in with the
**original** root token — the ones recorded when the snapshot's data was
written, not the fresh store's own.

## Rebuilding dev only

When the dev VMs are recreated but the host, `nfs-01` and `vault-02` are
not — after dev was destroyed
([ADR 0034](decisions/0034-dev-destroyed-prod-grown.md)), or a
`terraform apply` that replaced them, as PR #47's module rename did on
2026-09-27 — skip steps 1–5 and 7 above, and step 13 unless `claude-code` was
replaced too. If dev was destroyed, do steps 1–4 of
[Rebuild dev](runbooks/playbooks-and-terraform.md#rebuild-dev) first: they
shrink prod, restore dev's code and create the VMs. Vault is initialised and
seeded, and the node vmids and IPs come back unchanged, so the Cloudflare
records need nothing. Volumes start empty (below).

From the workstation, in `ansible/`:

```bash
# New VMs, new SSH host keys. host_key_checking = False keeps Ansible
# going, but every connection warns until the stale keys are removed.
ssh-keygen -R <master-ip>; ssh-keygen -R <worker-01-ip>

ansible-playbook playbooks/site.yaml -e @secret.yaml --ask-vault-pass
# New cluster, new CA: the old kubeconfig no longer authenticates.
ssh <master-ip> sudo cat /etc/kubernetes/admin.conf > ~/.kube/homelab-dev.conf
export KUBECONFIG=~/.kube/homelab-dev.conf

ansible-playbook playbooks/coredns_hosts.yaml -e @secret.yaml --ask-vault-pass
```

Vault needs nothing for dev: its Kubernetes auth is the hub's, and the
KV store is already seeded. Then re-register dev with the hub, which
holds the new cluster's CA and token: the runbook entry "Register dev with the prod hub"
([runbook](runbooks/playbooks-and-terraform.md#register-dev-with-the-prod-hub)).
The hub's `apps` ApplicationSet then syncs the dev apps; dev has no
ArgoCD of its own.

Dev's Applications show errors or `Unknown` until dev is registered, and
ones with `<path:...>` placeholders also while Vault is sealed. jobboard restarting
a few times at first is its database host not resolving yet; it settles.

**Verify from the workstation, not a node.** A `curl` run on a node
returns `000`: a node cannot reach its own host port through its LAN
address. Dev's jobboard is `dev-jobs.mgryn.cc` (`jobs.mgryn.cc` is prod's),
so reach it with
`curl -k --resolve dev-jobs.mgryn.cc:443:<dev node IP> https://dev-jobs.mgryn.cc`
from the workstation; it returns `303` to the login page.
Dev has no metrics-server, so `kubectl top` does not work there; use
`free -m` on the nodes.

### The new cluster starts with empty volumes

Every PVC is new, so `nfs-dev` gives each one a new, empty directory,
`/srv/nfs/k8s/<namespace>-<pvc>-<pv>`. The old cluster's directories stay on
`nfs-01` under `/srv/nfs/k8s`, untouched — their PVCs were never deleted, so
the provisioner never removed them. jobboard comes up with its schema and no rows. To bring
the old database back, hold the hub's `dev-jobboard` still first,
otherwise selfHeal scales Postgres back up mid-copy: stop the
ApplicationSet controller and set the sync policy to none
([runbook](runbooks/backups-and-recovery.md#hold-dev-jobboard-still)).
Then, against dev:

```bash
kubectl -n jobboard scale deploy/jobboard --replicas=0
kubectl -n jobboard scale sts/postgres --replicas=0
kubectl -n jobboard wait --for=delete pod/postgres-0 --timeout=2m
```

On `nfs-01`, list the `jobboard-data-postgres-0-pvc-*` directories with
`ls -la /srv/nfs/k8s/`; tell the old one and the new one apart by date:

```bash
O=/srv/nfs/k8s/jobboard-data-postgres-0-pvc-<old>
N=/srv/nfs/k8s/jobboard-data-postgres-0-pvc-<new>
sudo cat "$O/pgdata/PG_VERSION"          # the major version the image runs
sudo mv "$N/pgdata" "$N/pgdata.empty"
sudo cp -a "$O/pgdata" "$N/pgdata"       # -a keeps UID 999 ownership
```

Then scale `postgres` to 1, wait for Ready, check a row count with `psql`,
scale `jobboard` to 1, then release the set as the same runbook entry
ends: scale the ApplicationSet controller back to 1 and check it shows
`1/1`; the set restores the sync policy itself. The password matches
because both databases were initialised from the same Vault secret. Delete the old directory and
`pgdata.empty` once the app is confirmed working.

jobboard's data lives in prod now ([ADR 0028](decisions/0028-jobboard-in-prod.md)):
dev's database is staging data, and a prod rebuild restores the dump with
[Restore the dump into prod-jobboard](runbooks/backups-and-recovery.md#restore-the-dump-into-prod-jobboard).

## Gaps worth closing before the disk is replaced

Roughly in order of how much they would hurt.

1. **Take a fresh prod jobboard dump, with a second copy off the
   machine.** The rows exist only in prod's Postgres, and a rebuild
   restores from the newest dump (step 18). See the
   [off-box checklist](runbooks/backups-and-recovery.md#before-an-ssd-swap).
2. **Install `qemu-guest-agent` on the VMs built before 2026-09-09.** The
   template now carries it and new clones inherit it, verified with
   `qm agent 102 ping`. The five older VMs still run without it while
   Proxmox is configured to expect one, so their shutdowns are ACPI-only
   and backups cannot freeze their filesystems.
3. **Store the ansible-vault password, and the Vault unseal key and root
   token, in a password manager** if they are not already there. This is
   the one that bites without warning: `secret.yaml` is committed and
   encrypted, so losing the password loses the file, and Vault has no
   recovery path at all without its unseal key — a sealed Vault with a
   lost key is unseal-able forever, not just inconvenient.
4. **The shortener's links have no documented copy method** and are lost
   with the disk ([ADR 0033](decisions/0033-shortener-sqlite-on-nfs.md)).
5. **Copy directive-copilot's dumps off the machine** (same checklist as
   item 1). They and the database share the disk. Today
   [ingest](runbooks/checks.md#ingest-the-directives) can rebuild what the
   database holds, so this starts to matter when later app features write
   data.
