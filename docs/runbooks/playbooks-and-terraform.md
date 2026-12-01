# Playbooks and Terraform

Conventions (working directory, `$DEV_KC`, `$PROD_KC`, Vault token handling)
are in [README.md](README.md). Terraform and Ansible run from the operator's
workstation, never from the cluster.

## Terraform

Three roots, each with its own gitignored `<env>.tfvars` and local state:

| Root                           | Var file         | Holds                                      |
| ------------------------------ | ---------------- | ------------------------------------------ |
| `terraform/environments/dev`   | `dev.tfvars`     | `claude-code` only; never `terraform destroy` it |
| `terraform/environments/shared`| `shared.tfvars`  | `nfs-01`, `vault-02`, the LAN LXCs         |
| `terraform/environments/prod`  | `prod.tfvars`    | the Talos cluster                          |

`*.tfvars` carry the Proxmox API token and cloud-init password. They are
gitignored and have no backup; copy from `<env>.tfvars.example` on a rebuild
([backups-and-recovery.md](backups-and-recovery.md)). Prod's state, with the
Talos PKI, exists only in `environments/prod/terraform.tfstate`.

### Plan and apply an environment

When: any change under `terraform/`. Plan first, read the summary, then apply.
Replace `dev` with `shared` or `prod`.

```bash
cd terraform/environments/dev
terraform init
terraform plan -var-file=dev.tfvars
terraform apply -var-file=dev.tfvars
```

Expect: the plan ends `Plan: N to add, N to change, 0 to destroy.` with
exactly the counts you intended; apply ends `Apply complete!`.

If not: any `destroy` you did not intend is a stop, not a warning. A renamed
module or resource reads as destroy and create; add a `moved` block
([ADR 0013](../decisions/0013-terraform-renames-need-moved-blocks.md)).
CI runs `validate`, not `plan`, so nothing else catches it.

### Repair state after a failed apply

When: a disk shrink failed with `can't unplug bootdisk 'scsi0'`, or state
drifted from Proxmox. `disk_size` only goes up; the failed attempt still wrote
the smaller value into state. First restore the real value in the module, then
resync state from the API without touching infrastructure.

```bash
cd terraform/environments/dev
terraform apply -refresh-only -var-file=dev.tfvars
```

Expect: state shows the size Proxmox has; a following `plan` shows no change.

If not: [rebuild.md](../rebuild.md) covers growing a disk (`growpart`,
`resize2fs`) and replacing a VM with `-replace`.

### Resize a node

When: you changed `memory`, cores or the CPU type of a VM and applied. The
`talos-node`, `nfs-server` and `vault-vm` modules (Talos nodes, `nfs-01`,
`vault-02`) set `automatic_reboot = false`, so the apply ends with the VM "needs to be
rebooted" and keeps the old size until restarted. The provider reports that
as an Error, once per node, after writing the change: expect it; any other
error is a stop. Do not set `automatic_reboot = true` in response. The dev VMs (`ubuntu-vm`,
`ubuntu-k8s` modules) do not set it and follow the provider default, so they
may reboot during the apply itself: drain a dev node before applying. One node
at a time; for a cluster node `kubectl drain` first and `kubectl uncordon`
after. `<vmid>` is
the node's vmid, in `ansible/secret.yaml` under `proxmox_vm_ids`; run on `pve`.

```bash
qm reboot <vmid>
```

Expect: the node returns and reports the new size; after a CPU type change to
`x86-64-v3`, `grep -c -w avx2 /proc/cpuinfo` in a pod on it prints more
than 0. For Talos, a guest-level
`talosctl reboot` does not pick up the new size; use `qm reboot`.

If not: `qm status <vmid>`; see [checks.md](checks.md) for host checks.

### Remove dev and grow prod

When: once, to destroy dev and give its 6 GB to prod's workers
([ADR 0034](../decisions/0034-dev-destroyed-prod-grown.md)). Only
`kubeadm-dev-cp1` (vmid 4101) and `kubeadm-dev-w1` (vmid 4201) are destroyed,
disks included. The `nfs-dev` directories stay on `nfs-01`. `claude-code`
(vmid 102), the workstation, is in the same Terraform root and must survive:
**never run `terraform destroy` in `environments/dev`.** `$PROD_KC` is the
prod kubeconfig ([access](access.md)). Run these in order.

