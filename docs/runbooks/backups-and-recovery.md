# Backups and recovery

Conventions (`$DEV_KC`, `$PROD_KC`, Vault address and token handling) are in
[README.md](README.md). Run from the operator's workstation unless a block
says it runs on a host. Nothing here prints a secret value.

Almost nothing is backed up off the machine. Vault snapshots and
directive-copilot's nightly dumps land on `nfs-01`, which is on the same SSD
as everything else, so they cover a bad change or deleted data, not a lost
disk.

Sections: [Vault snapshots](#vault-snapshots),
[Restore Vault](#restore-vault), [What has no backup](#what-has-no-backup),
[Clean up retained nfs-prod volumes](#clean-up-retained-nfs-prod-volumes),
[Dump jobboard's database](#dump-jobboards-database),
[Restore jobboard's database on dev](#restore-jobboards-database-on-dev),
[Restore jobboard's database into prod](#restore-jobboards-database-into-prod),
[Flip jobs.mgryn.cc to prod](#flip-jobsmgryncc-to-prod),
[Dump directive-copilot's database](#dump-directive-copilots-database),
[Restore directive-copilot's database](#restore-directive-copilots-database),
[Rebuild pointers](#rebuild-pointers).

## Vault snapshots

### Check the snapshot job

When: before an upgrade, or weekly. A systemd timer on `vault-02`
(`vault-snapshot.timer`, `OnCalendar=daily`, up to 15 minutes of random
delay) runs `vault-snapshot.service`, which saves
`vault-<UTC timestamp>.snap` to the `backups` share and keeps the newest 14.
The share is `/srv/nfs/backups` on `nfs-01`, mounted at
`/mnt/vault-backups` on `vault-02`. Run on `vault-02`.

```bash
systemctl list-timers vault-snapshot.timer
ls -l --time-style=long-iso /mnt/vault-backups | tail -n 3
```

Expect: the newest `.snap` is from the last day or so and the timer has a
next run.

If not: `systemctl status vault-snapshot.service` and
`journalctl -u vault-snapshot.service`. The script refuses to write when the
share is not mounted, so a missing mount means no snapshots, not an error
anywhere else. More in [checks.md](checks.md).

## Restore Vault

### Restore a raft snapshot

When: a bad Vault upgrade, a deleted or overwritten secret, or a
`vault-02` rebuilt on its own while `nfs-01` and its snapshots survive. Not
after a lost SSD, which takes the snapshots with it: rebuild Vault fresh
and re-seed it ([Seed](playbooks-and-terraform.md#seed)).

Warning: this overwrites all of Vault's current data with the snapshot's.
Anything written after the snapshot is gone. Check first which file you are
restoring and that it is the one you want:

```bash
ls -l --time-style=long-iso /mnt/vault-backups
```

Token sequence (rebuild.md gives the restore command but no token step; the
Vault API needs an authenticated token for any request, so the prompt below
is this runbook's addition):

1. Fresh `vault-02`: `vault operator init` and `vault operator unseal`
   produce a new unseal key and root token. The restore command needs a
   token valid now: enter that new root token at the prompt. Already-running
   Vault being rolled back: enter its current root token.
2. The restore replaces the store with the snapshot's. From then on only the
   ORIGINAL unseal key and ORIGINAL root token (the ones recorded when the
   snapshot's data was written) work; the new ones are void.

Run on `vault-02`; `<file>` is a name from the listing above.

```bash
export VAULT_ADDR=https://${VAULT_IP:?}:8200
printf 'Vault token: '; read -rs VAULT_TOKEN; echo; export VAULT_TOKEN   # current root token, before the restore
vault operator raft snapshot restore -force /mnt/vault-backups/<file>
unset VAULT_TOKEN
```

Expect: no error. Then unseal with the original unseal key, log in with the
original root token, and run `vault status`.

If not: a permission or token error on the restore means the token entered
is not valid in the store as it stands now (on a fresh init, use the new
root token from that init). After a successful restore, a rejected unseal
key or token means you are using the new ones instead of the originals.
`Sealed true` after the restore is normal until the original key is used.
Without the original key and token the snapshot cannot be used. The full
procedure is in
[rebuild.md](../rebuild.md#restoring-vault-from-a-snapshot); apps recover on
Argo's next poll once Vault is unsealed.

## What has no backup

These exist only on the operator's workstation or in a password manager.
Losing one is not recoverable from git or from the cluster.

| Item | Why it matters |
| ---- | -------------- |
| `*.tfvars` (`dev.tfvars`, `shared.tfvars`, `prod.tfvars`) | Proxmox API token and cloud-init password. Recreate from the committed `.example` files and refill the secrets. |
| The ansible-vault password | Unlocks `ansible/secret.yaml`, the only record of every host address and vmid. Without it the file is unrecoverable. Keep it in a password manager. |
| `~/.homelab-ca/` (private CA key) | Signs Vault's TLS certificate. Regenerable: re-run the vault role and refresh the `vault-ca` ConfigMap. No data is lost. |
| `terraform/environments/prod/terraform.tfstate` | Holds the Talos PKI and the kubeconfig. Lost state means rebuilding the prod cluster. |
| The Vault unseal key and root token | Without them an existing Vault stays sealed and no snapshot can be restored. A lost disk needs neither: a rebuild initialises Vault fresh and re-seeds it from `secret.yaml`. |

Everything on `nfs-01` is lost with the SSD, Vault's snapshots and
directive-copilot's dumps included; only copies taken off the box survive
([Check the off-box set](#check-the-off-box-set)). Details and the full
tables:
[rebuild.md](../rebuild.md#4-files-that-live-only-on-the-workstation) and
[rebuild.md](../rebuild.md#what-is-destroyed-and-not-backed-up).

## Clean up retained nfs-prod volumes

When: a prod PVC was deleted and its data is no longer wanted. The
`nfs-prod` StorageClass has `reclaimPolicy: Retain` and
`archiveOnDelete: "true"`: deleting a PVC leaves the PV `Released` and its
data directory under `/srv/nfs/prod` on `nfs-01`. Nothing deletes them.

Warning: this destroys the PV object and, on `nfs-01`, the data directory.
Check first that nothing wants the data. From the repo root, list the PVs;
look for `STATUS` `Released` and read the `CLAIM` column to confirm it is the
deleted PVC's:

```bash
KC_TMP="$(mktemp)"
( cd "$(git rev-parse --show-toplevel)/terraform/environments/prod" && terraform output -raw kubeconfig ) > "$KC_TMP"
kubectl --kubeconfig "$KC_TMP" get pv | grep -E '^NAME|Released'
echo "kubeconfig is at $KC_TMP"
```

Then delete the PV, with `<pv-name>` from that list and the same
kubeconfig path, and `rm` the file when done:

```bash
kubectl --kubeconfig <kubeconfig-path> delete pv <pv-name>
rm <kubeconfig-path>
```

Then remove its directory under `/srv/nfs/prod` on `nfs-01` (SSH in as in
[access.md](access.md)); list first and match the directory to the PV.

```bash
ls -l /srv/nfs/prod
```

Expect: typically one directory per PV, named for the namespace, PVC and PV
by the provisioner's default naming (not set in this repo). Remove
only the one that matches with `sudo rm -r /srv/nfs/prod/<directory>`.

If not: a PV that is `Bound` is in use; do not delete it. A PV listed as
`Released` whose directory is missing needs no further action. Source:
[rebuild.md](../rebuild.md) step 18, "Cleaning up retained volumes".

## Dump jobboard's database

When: before anything that can lose prod's volumes (a prod rebuild, the SSD
rebuild), and routinely after the flip, since prod takes writes. The rows
exist only in prod's Postgres. Run from the job-board repo (`~/job-board`):

```bash
DUMP=jobboard-prod-$(date +%F).dump
KUBECONFIG="${PROD_KC:?}" tools/db-backup.sh dump "$DUMP"
```

Dev is staging; dump it with `KUBECONFIG="${DEV_KC:?}"` only if its rows
matter.

The script runs `pg_dump` in the `postgres` StatefulSet's pod (default
`kubectl -n jobboard exec -i statefulset/postgres --`, so name the cluster
as shown), checksums the copy and validates it with `pg_restore -l`. Copy
the file off the workstation, then on each machine holding a copy:

```bash
sha256sum "$DUMP"
pg_restore --list "$DUMP" >/dev/null; echo "pg_restore rc=$?"
```

Expect: the same digest everywhere and `pg_restore rc=0`. If not: the copy
is bad; take another before you destroy anything.

To prove a dump restores, load it into job-board's local compose database
(docker on the workstation, after `docker compose up -d postgres`), never
into the live pod:

```bash
JOBBOARD_PG_EXEC="docker compose exec -T postgres" tools/db-backup.sh restore "$DUMP" --yes
```

Do not set `KUBECONFIG` for that command: it would restore over a live
cluster.

## Restore jobboard's database on dev

Dev is destroyed ([ADR 0034](../decisions/0034-dev-destroyed-prod-grown.md)):
[Rebuild dev](playbooks-and-terraform.md#rebuild-dev) first.

### Hold dev-jobboard still

When: before copying an old Postgres data directory into a new PVC (order
in [rebuild.md](../rebuild.md#the-new-cluster-starts-with-empty-volumes)).
Hand-editing the generated `dev-jobboard` Application is not enough: the
`apps` ApplicationSet owns it and reverts the edit within seconds, and
selfHeal then scales Postgres back up mid-copy. Stop the ApplicationSet
controller first, not the application controller, so every other prod app
keeps self-healing. `$PROD_KC` is the prod kubeconfig
([Kubeconfigs](access.md#kubeconfigs)); the `argocd` CLI is logged in
([Log in to the ArgoCD CLI](access.md#log-in-to-the-argocd-cli)).

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n argocd scale deploy/argocd-applicationset-controller --replicas=0
argocd app set dev-jobboard --sync-policy none --grpc-web
kubectl --kubeconfig "$PROD_KC" -n argocd get application dev-jobboard -o jsonpath='{.spec.syncPolicy.automated}'
```

Expect: the first command prints `deployment.apps/argocd-applicationset-controller scaled`;
`argocd app set` prints nothing on success, and the last command prints
nothing (no automated policy). While the controller
is at 0 every other generated app keeps self-healing, but changes to config
entries or the set's template are not processed and generated Applications
are not updated.

Do the restore with the app scaled to zero for its whole length. Then
release the set:

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n argocd scale deploy/argocd-applicationset-controller --replicas=1
kubectl --kubeconfig "$PROD_KC" -n argocd get deploy argocd-applicationset-controller
```

Expect: `1/1` ready, and within a minute `argocd app get dev-jobboard`
shows the automated sync policy (prune and self-heal) back, restored by the
set. Scaling the controller back to 1 is the last step; do not skip it, or no
generated Application is ever updated again.

If not: `0/1` after a minute, describe the Deployment's pods; the sync
policy still `none` means the controller is not running.

## Restore jobboard's database into prod

### Restore the dump into prod-jobboard

When: first start of `prod-jobboard` (its Postgres is empty), or a prod
rebuild. For the first cutover the data is the dump of 2026-10-09
(`jobboard-dev-2026-10-09.dump`): 76,425,607 bytes, sha256
`d4922fc872ebe7c808f861eb53802215234b36f034a036eb5b5749f610f6903b`; keep
every copy of it until the SSD drill. For a rebuild use the newest prod dump
([Dump jobboard's database](#dump-jobboards-database)) and its own digest,
since the 2026-10-11 dump loses every row written since the flip. `restore` runs `pg_restore --clean
--if-exists --no-owner --single-transaction`, so it is safe over a database
the app has already migrated, and a failure rolls back whole.

Gate: `prod-nfs-provisioner` Healthy, Vault unsealed, the
[seed check](checks.md#check-the-prod-jobboard-seed) all `present`, and
`prod-jobboard` generated with its Postgres PVC `Bound`
(`kubectl --kubeconfig "$PROD_KC" -n jobboard get pvc`). Read the memory of
both prod workers and `cp1` before and after the first sync
([Memory, VMs and thin pool](checks.md#memory-vms-and-thin-pool)); `cp1`
sits at 80% of 4 GiB.

Hold `prod-jobboard` the way
[Hold dev-jobboard still](#hold-dev-jobboard-still) does (stop the
ApplicationSet controller, not the application controller), with
`prod-jobboard` for `dev-jobboard`, and scale only the app to zero; Postgres
must stay up:

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n argocd scale deploy/argocd-applicationset-controller --replicas=0
argocd app set prod-jobboard --sync-policy none --grpc-web
kubectl --kubeconfig "$PROD_KC" -n jobboard scale deploy/jobboard --replicas=0
kubectl --kubeconfig "$PROD_KC" -n jobboard rollout status sts/postgres
kubectl --kubeconfig "$PROD_KC" -n argocd get application prod-jobboard -o jsonpath='{.spec.syncPolicy.automated}'
```

Expect the last command to print nothing (no automated policy).

Then, from the job-board repo (`~/job-board`) on the machine holding the
dump:

```bash
DUMP=~/jobboard-dev-2026-10-09.dump   # or the newest prod dump
sha256sum "$DUMP"
pg_restore --list "$DUMP" >/dev/null; echo "pg_restore rc=$?"
KUBECONFIG="${PROD_KC:?}" tools/db-backup.sh restore "$DUMP" --yes
```

Expect: the digest above, `pg_restore rc=0` (a local `pg_restore` older than the dump's Postgres 17
fails with `unsupported version (1.16)`; that is the tool, not the dump), and `restored <the file>
into jobboard`. Compare row counts with the dump's own: load the dump into
job-board's local compose database (the command in
[Dump jobboard's database](#dump-jobboards-database)), count there with
`docker compose exec -T postgres psql -U jobboard -d jobboard -c '<the query below>'`,
then count in prod and compare:

```bash
kubectl --kubeconfig "$PROD_KC" -n jobboard exec statefulset/postgres -- \
  psql -U jobboard -d jobboard -c 'select (select count(*) from users) users, (select count(*) from jobs) jobs, (select count(*) from companies) companies'
```

Release: scale the app back, then the set, as the last lines of
[Hold dev-jobboard still](#hold-dev-jobboard-still) say:

```bash
kubectl --kubeconfig "$PROD_KC" -n jobboard scale deploy/jobboard --replicas=1
kubectl --kubeconfig "$PROD_KC" -n argocd scale deploy/argocd-applicationset-controller --replicas=1
kubectl --kubeconfig "$PROD_KC" -n argocd get deploy argocd-applicationset-controller
```

Expect: `1/1` ready, `argocd app get prod-jobboard --grpc-web` shows the automated policy
back within a minute, and the app pod `Ready`. If not: a digest mismatch
means the copy is bad, stop; a `pg_restore` error rolled back, so fix the
cause and run it again; the policy still `none` means the controller is
still at 0.

## Flip jobs.mgryn.cc to prod

### Move the DNS record

When: the restore above has finished and the app is running in prod. Do
this last, so the rollback is flipping the record back.

Prove prod before DNS, from the workstation, against each worker:

```bash
for ip in $PROD_W1_IP $PROD_W2_IP; do
  curl -sk -o /dev/null -w "$ip %{http_code}\n" --resolve jobs.mgryn.cc:443:$ip https://jobs.mgryn.cc/
done
kubectl --kubeconfig "${PROD_KC:?}" -n jobboard get certificate jobboard-tls
```

Expect: `303` from both (the login page) and the certificate `READY`
`True`. Without `-k`, the chain should verify too once the certificate is
issued. Confirm the restored rows in a browser once the record has moved, below;
until then `jobs.mgryn.cc` still resolves to dev.

In Cloudflare, with every record DNS-only (grey cloud), change the A record
for `jobs.mgryn.cc` from the dev node `$DEV_NODE_IP` to two records, `$PROD_W1_IP`
and `$PROD_W2_IP`. Add `dev-jobs.mgryn.cc` -> `$DEV_NODE_IP` for dev's staging copy, which
its ingress already serves under that name. Verify by
name:

```bash
dig +short jobs.mgryn.cc @1.1.1.1
curl -s -o /dev/null -w '%{http_code}\n' https://jobs.mgryn.cc/
```

Expect: both worker IPs and `303`, with a verified certificate.
Mind the record's TTL and the workstation's resolver cache.

Rollback before the flip: scale `prod-jobboard` to 0 (hold it as in the
restore entry) and stop; DNS never moved. Rollback after the flip: point the
record back to `$DEV_NODE_IP`. Dev's jobboard still has its own certificate
and an empty database, so rows written to prod after the flip are not
carried back to dev. If not working: `kubectl --kubeconfig "$PROD_KC" -n
jobboard describe certificate jobboard-tls` and `get order,challenge` on prod; debug with
`letsencrypt-staging` as in [Certificates](checks.md#certificates).

## Dump directive-copilot's database

When: before a risky change to its Postgres, or to get the dumps off the
box before anything that can lose prod's volumes. A CronJob
(`postgres-backup`) already dumps nightly at 09:00 UTC to the
`postgres-backup` volume and keeps the newest 14
([ADR 0035](../decisions/0035-directive-copilot-data-on-nfs.md)).

To load one back:
[Restore directive-copilot's database](#restore-directive-copilots-database).
The documents and chunks can also be rebuilt from the PDFs in the app's image
([Ingest the directives](checks.md#ingest-the-directives)).

**Database lost or re-initialised? Do not run a dump.** Suspend the CronJob,
or copy the dumps out, BEFORE recovering: a dump of an empty database
succeeds, and after 14 runs, nightly or manual, none of the good ones is
left.

Suspend it, on the operator's workstation:

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot patch cronjob postgres-backup \
  -p '{"spec":{"suspend":true}}'
kubectl --kubeconfig "$PROD_KC" -n directive-copilot get cronjob postgres-backup
```

Expect: `SUSPEND True`. Whether ArgoCD's selfHeal leaves the patch alone is
untested: check again before 09:00 UTC, and for a recovery that spans a
night also set `suspend: true` in
`argocd/apps/directive-copilot/base/backup-cronjob.yaml` and merge. When the
data is back, revert that change if made, patch `false` the same way, and
expect `SUSPEND False`.

During recovery that merge may not reach the cluster by itself: the CronJob is
in sync wave 1, behind a healthy Postgres and a successful migration
([ADR 0037](../decisions/0037-directive-copilot-migrates-in-a-sync-hook.md)).
After the merge, terminate any running operation, reading the migration log
first
([Read a failed directive-copilot migration](checks.md#read-a-failed-directive-copilot-migration)),
and sync the CronJob alone (that a selective sync skips the other waves and the
migration hook is ArgoCD knowledge, not tried):

```bash
argocd app get prod-directive-copilot --show-operation --grpc-web
# only if an operation is running:
argocd app terminate-op prod-directive-copilot --grpc-web
argocd app sync prod-directive-copilot \
  --resource batch:CronJob:postgres-backup --grpc-web
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot get cronjob postgres-backup
```

Expect: `SUSPEND True`. If not: `another operation is already in progress`
means termination has not finished, or an automated sync has started: run the
block again.

A dump by hand, of a healthy database only:

```bash
JOB="backup-manual-$(date +%s)"
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot create job "$JOB" \
  --from=cronjob/postgres-backup
kubectl --kubeconfig "$PROD_KC" -n directive-copilot wait \
  --for=condition=complete "job/$JOB" --timeout=15m
kubectl --kubeconfig "$PROD_KC" -n directive-copilot logs "job/$JOB"
```

Expect: `condition met` and `backup: wrote copilot-<UTC timestamp>.dump`.
If not: the same `logs` command names the failure; the script removes its
partial file and prunes nothing.

Copy the dumps off the box. They sit on `nfs-01`, on the same disk as the
database. `<user_name>` is `user_name` in `secret.yaml`. The archive goes
to the home directory, never into this public repository:

```bash
TAR="$HOME/directive-copilot-dumps-$(date +%Y%m%dT%H%M%S).tar"
(
  umask 077
  ssh -n -i ~/.ssh/homelab_dev <user_name>@${NFS_IP:?} \
    'cd /srv/nfs/prod && tar -cf - directive-copilot-postgres-backup-*' \
    > "$TAR.partial" &&
    mv "$TAR.partial" "$TAR"
)
tar -tvf "$TAR"
```

Expect: `.dump` files with non-zero sizes. If not: a `.tar.partial` file is an
incomplete copy, so delete it; list `/srv/nfs/prod` on `nfs-01`, find the
backup volume's directory and run the block again.

Retained volumes: deleting either PVC leaves its data under `/srv/nfs/prod`
(`nfs-prod` retains it), but a new PVC gets a new, empty directory and does
not pick the old one up. A recreated database therefore starts empty: the
warning above applies. Remove old directories only through
[Clean up retained nfs-prod volumes](#clean-up-retained-nfs-prod-volumes).

## Restore directive-copilot's database

The entries below run from one hand-made pod with the dumps mounted
read-only.

### Start the restore pod

When: before the other entries below. The image is read from the live
StatefulSet, so it is the pinned `pgvector/pgvector` tag and digest of the
prod overlay and `pg_restore` matches the server. The pod ends itself after an
hour.

```bash
IMAGE="$(kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot get statefulset postgres \
  -o jsonpath='{.spec.template.spec.containers[0].image}')"
echo "$IMAGE"
kubectl --kubeconfig "$PROD_KC" -n directive-copilot create -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: restore
  labels:
    app: restore
spec:
  restartPolicy: Never
  activeDeadlineSeconds: 3600
  enableServiceLinks: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: restore
      image: ${IMAGE:?}
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      env:
        - name: PGHOST
          value: postgres
        - name: PGUSER
          value: copilot
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: directive-copilot-db
              key: POSTGRES_PASSWORD
      volumeMounts:
        - name: backup
          mountPath: /backup
          readOnly: true
      resources:
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          memory: 512Mi
  volumes:
    - name: backup
      persistentVolumeClaim:
        claimName: postgres-backup
        readOnly: true
EOF
kubectl --kubeconfig "$PROD_KC" -n directive-copilot wait \
  --for=condition=Ready pod/restore --timeout=5m
kubectl --kubeconfig "$PROD_KC" -n directive-copilot exec restore -- ls -l /backup
```

Expect: a `pgvector/pgvector:<tag>@sha256:<digest>` line, `pod/restore
created`, `condition met` and the `.dump` files. If not: `AlreadyExists` is
the pod of an earlier run; delete it
(`kubectl --kubeconfig "$PROD_KC" -n directive-copilot delete pod restore`)
and run the block again. A pod that stays `Pending`: `describe pod restore`.

### Try the newest dump

When: after the first ingest, and to check that the dumps still load. It
writes only to a scratch database, `copilot_restore`, on the live server.
First take a fresh dump ("A dump by hand" under
[Dump directive-copilot's database](#dump-directive-copilots-database)), run no
ingest until the end, and
[start the restore pod](#start-the-restore-pod). `RESTORE_DUMP` is empty for
the newest dump, else a file name from the pod's `ls`:

```bash
RESTORE_DUMP=
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
  env RESTORE_DUMP="$RESTORE_DUMP" bash -c '
    set -euo pipefail
    dumps=(/backup/copilot-????????T??????Z.dump)
    dump="${RESTORE_DUMP:+/backup/$RESTORE_DUMP}"
    dump="${dump:-${dumps[-1]}}"
    [ -f "$dump" ] || { echo "no dump: $dump" >&2; exit 1; }
    echo "restoring $dump"
    createdb copilot_restore
    pg_restore --exit-on-error -d copilot_restore "$dump"
    # The scratch database first: its counts show even if the live one fails.
    for db in copilot_restore copilot; do
      for table in documents chunks; do
        count="$(psql -d "$db" -tAc "select count(*) from $table")"
        echo "$db $table $count"
      done
    done
  '
```

Expect: `restoring /backup/copilot-<UTC timestamp>.dump`, the name of the dump
just taken, then four lines: `documents` and `chunks` each with the same count
in `copilot` and `copilot_restore`. If not: a `pg_restore` error means that
dump does not load: keep it, and try an older one. `database "copilot_restore"
already exists` is left from an earlier run. For both,
[drop the scratch database](#drop-a-scratch-database) first.

Cleanup, only while `copilot` exists:

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
  dropdb copilot_restore
kubectl --kubeconfig "$PROD_KC" -n directive-copilot delete pod restore
```

Expect: `pod "restore" deleted`. If not: `dropdb` names the reason; the pod
can be deleted all the same and started again.

#### Drop a scratch database

When: a `copilot_restore` is not wanted. One that failed to load or failed the
count check is never served. One left by a restore holds only what its dump
holds; one left by going back is the database that was being served until then,
with anything written to it since the swap. Without a `copilot`, one that passed
the check may be the database to serve: see
[If a swap stops part way](#if-a-swap-stops-part-way) first.

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
  dropdb copilot_restore
```

Expect: no output. If not: `does not exist` means there is nothing to drop. Then
return to what sent you here. Run the restore block again only after a restore
that failed to load or failed the count check, or said `already exists`.

### Replace the live database (untried)

When: the live database is lost or wrong and a dump holds what it should.
**These steps have never been run.** They keep the old database as
`copilot_old` until the end. The app has no database while it is swapped. If
the restore pod's hour passes at any point, delete the pod and
[start it](#start-the-restore-pod) again.

1. [Suspend the backup CronJob](#dump-directive-copilots-database), and run no
   ingest until the end. [Start the restore pod](#start-the-restore-pod) and
   list the databases:

   ```bash
   kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
     psql -d postgres -tAc \
     "SELECT datname FROM pg_database WHERE datname LIKE 'copilot%' ORDER BY 1"
   ```

   Expect: one name per line, `copilot` among them unless it is lost. If not:
   [start the restore pod](#start-the-restore-pod) again.

   A `copilot_old` listed now is an earlier replacement's. Set it aside under a
   dated name, which deletes nothing; with none listed, skip this:

   ```bash
   kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
     psql -d postgres -c \
     "ALTER DATABASE copilot_old RENAME TO copilot_old_$(date +%Y%m%d%H%M%S)"
   ```

   Expect: `ALTER DATABASE`, and the list command, run again, shows no
   `copilot_old`. If not, stop here: **do not go on while a `copilot_old` is
   listed**, as step 5 would later drop it.

   **Do this here only, before step 3 first swaps.** From then on a `copilot_old`
   is this replacement's: the database that was live until step 3 renamed it.
2. Run the restore block of [Try the newest dump](#try-the-newest-dump), without
   taking a new dump. Set `RESTORE_DUMP` to a dump from before the damage: the
   newest may be of an empty database. Go on only if `restoring` names that dump
   and both `copilot_restore` counts are what it should hold; otherwise
   [drop `copilot_restore`](#drop-a-scratch-database) and restore again. An
   error counting the live `copilot` after them does not matter here.

3. Swap the two. The first two commands only check that there is no
   `copilot_old` and that there is a `copilot_restore`; if either fails,
   nothing after it runs. The third shuts every client out of `copilot`:

   ```bash
   kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
     psql -d postgres -v ON_ERROR_STOP=1 \
     -c "SELECT 1/(count(*) = 0)::int AS no_copilot_old FROM pg_database WHERE datname = 'copilot_old'" \
     -c "SELECT 1/count(*) AS have_copilot_restore FROM pg_database WHERE datname = 'copilot_restore'" \
     -c 'ALTER DATABASE copilot ALLOW_CONNECTIONS false' \
     -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'copilot'" \
     -c 'ALTER DATABASE copilot RENAME TO copilot_old' \
     -c 'ALTER DATABASE copilot_restore RENAME TO copilot' \
     -c 'ALTER DATABASE copilot ALLOW_CONNECTIONS true'
   ```

   Expect: both checks show `1`, then `ALTER DATABASE` four times, with the
   terminated sessions after the first. No command here deletes anything.

   If it ends in `division by zero` before any `1` is shown, nothing changed: a
   `copilot_old` is already there. If this replacement has not swapped yet, it is
   an earlier one's: do step 1's rename, then this step again; the cases under
   [If a swap stops part way](#if-a-swap-stops-part-way) do not apply. If it has
   swapped, that `copilot_old` was live before the swap: **do not rename it**,
   and use those cases. Any other failure, or output cut off:
   [If a swap stops part way](#if-a-swap-stops-part-way).

4. The dump may be older than the running release, so sync, which runs the
   migration; then check:

   ```bash
   argocd app sync prod-directive-copilot --grpc-web
   kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot logs \
     -l job-name=migrate --prefix --tail=-1
   curl -sS -w ' %{http_code}\n' https://aerc.mgryn.cc/readyz
   kubectl --kubeconfig "$PROD_KC" -n directive-copilot get cronjob postgres-backup
   ```

   Expect: `migration finished: upgraded` (or `ahead`),
   `{"status":"ready"} 200` and still `SUSPEND True`. Then run the search in
   [Ingest the directives](checks.md#ingest-the-directives). If not:
   [Read a failed directive-copilot migration](checks.md#read-a-failed-directive-copilot-migration),
   or [go back to the old database](#go-back-to-the-old-database-untried).

5. Once satisfied, drop `copilot_old`, the database that was live before step 3
   (this cannot be undone). A lost database left none. One set aside in step 1,
   with a date in its name, stays until you have read what it holds.

   ```bash
   kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
     dropdb copilot_old
   ```

   Then delete the pod, and resume the backup CronJob as in step 1's entry:

   ```bash
   kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot delete pod restore
   ```

### Go back to the old database (untried)

When: the restored database is not wanted and there is a `copilot_old`, the
database that was live before step 3. **This relies on step 1 of the
replacement:** an older `copilot_old` passes the same checks, and going back to
it renames the live database to `copilot_restore`, which the cleanup drops. The
first two commands only check that there is a `copilot_old` and no
`copilot_restore`:

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
  psql -d postgres -v ON_ERROR_STOP=1 \
  -c "SELECT 1/count(*) AS have_copilot_old FROM pg_database WHERE datname = 'copilot_old'" \
  -c "SELECT 1/(count(*) = 0)::int AS no_copilot_restore FROM pg_database WHERE datname = 'copilot_restore'" \
  -c 'ALTER DATABASE copilot ALLOW_CONNECTIONS false' \
  -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'copilot'" \
  -c 'ALTER DATABASE copilot RENAME TO copilot_restore' \
  -c 'ALTER DATABASE copilot_old RENAME TO copilot' \
  -c 'ALTER DATABASE copilot ALLOW_CONNECTIONS true'
```

Expect: both checks show `1`, then `ALTER DATABASE` four times. If not, or if
the output was cut off:
[If a swap stops part way](#if-a-swap-stops-part-way), which also says when to
clean up.

After all four lines, run the cleanup block under
[Try the newest dump](#try-the-newest-dump): it drops the restored database, now
`copilot_restore` again, and the pod.

The backups are still suspended. Resume them once `copilot` holds data worth
dumping and `https://aerc.mgryn.cc/readyz` answers ready; leave them suspended
if it is the lost or wrong database, as 14 dumps of it push the good ones out.
If `suspend: true` was also set in git, revert that first.

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot patch cronjob postgres-backup \
  -p '{"spec":{"suspend":false}}'
kubectl --kubeconfig "$PROD_KC" -n directive-copilot get cronjob postgres-backup
```

Expect: `SUSPEND False`. If not:
[Dump directive-copilot's database](#dump-directive-copilots-database).

### If a swap stops part way

When: the block of step 3, or of going back, ended in an error or its output was
cut off. What to do depends only on which databases exist now:

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
  psql -d postgres -tAc \
  "SELECT datname, datallowconn FROM pg_database WHERE datname LIKE 'copilot%' ORDER BY 1"
```

Expect: one line per database, ending `t` (open) or `f` (shut to clients). If
not: [start the restore pod](#start-the-restore-pod) again; if it cannot
connect, check the `postgres-0` pod.

Take the case that matches. A dated `copilot_old_...` counts for none of them.
The cases rely on step 1 of the replacement: a `copilot_old` is the database
that was live before step 3. If step 1 did not set an earlier one aside (skipped,
or its rename failed), no case applies: drop nothing and do not go back until you
have read what each database holds.

**`copilot|f`.** Unlock it; it keeps what it holds:

```bash
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
  psql -d postgres -c 'ALTER DATABASE copilot ALLOW_CONNECTIONS true'
```

Then list the databases again.

**No `copilot`** (stopped between the two renames, or the live database is
lost). Set `KEEP` to the one to serve: `copilot_restore`, the dump, only if it
passed step 2's count check (otherwise [drop it](#drop-a-scratch-database) and
run step 2 again), or `copilot_old`, the database that was live. With neither to
serve, run step 2 first.

```bash
KEEP=
kubectl --kubeconfig "${PROD_KC:?}" -n directive-copilot exec restore -- \
  psql -d postgres -v ON_ERROR_STOP=1 \
  -c "ALTER DATABASE ${KEEP:?} RENAME TO copilot" \
  -c 'ALTER DATABASE copilot ALLOW_CONNECTIONS true'
```

Expect: `ALTER DATABASE` twice. Then list the databases again.

**`copilot|t`.** Take the row for what is listed beside it:

| Beside `copilot` | Where things stand | Do |
| ---------------- | ------------------ | -- |
| `copilot_old` only | `copilot` is the dump: swapped | go on with step 4, or [go back](#go-back-to-the-old-database-untried) |
| `copilot_restore` only | `copilot` is what was live: not swapped, or gone back | to serve `copilot_restore`, if it passed step 2's count check, run step 3. To keep `copilot`, run the cleanup block of [Try the newest dump](#try-the-newest-dump), then resume the backups as in [going back](#go-back-to-the-old-database-untried) |
| both | swapped, and step 2 was run again (not when step 3 refused before any swap: see step 3) | [drop `copilot_restore`](#drop-a-scratch-database), then take the first row |
| neither | after a lost database whose `copilot_restore` you just renamed, `copilot` is the dump; otherwise there is nothing to swap or go back to | after that rename, go on with step 4; otherwise run step 2 if a dump is still to be served |

## Before an SSD swap

### Check the off-box set

When: before swapping the SSD or any rebuild that loses prod's volumes. App
data in prod that cannot be regenerated: jobboard's database and the
shortener's links ([ADR 0033](../decisions/0033-shortener-sqlite-on-nfs.md)).
No step here copies the links, as no way to is documented.
directive-copilot's database holds nothing that cannot be rebuilt yet
(ingest recreates its documents and chunks from the PDFs in the app's image);
step 2 copies its dumps all the same, ready for when later app features write
data. Vault rebuilds from `ansible/secret.yaml`'s seed and the apps from git, so a lost
disk needs no Vault snapshot. Prints digests, file names and words, never a
secret.

1. Take a fresh prod dump ([Dump jobboard's database](#dump-jobboards-database))
   with the apps quiet, keep a second copy on another device, then digest
   both files in one command (`<second-copy-dir>` is the directory holding
   the copy):

   ```bash
   shasum -a 256 "${DUMP:?}" "<second-copy-dir>/$(basename "$DUMP")"
   ```

   Expect two lines with the same digest. A copy on another machine: run the
   command here on `"$DUMP"` alone, run `shasum -a 256` there on the copy's
   path, and compare the two digests.

2. Take a directive-copilot dump and copy the dumps off the box: the "dump
   by hand" and "copy the dumps off the box" blocks of
   [Dump directive-copilot's database](#dump-directive-copilots-database).
   Read its warning first: against a lost or re-initialised database, skip
   the dump and only copy. Keep a second copy of the archive on another
   device, then, in the same shell, digest both files in one command:

   ```bash
   shasum -a 256 "${TAR:?}" "<second-copy-dir>/$(basename "$TAR")"
   ```

   Expect two lines with the same digest. A copy on another machine: run the
   command here on `"$TAR"` alone, run `shasum -a 256` there on the copy's
   path, and compare the two digests.

3. The workstation-only files exist ([rebuild.md](../rebuild.md#4-files-that-live-only-on-the-workstation)).
   From the repo root:

   ```bash
   for f in terraform/environments/dev/dev.tfvars \
            terraform/environments/shared/shared.tfvars \
            terraform/environments/prod/prod.tfvars \
            terraform/environments/prod/backend.tf \
            terraform/environments/prod/terraform.tfstate \
            ~/.ssh/homelab_dev ~/.homelab-ca/ca.crt; do
     [ -e "$f" ] && echo "present  $f" || echo "MISSING  $f"
   done
   ```

4. The ansible-vault password opens the file (it asks for it):

   ```bash
   ansible-vault view ansible/secret.yaml >/dev/null; echo "rc=$?"
   ```

5. Every prod and dev app is Synced and Healthy
   ([List Applications with sync and health](checks.md#list-applications-with-sync-and-health)),
   so the swap starts from a known-good state.

6. By hand: the Vault unseal key and root token are in the password
   manager. After the swap the old pair is useless, since a rebuilt Vault is
   initialised fresh; record the new pair straight after
   `vault operator init`.

Expect: matching digests for the jobboard dump and the directive-copilot
archive, the archive listing the dump step 2 wrote (unless skipped), no
`MISSING`, `rc=0`, and all apps healthy. If not: fix it before the swap; for
a failed directive-copilot dump or copy, follow that entry's own "If not"
lines; a missing tfvars is recreated from its `.example`, a lost
ansible-vault password is not recoverable.

## Rebuild pointers

- Whole rebuild, in order: [rebuild.md](../rebuild.md#rebuild-order).
- Dev only: [rebuild.md](../rebuild.md#rebuilding-dev-only); the new cluster
  starts with empty volumes
  ([rebuild.md](../rebuild.md#the-new-cluster-starts-with-empty-volumes)).
- Terraform state after a disk replacement:
  [rebuild.md](../rebuild.md#5-terraform-state-after-a-disk-replacement).
- Applying Terraform and playbooks:
  [playbooks-and-terraform.md](playbooks-and-terraform.md).
