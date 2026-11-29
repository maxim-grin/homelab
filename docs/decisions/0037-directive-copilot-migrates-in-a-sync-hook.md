# 0037. directive-copilot migrates in a Sync hook Job

**Status:** Accepted (2026-11-29)

## Context

directive-copilot's web app starts without touching the schema;
`python -m copilot.migrate`, in the same image, upgrades it. On a first
deploy the database may not exist yet, and a one-replica `RollingUpdate`
keeps the old pod serving while a new release goes out.

## Decision

**ArgoCD runs the migration as a `Sync` hook Job, ordered by sync waves.**
The Job is replaced only before the next run, so the last log stays readable.

| Wave | Resources                                                          |
| ---- | ------------------------------------------------------------------ |
| -3   | Namespace                                                          |
| -2   | Secrets, Postgres Service and StatefulSet                          |
| 0    | `migrate` Job                                                      |
| 1    | app Deployment, Service and Ingress; LiteLLM, Ollama, the backup and the generated ConfigMaps |

The ConfigMaps share their consumers' wave because ArgoCD prunes an old one
in its own wave: any earlier, and a failed migration would leave running
workloads pointing at a deleted ConfigMap. This holds while a sync prunes from
one wave only, as ArgoCD reverses the order of several.

**A database ahead of the image is not a failure.** The command warns,
changes nothing and exits 0, so reverting the image is the rollback.

**Every later migration works with the previous release's code:** add first,
remove a release later. The old pod serves during the migration, and a
rolled-back one runs against the newer schema.

Rejected:

- **An init container, as jobboard does**
  ([0029](0029-jobboard-migrates-in-an-init-container.md)): runs once per
  pod, and a failure shows only on the pod.
- **A PreSync hook**: runs before Postgres exists on a first deploy.
- **Migrating by hand**: one sync would not give a working app.

## Consequences

- An unhealthy Postgres or a failed migration stops the sync before wave 1.
  The running app stays, but LiteLLM, Ollama and backup changes in the same
  sync wait too.
- ArgoCD does not wait for the last wave to become healthy. Wave 1 is last and
  has no hook, so a crash-looping app gives a `Succeeded` sync and a `Degraded`
  app.
- A sync still waiting on Postgres or the Job, or retrying a failure, keeps its
  revision: a later merge, a rollback included, waits until it ends or is
  terminated
  ([Roll back directive-copilot](../runbooks/checks.md#roll-back-directive-copilot)).
- A wrongly old image deploys too; only the command's warning shows it.
- Rolling back more than one release is outside the add-first rule.
- The command limits itself (a 10 s lock timeout and a connection check as
  server settings, 240 s overall) and, as PID 1, ignores SIGTERM. A preset
  `PGOPTIONS` or URL options replace the server settings, not the 240 s
  deadline.
- `DATABASE_URL` is built in the Secret manifest from `POSTGRES_PASSWORD`,
  unencoded, so the password must stay hex.

## Related

Builds on [0035](0035-directive-copilot-data-on-nfs.md); runbook
[Read a failed directive-copilot migration](../runbooks/checks.md#read-a-failed-directive-copilot-migration).