1. Dump jobboard's database: [Dump jobboard's database](backups-and-recovery.md#dump-jobboards-database).
2. Merge the capacity PR. It removes the `env: dev` entries,
   `argocd/environments/prod/applications/clusters-dev.yaml` and the
   `kubeadm-dev` Terraform module. The merge runs no Terraform. After it
   `clusters-dev` is expected to be gone, and the `dev-*` Applications show
   `Unknown`. The set does not delete them.
3. Gate: list the Applications. Do not run step 4 unless both hold.

```bash
kubectl --kubeconfig "$PROD_KC" -n argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
```

Expect: no `clusters-dev` row, and all eight of `dev-cert-manager`,
`dev-cert-manager-issuers`, `dev-ingress-nginx`, `dev-jobboard`,
`dev-kube-prometheus-stack`, `dev-monitoring-secrets`, `dev-nfs-provisioner`,
`dev-shortener` with SYNC `Unknown`. Otherwise STOP and do not run the loop.
If `clusters-dev` is still listed, the merge has not propagated yet: wait for
ArgoCD's next poll and list again. If a `dev-*` Application still points at
its entry on `main`, the set re-adds the finalizer, and the delete then
cascades into the workloads and the `nfs-dev` data.

4. Delete the eight `dev-*` Applications, before the VMs go. Patch the
   finalizer to `null`, then delete, back to back, as in
   [Retire an app from the set](checks.md#retire-an-app-from-the-set): the
   set's controller puts the finalizer back, so never delete with it in place.
   No cascade: a cascade would delete the `nfs-dev` data.

```bash
for app in dev-cert-manager dev-cert-manager-issuers dev-ingress-nginx dev-jobboard \
  dev-kube-prometheus-stack dev-monitoring-secrets dev-nfs-provisioner dev-shortener; do
  kubectl --kubeconfig "$PROD_KC" -n argocd patch application "$app" \
    --type merge -p '{"metadata":{"finalizers":null}}' &&
  kubectl --kubeconfig "$PROD_KC" -n argocd delete application "$app"
done
kubectl --kubeconfig "$PROD_KC" -n argocd get applications
```

Expect: none of the eight, and no `clusters-dev`, in the last listing, and
none back after the next poll. If one comes back, the entry is still on `main`.

5. Destroy the dev VMs. Start only when none of the eight is listed.

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/dev" &&
terraform plan -var-file=dev.tfvars
```

Expect exactly `0 to add, 0 to change, 2 to destroy`, and these two:

| Address to be destroyed | `name` | `vmid` |
| --- | --- | --- |
| `module.kubeadm-dev.module.nodes["master-01"].proxmox_vm_qemu.ubuntu_vm` | `kubeadm-dev-cp1` | 4101 |
| `module.kubeadm-dev.module.nodes["worker-01"].proxmox_vm_qemu.ubuntu_vm` | `kubeadm-dev-w1` | 4201 |

   A `# module.claude_code...` line (updated, replaced or destroyed), or any
   other count, address, name or vmid, is a stop. Expected beside them: three
   outputs removed under `Changes to Outputs`, and a deprecation `Warning`
   that names `module.claude_code`. Then run `terraform apply -var-file=dev.tfvars`. It prints
   the plan again: answer `yes` only if it matches. Do not shut the VMs down
   first: the provider stops a running VM itself, then deletes it. Expect
   `Apply complete! Resources: 0 added, 0 changed, 2 destroyed.` Any error is
   a stop, including a protected guest (the module sets no protection, so
   someone set it in Proxmox). Then on `pve`:

```bash
qm list
```

Expect: no 4101 or 4201, and 102 (`claude-code`) `running`.

6. Grow prod. Start only after step 5's `qm list` check. On `pve`, check the
   thin pool:

```bash
lvs -o lv_name,lv_size,data_percent,metadata_percent pve
```

   Read the `data` row: the thin pool `pve/data`, `local-lvm` in Proxmox.
   Free space = `lv_size` x (100 - `data_percent`) / 100. It must be well over
   60 GB, since the three disks grow by 20 GB each. If not, STOP. A full
   thin pool gives every guest I/O errors, and a disk cannot be shrunk back.
   Then, in `prod.tfvars`, set both workers to `memory = 7168` (see
   `prod.tfvars.example`). Remove or update any `node_cores` or
   `node_disk_size` override, since the defaults are now 4 and `40G`.

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" &&
terraform plan -var-file=prod.tfvars
```

Expect `0 to add, 3 to change, 0 to destroy`. Any other count, any destroy,
or any disk size going down is a stop. Then
`terraform apply -var-file=prod.tfvars`. Expect the once-per-node "needs to
be rebooted" Error from [Resize a node](#resize-a-node) on each of 3201, 3202
and 3101. Any other error is a stop. Confirm on `pve` with
`qm pending <vmid>` for each. Do not set `automatic_reboot = true` or revert
variables in response. Nothing restarts until step 7.

7. Roll the prod nodes, one at a time: `3201`, `3202`, `3101`, in that order.
   `<node>` is from `kubectl get nodes`, `<vmid>` the node's vmid. Finish all
   of a node's blocks before starting the next. `jobs.mgryn.cc` has one A
   record per worker, so during each worker restart some requests fail. The
   first drain moves every pod onto the other worker, which still has 4 GB.

   **(a) Workstation, workers only** (skip for 3101). If the drain fails, stop.

```bash
kubectl --kubeconfig "$PROD_KC" drain <node> --ignore-daemonsets --delete-emptydir-data
```

   **(b) On `pve`.** The VM is started only if it shut down and `qm status`
   says `stopped`. A guest reboot does not apply pending changes, which is why
   this is `qm shutdown` and `qm start`.

```bash
qm shutdown <vmid> --timeout 300 &&
qm status <vmid> | grep -q stopped &&
qm start <vmid> &&
echo restarted
```

   Expect `restarted` as the last line. If it is missing, do not go on to (c);
   run `qm status <vmid>`. `running`: the shutdown did not finish and the
   change is not applied. Check the VM's console in Proxmox, then run this
   block again. `stopped`: run `qm start <vmid>` and read its error; once it
   starts, go on to (c). An error or no status: stop and check the vmid.

   **(c) Workstation.** Repeat until the node is `Ready` and shows the new
   capacity, because a stale `Ready` can show right after restart. Expect CPU
   4, disk near 40 GB, and memory about 7 GiB on a worker, 4 GiB on the
   control plane. If it never gets there, stop.

```bash
kubectl --kubeconfig "$PROD_KC" get node <node>
kubectl --kubeconfig "$PROD_KC" get node <node> -o custom-columns=NAME:.metadata.name,CPU:.status.capacity.cpu,MEM:.status.capacity.memory,DISK:.status.capacity.ephemeral-storage
```

   **(d) Workstation, workers only** (skip for 3101), only after (c) shows
   `Ready` and the expected capacity:

```bash
kubectl --kubeconfig "$PROD_KC" uncordon <node>
```

8. Verify:

```bash
kubectl --kubeconfig "$PROD_KC" get nodes -o custom-columns=NAME:.metadata.name,CPU:.status.capacity.cpu,MEM:.status.capacity.memory,DISK:.status.capacity.ephemeral-storage
```

Expect: 4 CPU on all three nodes, about 7 GiB on the workers, and disk near
40 GB. If disk is still near 20 GB, stop: Talos did not grow the partition.
Also expect every `prod-*` Application `Synced` and `Healthy`,
`https://jobs.mgryn.cc/` answering, and `qm list` showing no 4101 or 4201 and
102 `running`.

### Rebuild dev

When: you want dev back after [Remove dev and grow prod](#remove-dev-and-grow-prod).
Volumes start empty. Run in order: prod shrinks first, or the host is
over-committed. Never `git revert` the capacity PR, and never restore anything
under `terraform/environments/prod/`: it also holds prod's `node_cores` 4 and
`node_disk_size` `40G`, and reverting them makes the next prod apply try to
shrink a disk (Proxmox refuses, and state records a size the host does not
have). Every apply: plan first, and stop on any destroy, any count other than
the one expected, or any disk size going down.

1. Shrink prod's workers. First, check that every app added since the removal
   (directive-copilot, for example) fits in 4 GB workers, or retire it;
   otherwise its pods are evicted. In `prod.tfvars` set both workers back to
   `memory = 4096`, changing nothing else: never disk or cores.

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" &&
terraform plan -var-file=prod.tfvars
```

   Expect `0 to add, 2 to change, 0 to destroy`, with only memory changing
   (inferred, not measured). Then `terraform apply -var-file=prod.tfvars`.
   Expect two "needs to be rebooted" Errors ([Resize a node](#resize-a-node)),
   one each for 3201 and 3202; confirm on `pve` with `qm pending <vmid>`. Any
   other error is a stop. Do not set `automatic_reboot = true` or revert
   variables. Then roll `3201` and `3202` with blocks (a) to (d) of
   [Remove dev and grow prod](#remove-dev-and-grow-prod), step 7, expecting
   about 4 GiB on a worker in (c). The second drain has less room than the
   first, since the first worker is back to 4 GB.
2. Restore dev's code on a new branch. `REMOVED` is the commit on `main` that
   deleted `clusters-dev.yaml`; its parent is `main` before the removal.

```bash
cd "$(git rev-parse --show-toplevel)" &&
git checkout main && git pull &&
git checkout -b rebuild-dev &&
REMOVED=$(git log --first-parent -m --diff-filter=D --format=%h -1 main -- argocd/environments/prod/applications/clusters-dev.yaml) &&
git show "${REMOVED:?}^:terraform/environments/dev/main.tf" | grep -n 'module "kubeadm-dev"'
```

   Expect one line. In the same shell, which holds `REMOVED`, see what differs
   before overwriting each file; `<file>` is a path from the list below.

```bash
git diff "${REMOVED:?}^" main -- <file>
```

   `-` lines are old text the checkout would bring back; `+` lines are text on
   `main` it would remove. Run the checkout only if every difference comes from
   the removal:

```bash
git checkout "${REMOVED:?}^" -- <file>
```

   Any other difference is a later edit: edit that file by hand, undoing only
   the removal. The files:
   - `terraform/environments/dev/main.tf`: the `kubeadm-dev` module was
     replaced by a two-line comment.
   - `terraform/environments/dev/outputs.tf`: the three node outputs.
   - `terraform/environments/dev/dev.tftest.hcl`: rewritten for `claude-code`
     alone.
   - the eight `argocd/apps/*/config.yaml` files (`cert-manager`,
     `cert-manager-issuers`, `ingress-nginx`, `jobboard`,
     `kube-prometheus-stack`, `monitoring-secrets`, `nfs-provisioner`,
     `shortener`): the `env: dev` entry; in `jobboard`, also the comment above
     prod's `serverSideApply`.
   - `argocd/environments/prod/applications/clusters-dev.yaml`: deleted.
3. Test, then merge. On the same branch, add the ADR that supersedes 0034 and
   update the docs that say dev is destroyed (`git grep 0034`).

```bash
cd "$(git rev-parse --show-toplevel)/terraform/environments/dev" &&
terraform init &&
terraform test
```

   Expect `2 passed, 0 failed`. Commit, open the PR and merge it. Until step 5
   registers the new cluster, `clusters-dev` and the `dev-*` Applications show
   errors or `Unknown`: expected.
4. Create the VMs. Start only when both prod workers show about 4 GiB in the
   `get nodes` command of
   [Remove dev and grow prod](#remove-dev-and-grow-prod), step 8, and
   `qm list` on `pve` shows no 4101 or 4201.

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/dev" &&
terraform init &&
terraform plan -var-file=dev.tfvars
```

   Expect `2 to add, 0 to change, 0 to destroy`: `master-01` (vmid 4101) and
   `worker-01` (vmid 4201) under `module.kubeadm-dev`. Then
   `terraform apply -var-file=dev.tfvars`. Expect both VMs `running`.
5. Configure the cluster and register it:
   [Rebuilding dev only](../rebuild.md#rebuilding-dev-only). The apps are
   already on `main`, so registration runs after the merge. Sync by hand any
   `dev-*` Application left `Sync failed`
   ([Sync an Application by hand](checks.md#sync-an-application-by-hand)).
6. Check: [Smoke-test dev](checks.md#smoke-test-dev).

### Turn on kubelet serving certificates

When: once, to roll `serverTLSBootstrap` onto the running prod nodes
([ADR 0036](../decisions/0036-metrics-server-verified-tls.md)); again only after
a rollback, through
[Turn kubelet serving certificates back on](#turn-kubelet-serving-certificates-back-on).
Run in order.
The approver goes first: the apply should restart the kubelet, which drops its
self-signed serving certificate at once, so `logs`, `exec`, `port-forward` and
Prometheus kubelet scrapes for that node should fail until its request is
approved. Expected from source, not proven by a live run. From the merge on,
**any untargeted `terraform apply` in `environments/prod` pushes the patch to
all three nodes**, so run no other prod apply until step 5 passes.
`$PROD_KC` is the prod kubeconfig
([access](access.md#fetch-the-prod-kubeconfig)).

1. No step here checks for hand changes. The apply replaces the whole machine
   config, so a change made to it with `talosctl` will be lost, and do not count
   on a plan to show it. If you made one, add it to `talos.tf` first.

   Until the PR is merged this entry is not on `main`: read it from the PR,
   also after checking out `main` below. Before merging, check the
   ApplicationSet, as the PR changes config entries. `<branch>` is the PR's
   branch, with every commit pushed. From the repository root, run only these
   from [Verify the ApplicationSet](checks.md#verify-the-applicationset), and
   add no scratch entry: the `yq -i` line with `<branch>`, the first
   `argocd appset generate` command, then the `git checkout --` line, which
   undoes the `yq` edit. Run that last line even if `argocd appset generate`
   fails. The generator reads the `config.yaml` files of
   `<branch>` on GitHub, not `main` or your local copies.

   Expect no error and one `prod-<dir>` Application for each `config.yaml`
   entry, including `prod-kubelet-serving-cert-approver` and
   `prod-metrics-server`. This replaces that check's own Expect. Anything else:
   do not merge. Then plan on `main`:

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" &&
terraform plan -var-file=prod.tfvars
```

   Expect `No changes.` If the PR is already merged, expect instead
   `0 to add, 3 to change, 0 to destroy`, the three changes all
   `talos_machine_configuration_apply.node`; then skip the rest of this step
   and the merge in step 2. Anything else is a stop: sort it out first.

   Not merged yet: plan the PR's branch, `<branch>`, then return to `main`:

```bash
git fetch origin && git checkout <branch> && git pull &&
terraform plan -var-file=prod.tfvars
git checkout main
```

   Expect exactly `0 to add, 3 to change, 0 to destroy`, the three changes all
   `talos_machine_configuration_apply.node`. Anything else: do not merge.
2. Merge. Then:

```bash
kubectl --kubeconfig "$PROD_KC" -n argocd get applications prod-kubelet-serving-cert-approver prod-metrics-server
```

   Expect `prod-kubelet-serving-cert-approver` `Synced` and `Healthy` after
   about 3 minutes. Stop if not: the patch is merged, so run no prod apply
   until the approver is fixed or the change is reverted
   ([Roll back kubelet serving certificates](#roll-back-kubelet-serving-certificates)).
   `prod-metrics-server` stays unready until step 3 is done and the
   `KubeAggregatedAPIDown` alert may fire after about 5 minutes, so go straight
   on.
3. One node at a time, workers first, control plane last: `w1`, `w2`, `cp1`
   (keys as in `prod.tfvars`; nodes `talos-prod-<key>`). Note the boot ID, then
   plan:

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" &&
kubectl --kubeconfig "$PROD_KC" get node talos-prod-<key> -o jsonpath='{.status.nodeInfo.bootID}{"\n"}' &&
terraform plan -var-file=prod.tfvars -target='talos_machine_configuration_apply.node["<key>"]'
```

   Expect `0 to add, 1 to change, 0 to destroy`. Any VM resource in the plan is
   a stop. The config diff is hidden as sensitive. Then apply. At the prompt
   answer `yes` only if it still shows `0 to add, 1 to change, 0 to destroy`
   and no VM resource:

```bash
terraform apply -var-file=prod.tfvars -target='talos_machine_configuration_apply.node["<key>"]'
```

4. Check that node before starting the next:

```bash
kubectl --kubeconfig "$PROD_KC" get node talos-prod-<key>
kubectl --kubeconfig "$PROD_KC" get node talos-prod-<key> -o jsonpath='{.status.nodeInfo.bootID}{"\n"}'
kubectl --kubeconfig "$PROD_KC" get csr | grep 'kubernetes.io/kubelet-serving.*system:node:talos-prod-<key> '
kubectl --kubeconfig "$PROD_KC" get --raw /api/v1/nodes/talos-prod-<key>/proxy/healthz; echo
```

   Expect `Ready`; the boot ID noted in step 3; the request `Approved,Issued`;
   and `ok`. A changed boot ID means the node rebooted: note it, it is
   acceptable once the other three checks hold. Right after the apply these can
   still show the old state, or fail while the kubelet restarts: repeat all four
   for a few minutes until the other three hold together. If they do not, STOP
   and do not apply the next node:
   - Request `Pending`: the approver is not approving. If its pod is not
     `Running`, fix the app, or
     [approve by hand](checks.md#approve-a-kubelet-serving-certificate-by-hand).
     If it is `Running`, read why with the approver-running branch of
     [Check metrics-server](checks.md#check-metrics-server).
   - No request appears: look at the kubelet's service
     ([Fetch the talosconfig](access.md#fetch-the-talosconfig); `<node-ip>` is
     the node's `ip` in `prod.tfvars`):
     `talosctl --talosconfig "$TC_TMP" -n <node-ip> services`. After a
     rollback this can be normal:
     [Turn kubelet serving certificates back on](#turn-kubelet-serving-certificates-back-on).
   - Node not back: the same command, and `qm terminal <vmid>` on `pve` shows
     its console.
   - Control plane not back, so `kubectl` cannot reach the API:
     [Roll back with the control plane down](#roll-back-with-the-control-plane-down).
   - Not fixable:
     [Roll back kubelet serving certificates](#roll-back-kubelet-serving-certificates).
5. After all three:

```bash
terraform plan -var-file=prod.tfvars
```

   Expect `No changes.` Then [Check metrics-server](checks.md#check-metrics-server),
   and use `logs` and `port-forward` for real:

```bash
kubectl --kubeconfig "$PROD_KC" -n directive-copilot logs deploy/litellm --tail=1
PF_LOG="$(mktemp)"
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot port-forward \
  --address 127.0.0.1 svc/litellm 4000:4000 >"$PF_LOG" &
PF=$!
sleep 5
grep '^Forwarding from 127.0.0.1:4000' "$PF_LOG" &&
  curl -sSf --max-time 10 http://127.0.0.1:4000/health/liveliness; echo
kill "$PF"; rm -f "$PF_LOG"
```

   Expect one log line, the `Forwarding from` line and a reply from `curl` with
   no error. If no `Forwarding from` line appeared within the wait, run the
   block again; after `unable to listen`, free local port 4000 first.

If not: step 4 lists the ways out. A change left in the final plan means a node
was missed: run steps 3 and 4 for it.

### Roll back kubelet serving certificates

When: [Turn on kubelet serving certificates](#turn-on-kubelet-serving-certificates)
cannot be finished, or has to be undone. metrics-server goes first, resources
included: it cannot verify self-signed kubelet certificates, and an unavailable
aggregated API keeps alerting and can hold namespace deletions in
`Terminating`. The app owns no Namespace or PVC. Steps 1 to 3 need the
Kubernetes API; if `kubectl` cannot reach it, start at
[Roll back with the control plane down](#roll-back-with-the-control-plane-down).

1. Merge a PR that leaves `[]` in `argocd/apps/metrics-server/config.yaml` and
   changes nothing else. Wait for ArgoCD's next poll (about 3 minutes), then:

```bash
kubectl --kubeconfig "$PROD_KC" -n argocd get application prod-metrics-server -o jsonpath='{.metadata.finalizers}{"\n"}'
```

   Expect the list to hold `resources-finalizer.argocd.argoproj.io`. If it does
   not, STOP: the delete would leave the resources behind.
2. Delete the Application. Do **not** patch the finalizer away, unlike the
   default in [Retire an app from the set](checks.md#retire-an-app-from-the-set):
   the cascade is the point.

```bash
kubectl --kubeconfig "$PROD_KC" -n argocd delete application prod-metrics-server
kubectl --kubeconfig "$PROD_KC" get apiservice v1beta1.metrics.k8s.io
```

   Expect `NotFound` for the APIService (repeat the second command if the
   cascade is still running), and `prod-metrics-server` still gone after the
   next poll. If it comes back, `[]` is not on `main`.

   If the delete has not returned after a few minutes, or the Application stays
   listed, it is stuck terminating (the exit below is untried here). Ctrl-C
   stops only the waiting, not the deletion. Find out why; the `logs` call
   fails if the controller's node has no serving certificate:

```bash
kubectl --kubeconfig "$PROD_KC" -n argocd get application prod-metrics-server -o jsonpath='{.metadata.deletionTimestamp}{"\n"}{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}'
kubectl --kubeconfig "$PROD_KC" -n argocd get pods
kubectl --kubeconfig "$PROD_KC" -n argocd logs argocd-application-controller-0 --tail=500 | grep prod-metrics-server
```

   An empty first line (no `deletionTimestamp`) means no deletion is under way:
   it is not stuck, STOP and do not run the next block. If
   `argocd-application-controller-0` is not `1/1`, or the output names a cause
   you can fix, fix it: the deletion then finishes by itself. Otherwise delete
   the app's resources yourself, then drop the finalizer. Only here, and only
   after the resources are gone. A terminating object accepts no new finalizer,
   so the set cannot put it back. The block deletes nothing unless the timestamp
   is set.

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)" &&
test -n "$(kubectl --kubeconfig "$PROD_KC" -n argocd get application prod-metrics-server -o jsonpath='{.metadata.deletionTimestamp}')" &&
MS_YAML="$(mktemp)" &&
kustomize build --enable-helm argocd/apps/metrics-server/prod >"$MS_YAML" &&
kubectl --kubeconfig "$PROD_KC" delete --ignore-not-found --timeout=2m -f "$MS_YAML" &&
kubectl --kubeconfig "$PROD_KC" -n argocd patch application prod-metrics-server \
  --type merge -p '{"metadata":{"finalizers":null}}'
rm -f "$MS_YAML"
```

   Then run the second command of this step's first block, with the same Expect.
   `NotFound` from the `patch` means the Application is already gone. If the
   resource delete fails or times out, STOP: the finalizer stays, and the error
   names the resource to look at.
3. Only now revert the patch in `talos.tf` through a PR. Once it is merged, and
   before planning any node:

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" &&
grep -n serverTLSBootstrap talos.tf
```

   Expect nothing printed. A printed line means the pulled `main` still carries
   the patch: STOP and plan nothing. Then run step 3 of
   [Turn on kubelet serving certificates](#turn-on-kubelet-serving-certificates)
   for each node that was applied, workers first. After each, repeat the `Ready`,
   boot ID and `healthz` checks of its step 4 until `Ready` and `healthz` hold,
   and stop if they do not. A changed boot ID is acceptable once they hold (note
   it); the request check does not apply.
4. After the last node, or after the revert merges if no node was applied:

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" &&
terraform plan -var-file=prod.tfvars
```

Expect: `No changes.`

If not: a change left in the plan means a node was missed: run step 3 for it.
For a node that is not back, `qm terminal <vmid>` on `pve` shows its console;
for the control plane,
[Roll back with the control plane down](#roll-back-with-the-control-plane-down).
To try again later:
[Turn kubelet serving certificates back on](#turn-kubelet-serving-certificates-back-on).

### Roll back with the control plane down

When: the control plane node does not come back during
[Turn on kubelet serving certificates](#turn-on-kubelet-serving-certificates) or
its rollback, so `kubectl` fails. The usual steps need the Kubernetes API, and
the `kubectl ... &&` chain in the rollout's step 3 stops before the plan. **None
of this has been tried on a live node**; the provider and Talos behaviour here
is read from source. Apply no other node, and run no untargeted prod apply:
once the revert merges, it pushes to every node that differs. `cp1` is the
control plane's key in `prod.tfvars`; `<vmid>` and `<node-ip>` are its `vmid`
and `ip` there.

1. On `pve`:

```bash
qm status <vmid>
qm terminal <vmid>
```

   If `stopped`, run `qm start <vmid>` first. Ctrl-O leaves the console. If the
   node comes back and `kubectl get nodes` answers, use
   [Roll back kubelet serving certificates](#roll-back-kubelet-serving-certificates)
   instead.
2. On the workstation, check that the Talos API answers.
   [Fetch the talosconfig](access.md#fetch-the-talosconfig) (it comes from local
   state; its `health` line may stall or fail now), then:

```bash
test -s "${TC_TMP:?}" && echo 'talosconfig is not empty'
talosctl --talosconfig "$TC_TMP" -e <node-ip> -n <node-ip> services
talosctl --talosconfig "$TC_TMP" -e <node-ip> -n <node-ip> logs kubelet --tail 50
```

   Expect the `not empty` line and a reply. `apid` serves it, with no need for
   the Kubernetes API. Power-cycle only if all three hold: that line printed;
   the commands fail with a connection timeout or `connection refused`; and you
   have checked the console (`qm terminal <vmid>`) and found nothing to fix
   there. Any other error is not a reason to power-cycle: STOP and fix it. On
   `pve`, `qm stop <vmid> && qm start <vmid>` (a hard power-off of the only etcd
   member), then wait a few minutes and repeat. Still timing out or refused:
   STOP, Terraform cannot reach the node either. There is no documented way to
   rebuild a live prod. [rebuild.md](../rebuild.md)'s Talos steps assume no VMs
   and no state: do not run their `cp` lines, which would overwrite
   `prod.tfvars`, a file with no backup. Leave the VMs, disks and Terraform
   state untouched, and plan the rebuild separately. Do not destroy or
   `-replace` the VM to get unstuck: its disk holds etcd, and this repo has no
   etcd backup.
3. Merge the PR that reverts the patch in `talos.tf`, if it is not merged yet;
   that PR leaves `argocd/apps/metrics-server/config.yaml` alone. Then:

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" &&
! grep -n serverTLSBootstrap talos.tf &&
terraform plan -var-file=prod.tfvars -target='talos_machine_configuration_apply.node["cp1"]'
```

   The `grep` must print nothing. A printed line means the pulled `main` still
   carries the patch; the block then plans nothing: STOP. Expect
   `0 to add, 1 to change, 0 to destroy` and no VM resource. The plan
   refreshes the VMs through Proxmox and does not contact Talos. Then apply,
   answering `yes` only if it shows the same:

```bash
terraform apply -var-file=prod.tfvars -target='talos_machine_configuration_apply.node["cp1"]'
```

   The apply goes to the node's Talos API and retries for up to 10 minutes
   before it errors.

   `No changes.` instead means state already holds the reverted config (the
   patched apply ended in an error and was not recorded, or the revert was
   applied), though the node may differ. To send the reverted config anyway:

```bash
terraform apply -var-file=prod.tfvars -target='talos_machine_configuration_apply.node["cp1"]' \
  -replace='talos_machine_configuration_apply.node["cp1"]'
```

   Answer `yes` only to `1 to add, 0 to change, 1 to destroy` where the one
   resource is `talos_machine_configuration_apply.node["cp1"]`. Destroying that
   resource does nothing to the node, since `talos.tf` sets no `on_destroy`. A VM
   resource in the plan is a stop.

   A failed plain apply keeps the old state and may be run again. A failed
   `-replace` apply leaves the resource out of state, so the next plan shows
   `1 to add, 0 to change, 0 to destroy`. With
   `talos_machine_configuration_apply.node["cp1"]` as the only resource, that is
   expected: repeat step 2, then run the plain `-target` apply above (without
   `-replace`) and answer `yes` to that plan.
4. Wait a few minutes, then:

```bash
kubectl --kubeconfig "$PROD_KC" get nodes
kubectl --kubeconfig "$PROD_KC" get --raw /api/v1/nodes/talos-prod-cp1/proxy/healthz; echo
```

Expect: three nodes `Ready` and `ok`. Then run
[Roll back kubelet serving certificates](#roll-back-kubelet-serving-certificates)
from the first step not yet done. At its step 3 the revert is already merged:
apply only the workers that still have the patch; `cp1` is done.

If not: repeat step 2 to see what the node is waiting for.

### Turn kubelet serving certificates back on

When: after
[Roll back kubelet serving certificates](#roll-back-kubelet-serving-certificates)
has finished (its final plan shows `No changes.`), to try again. Untried.

1. On a new branch, restore both things the rollback removed, in one PR: the
   list entry in `argocd/apps/metrics-server/config.yaml` in place of `[]`, and
   the `KubeletConfig` patch in `talos.tf`. This shows the commits that removed
   them, newest first, to `git revert` or to copy from:

```bash
git checkout main && git pull &&
cd "$(git rev-parse --show-toplevel)" &&
git log -p -- argocd/apps/metrics-server/config.yaml terraform/environments/prod/talos.tf
```

2. Run [Turn on kubelet serving certificates](#turn-on-kubelet-serving-certificates)
   from step 1 on that PR, despite its "once". Its note about reading the entry
   from the PR does not apply: the entry is on `main`.

Expect: as in that entry, except its step 4's request check. A node signed
before may file no new request: from source, a kubelet restart removes only the
self-signed `kubelet.crt` and `kubelet.key`, and the kubelet reuses a signed
certificate that still matches the node until rotation is due. A listed request
may be an old one: read its age. Pass such a node on `Ready`, the boot ID and
`ok`, provided this returns CPU and memory figures for it (allow a minute) and
the metrics-server log ([Check metrics-server](checks.md#check-metrics-server))
shows no `x509` error for it:

```bash
kubectl --kubeconfig "$PROD_KC" top node talos-prod-<key>
```

If not: that entry's "If not".

## Playbooks

Run from `ansible/` with `-e @secret.yaml --ask-vault-pass`. The default
inventory is `inventories/dev`; `shared` and `prod` runs need `-i`.

| Playbook              | Inventory flag                                | Required `-e` vars                                                       | When                                                         |
| --------------------- | --------------------------------------------- | ------------------------------------------------------------------------ | ------------------------------------------------------------ |
| `site.yaml`           | default (dev)                                 | none                                                                     | build the kubeadm cluster: OS prep, control plane, join      |
| `cluster_init.yaml`   | default (dev)                                 | none                                                                     | redo control-plane init after a reset                        |
| `join_workers.yaml`   | default (dev)                                 | none                                                                     | add workers, always with `cluster_init.yaml` in one run      |
| `argocd-prod.yaml`    | none (runs on localhost)                      | `prod_kubeconfig=<mode 600 file>`                                        | install or re-run ArgoCD on prod                             |
| `dev_register.yaml`   | `-i inventories/shared -i inventories/dev`    | `vault_token=<root>`                                                     | register dev with the prod hub; after any dev rebuild        |
| `coredns_hosts.yaml`  | default (dev)                                 | none                                                                     | pin `vault.mgryn.cc` in CoreDNS; after every kubeadm upgrade|
| `nfs_server.yaml`     | `-i inventories/shared`                       | none                                                                     | provision `nfs-01`, before `nfs_setup.yaml`                  |
| `nfs_setup.yaml`      | default (dev)                                 | none                                                                     | `nfs-common` on the dev nodes, after `nfs_server.yaml`       |
| `vault.yaml`          | `-i inventories/shared` | none for install; seed, configure dev and configure prod each take their own set of `vault_seed`, `vault_configure`, `vault_token`, `vault_k8s_cluster_names`, `vault_prod_kubeconfig` (see [Vault playbook](#vault-playbook)) | install, seed, configure `vault-02` |
| `lan_services.yaml`   | `-i inventories/shared`                       | none; `--limit <service>` for one                                        | the LAN LXCs, see [LAN services](#lan-services)              |
| `support_tools.yaml`  | default (dev)                                 | none; `support_tools_enabled: true` in `group_vars/all.yaml`             | kubectl aliases and helpers on the control plane             |
| `workstation.yaml`    | default (dev)                                 | none                                                                     | toolchain on `claude-code-01`                                |

Order for a full rebuild is in [rebuild.md](../rebuild.md). Each block below:
Expect is the end of the play recap with `failed=0`; If not, re-run with `-v`
and read the failing task, or see the role named in the play.

### Build the kubeadm cluster

When: first build of dev, or after Terraform recreated the VMs. `site.yaml`
runs OS prep, control plane init and the worker join in one invocation.

```bash
ansible-playbook playbooks/site.yaml -e @secret.yaml --ask-vault-pass
```

Expect: `failed=0` on every host. If not: [rebuild.md](../rebuild.md) step
"kubeadm cluster".

### Re-run control-plane init and the worker join

When: control plane reset, or new workers. The join command exists only for
the length of one run (`set_fact` in the control-plane play), so
`join_workers.yaml` alone always fails: pass both playbooks to one invocation.

```bash
ansible-playbook playbooks/cluster_init.yaml playbooks/join_workers.yaml \
  -e @secret.yaml --ask-vault-pass
```

Expect: `failed=0`; workers show `Ready` in `kubectl get nodes`. If not: see
[checks.md](checks.md).

### Register dev with the prod hub

When: after any dev rebuild (a new cluster has a new CA and token, so the
old ones in Vault are stale), and once when dev first becomes a spoke. It
creates the `argocd-manager` ServiceAccount (bound to `cluster-admin`, with
a long-lived token Secret) in `kube-system` on dev, and writes `server`,
`bearerToken` and `caData` to `kv-prod/argocd/clusters/dev`. Re-running
replaces a stale token and changes nothing when the values match.

Run it BEFORE merging the PR that adds the `clusters-dev` Secret: the
playbook does not depend on the merge, and that removes the error window.
If it runs after the merge, `clusters-dev` shows a `ComparisonError`
between the merge and the first run while Vault holds no fields; that is
expected. Deleting the cluster Secret by hand will not stick, since
`clusters-dev` has selfHeal.

Gate, before running: a sealed Vault looks healthy but the play fails at its
preflight, so run `vault status`
([Is Vault up and unsealed](checks.md#is-vault-up-and-unsealed)). Note prod
`cp1`'s memory in Proxmox; the hub controller starts caching dev once the
cluster is registered, so compare it before and after against the baseline
([Memory, VMs and thin pool](checks.md#memory-vms-and-thin-pool)).

```bash
ansible-playbook -i inventories/shared -i inventories/dev playbooks/dev_register.yaml \
  -e @secret.yaml --ask-vault-pass -e vault_token=<root>
```

A Vault write does not change the git revision, and the repo-server caches
the AVP render by revision, so the hub keeps serving the old render (empty,
or the stale token) until it is refreshed. After the play, log in per
[Log in to the ArgoCD CLI](access.md#log-in-to-the-argocd-cli) and
hard-refresh:

```bash
argocd app get clusters-dev --hard-refresh --grpc-web
argocd cluster list --grpc-web
```

Expect: `failed=0`; `clusters-dev` Synced and Healthy after the hard
refresh; `dev` listed as `Unknown` with "Cluster has no applications and
is not being monitored" (normal: ArgoCD connects to a cluster only once
an Application targets it, so `Successful` and a version appear after the
first dev app syncs, and a bad token is first noticed then). `cp1` memory
should not climb past the baseline; if it climbs toward its ceiling, raise
`cp1` memory in the gitignored `prod.tfvars`, apply, then `qm reboot 3101`
([Resize a node](#resize-a-node)).

If not: `Vault answered 503` is sealed, unseal it by hand; a token Secret
that stays empty means the token controller is not running on dev.

### Deploy ArgoCD to prod

When: first prod bootstrap, or to re-run after the platform PR merges (the
Ingress `letsencrypt-prod` annotation comes from this playbook). It runs on the
operator's workstation against the cluster API and needs Helm and the python
`kubernetes` package locally. The kubeconfig comes from Terraform into a
mode 600 temp file, never kept on disk. `PROD_TMP` here is that temp file,
not the README-convention `$PROD_KC` path. The play does not apply
`argocd/base/projects.yaml` or the app-of-apps; apply those by hand
afterwards.

```bash
PROD_TMP="$(mktemp)"
( cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" && terraform output -raw kubeconfig ) > "$PROD_TMP"
ansible-playbook playbooks/argocd-prod.yaml -e @secret.yaml \
  -e prod_kubeconfig="$PROD_TMP" --ask-vault-pass
kubectl --kubeconfig "$PROD_TMP" -n argocd get pods
rm "$PROD_TMP"
```

Expect: pods `Running` or `Completed`, `repo-server` not in `Init`. If not:
the play fails fast without `prod_kubeconfig`, a missing file, Helm or the
python package; [rebuild.md](../rebuild.md) "Bootstrap the prod hub".

Re-run it after a change to the AVP plugin ConfigMap in
`ansible/roles/argocd/defaults/main.yaml` (the `discover` and `generate`
commands), with the command above. Then check that `repo-server` restarted
(`kubectl --kubeconfig "$PROD_TMP" -n argocd get pods`, look at its age) and
that prod's AVP apps (`monitoring-secrets`, `pve-exporter`,
`cert-manager-issuers`) stay `Synced`; see [ArgoCD](checks.md#argocd).
Watch prod `alerts` and `nfs` too: their paths sit beside a `config.yaml`,
so the plugin's discovery claims them and they move from Argo's own
kustomize to the sidecar with this re-run; they should stay `Synced` with
no diff. Dev's copy of the role may be re-run too, but it is optional; if
it is, dev `nfs` moves the same way, so check it as well.

### Pin names in CoreDNS

When: after every kubeadm upgrade (it can rewrite the ConfigMap), and once
when `vault.mgryn.cc` or `prometheus.mgryn.cc` is first needed in-cluster.

```bash
ansible-playbook playbooks/coredns_hosts.yaml -e @secret.yaml --ask-vault-pass
kubectl --kubeconfig "$DEV_KC" run -it --rm dnscheck --image=busybox:1.36 --restart=Never -- nslookup vault.mgryn.cc
kubectl --kubeconfig "$DEV_KC" run -it --rm dnscheck --image=busybox:1.36 --restart=Never -- nslookup prometheus.mgryn.cc
```

Expect: the first lookup answers `$VAULT_IP`; the second answers the two
prod workers, `$PROD_W1_IP` and `$PROD_W2_IP`. If not: re-run the playbook; check
`coredns_hosts_entries` in the role.

### Provision NFS

When: build or repair `nfs-01`. Server first: the client role's `showmount`
check reports the server unreachable until it is exported. `nfs-01` must be in
`host_ips` and `proxmox_vm_ids` in `secret.yaml`, with `nfs_server_ip` set.

```bash
ansible-playbook -i inventories/shared playbooks/nfs_server.yaml -e @secret.yaml --ask-vault-pass
ansible-playbook playbooks/nfs_setup.yaml -e @secret.yaml --ask-vault-pass
```

Expect: `failed=0` on both; `showmount -e` on a node lists the exports. If not:
the server refuses to mount over a non-empty directory and will not start until
all three disks are mounted ([checks.md](checks.md) NFS).

### Install support tools and the workstation

When: `support_tools.yaml` needs `support_tools_enabled: true` in
`group_vars/all.yaml`. `workstation.yaml` needs `claude-code-01` in `host_ips`
and `proxmox_vm_ids` in `secret.yaml`; the Claude login stays interactive.

```bash
ansible-playbook playbooks/support_tools.yaml -e @secret.yaml --ask-vault-pass
ansible-playbook playbooks/workstation.yaml -e @secret.yaml --ask-vault-pass
```

Expect: `failed=0`. If not: read the failing task; no secret is stored for the
Claude login.

## Vault playbook

`vault.yaml` targets the `vault` group (`vault-02`), which lives in
`inventories/shared`. Its jobs differ in inventory and variables. Where a
command needs the root token, read it without echo so it stays out of shell
history (`<root token>` in the older docs). Each block below prompts for it
and unsets it, so blocks run independently.

### Install and TLS

When: first build of `vault-02`, or to renew config and TLS. Install the
collections first on a new workstation.

```bash
ansible-galaxy collection install -r requirements.yml
ansible-playbook -i inventories/shared playbooks/vault.yaml -e @secret.yaml --ask-vault-pass
```

Expect: `failed=0`. If not: `vault status` on `vault-02` (a restart seals it);
[checks.md](checks.md).

### Seed

When: fill `kv-dev/` and `kv-prod/` from the `vault_kv` block of
`ansible/secret.yaml`, with `vault_configure` left false (the prod-only seed).
`VAULT_TOKEN` is the root token. The play also re-runs install, TLS and
service tasks, which are idempotent, but a service restart seals Vault.

```bash
printf 'Vault token: '; read -rs VAULT_TOKEN; echo
ansible-playbook -i inventories/shared playbooks/vault.yaml \
  -e @secret.yaml --ask-vault-pass -e vault_seed=true \
  -e vault_token="$VAULT_TOKEN"
unset VAULT_TOKEN
```

Expect: `failed=0`; `vault status` on `vault-02` still unsealed. If not:
unseal, see [access.md](access.md) and [checks.md](checks.md).

### Configure dev

When: first build or after a Vault rebuild, to create the KV mounts and
seed them for dev. Dev has no Vault Kubernetes auth of its own (AVP runs on
the hub and reads `kv-dev` through prod's auth) and no entry in
`vault_k8s_clusters`; `vault_configure_k8s_auth=false` skips Kubernetes
auth altogether, which a run without a prod kubeconfig needs. This also
seeds.

```bash
printf 'Vault token: '; read -rs VAULT_TOKEN; echo
ansible-playbook -i inventories/shared playbooks/vault.yaml \
  -e @secret.yaml --ask-vault-pass -e vault_configure=true -e vault_seed=true \
  -e vault_configure_k8s_auth=false -e vault_token="$VAULT_TOKEN"
unset VAULT_TOKEN
```

Expect: `failed=0`; placeholder Applications leave `Unknown` on Argo's next
poll. If not: `vault status` on `vault-02` (sealed), then
[checks.md](checks.md).

### Configure prod

When: after prod's `argocd-config` is `Synced` (it creates the `vault-auth`
ServiceAccount and Secret). Prod has no SSH: its reviewer JWT and CA come from
the kubeconfig on the operator's workstation, so `inventories/shared` alone
suffices. The block fetches a fresh mode 600 kubeconfig from Terraform and
removes it afterwards.

```bash
PROD_TMP="$(mktemp)"
( cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" && terraform output -raw kubeconfig ) > "$PROD_TMP"
printf 'Vault token: '; read -rs VAULT_TOKEN; echo
ansible-playbook -i inventories/shared playbooks/vault.yaml \
  -e @secret.yaml --ask-vault-pass -e vault_configure=true \
  -e vault_token="$VAULT_TOKEN" \
  -e '{"vault_k8s_cluster_names":["prod"]}' \
  -e vault_prod_kubeconfig="$PROD_TMP"
unset VAULT_TOKEN
rm "$PROD_TMP"
```

Expect: `vault read auth/kubernetes-prod/config` on `vault-02` shows
`kubernetes_host https://$PROD_CP1_IP:6443`. If not: [checks.md](checks.md).

### Widen prod's policy to read kv-dev

When: `extra_kv_mounts` for prod changed in `roles/vault/defaults/main.yaml`
(the hub's ArgoCD renders dev apps, so `argocd-read-prod` also reads
`kv-dev/`). Re-run [Configure prod](#configure-prod) as written; it rewrites
the policy. Dev's `argocd-read` is untouched. Then check on `vault-02`, with
a short-lived token carrying only the prod policy; the token never prints a
secret value.

```bash
export VAULT_ADDR=https://${VAULT_IP:?}:8200
printf 'Vault token: '; read -rs VAULT_TOKEN; echo; export VAULT_TOKEN
vault policy read argocd-read-prod
PROD_ROLE_TOKEN="$(vault token create -policy=argocd-read-prod -ttl=5m -field=token)"
VAULT_TOKEN="$PROD_ROLE_TOKEN" vault kv list kv-dev/monitoring
VAULT_TOKEN="$PROD_ROLE_TOKEN" vault kv list kv-prod/monitoring
unset VAULT_TOKEN PROD_ROLE_TOKEN
```

Expect: the policy names `kv-prod/` and `kv-dev/` data and metadata paths,
and both `kv list` calls print names. The token check proves the policy only, not
the Kubernetes-auth login; the real proof is an Argo sync of a `kv-dev` app on
prod (any `dev-*` app). If not: `permission denied` on
`kv-dev` means the policy was not rewritten; re-run configure prod and
check the play for `Write the policy for prod`.

### Seed the remote-write credential

When: on a rebuild, before prod's `monitoring-secrets` first syncs. That Application renders the Secret
`prometheus-basic-auth` from
`<path:kv-prod/data/monitoring/remote-write#htpasswd>` as soon as the
Secret is on `main`; a missing field fails AVP for the whole app: sync
status `Unknown` with a `ComparisonError`, health still `Healthy`, and the
Grafana and Alertmanager Secrets frozen. `kv-dev/monitoring/remote-write`
holds the plain pair for dev's sender.

Generate the bcrypt line on the operator's workstation with the `argocd`
CLI (`argocd account bcrypt` runs locally and needs no login; it emits
`$2a$`, which ingress-nginx accepts), with the password read without echo:

```bash
printf 'remote-write password: '; read -rs RW_PASS; echo
printf '%s:%s' dev-remote-write "$(argocd account bcrypt --password "$RW_PASS")"; echo
unset RW_PASS
ansible-vault edit secret.yaml
```

In the editor, under `vault_kv`, set `kv-dev` `monitoring/remote-write`
(`username: dev-remote-write`, `password`: the same password) and `kv-prod`
`monitoring/remote-write` (`htpasswd`: the printed line); the shapes are in
`secret.yaml.example`. Then run [Seed](#seed) as written, and check on
`vault-02` without printing the values:

```bash
export VAULT_ADDR=https://${VAULT_IP:?}:8200
printf 'Vault token: '; read -rs VAULT_TOKEN; echo; export VAULT_TOKEN
vault kv get -field=htpasswd kv-prod/monitoring/remote-write | cut -c1-20
vault kv get -field=username kv-dev/monitoring/remote-write
unset VAULT_TOKEN
```

Expect: `dev-remote-write:$2y` (the start of the bcrypt line) and
`dev-remote-write`. If not: `No value found` means the seed did not include
the path; check the indentation under `vault_kv` and re-run the seed.

## LAN services

`lan_services.yaml` builds the LAN LXCs from `inventories/shared`, in
dependency order: Pi-hole, Traefik, Gatus, Orangutan, Glance. A bootstrap play
first installs Python and requires `1.1.1.1` as the first resolver on each
container; it always applies, even with `--limit`.

### Apply all LAN services

When: first build, or a change that touches several roles.

```bash
ansible-playbook -i inventories/shared playbooks/lan_services.yaml -e @secret.yaml --ask-vault-pass
```

Expect: `failed=0` for every container. If not: the resolver check fails when
the first nameserver is not `1.1.1.1`; fix `resolv.conf` on that LXC (never
Pi-hole first).

### Apply one LAN service

When: change one service. `<service>` is a host in `inventories/shared`:
`pihole`, `traefik`, `gatus`, `orangutan` or `glance`.

```bash
ansible-playbook -i inventories/shared playbooks/lan_services.yaml \
  -e @secret.yaml --ask-vault-pass --limit <service>
```

Expect: `failed=0` for the bootstrap and that service's play. If not: see the
service's role under `ansible/roles/`.

## Static checks

When: before every commit and in review; none touches the cluster. Run from
the repo root unless the comment says otherwise. `<role-or-playbook>` and
`<app>` are paths under `ansible/` and `argocd/apps/`. `--syntax-check` and
`ansible-lint` read `secret.yaml`, so they run on the operator's workstation.

```bash
(cd terraform/environments/dev && terraform fmt -check && terraform validate)
(cd ansible && ansible-lint <role-or-playbook>)
(cd ansible && ansible-playbook playbooks/site.yaml --syntax-check -e @secret.yaml --ask-vault-pass)
kustomize build --enable-helm argocd/apps/<app>/<env>
pre-commit run --all-files
scripts/check-manifests.sh
scripts/check-appsets.sh
bash scripts/tests/check-appsets.test.sh
scripts/check-runbooks.sh
```

Expect: each exits 0. If not: fix what it names; never bypass a hook with
`--no-verify`. Charts are rendered by the kustomization's `helmCharts:`,
so `kustomize build` needs `--enable-helm`; without it a dir with
`helmCharts:` fails.

`scripts/check-appsets.sh` (also run by `check-manifests.sh`) needs bash 4 or
later, for `declare -A`. CI is Linux and unaffected; on macOS the system bash
is 3.2, so run it under a newer one: `brew install bash`, then
`/opt/homebrew/bin/bash scripts/check-appsets.sh`. The ApplicationSet
checks Argo itself must accept are in
[Verify the ApplicationSet](checks.md#verify-the-applicationset).
