# 0038. directive-copilot ingests only from a Job made by hand

**Status:** Accepted (2026-12-01)

## Context

`python -m copilot.ingest`, in the app's image, parses the packaged PDFs,
embeds them through LiteLLM and Ollama and stores them in Postgres. A deploy
should not depend on that gateway or call a model.

## Decision

**A suspended CronJob `ingest` is the Job's template in git; an operator makes
each Job from it** with `kubectl create job --from=cronjob/ingest`
([Ingest the directives](../runbooks/checks.md#ingest-the-directives)). It sits
in wave 1 ([0037](0037-directive-copilot-migrates-in-a-sync-hook.md)) and
follows the app's image.

Rejected:

- **A PostSync hook**: no hand step, but a gateway outage marks the sync
  failed.
- **A plain Job in git, renamed to rerun**: visible in git, but each rerun
  needs a pull request.

## Consequences

- A new or rebuilt database stays without documents until someone runs the
  Job, and so does a release that changes them. Nothing alerts on that.
- Hand-made Jobs are not in git, and `concurrencyPolicy` does not apply to
  them: run one at a time.
- The embedding variables are written in both the CronJob and the app
  Deployment, `EMBED_DIM` in the migration Job too. They must stay equal.
- How ArgoCD reports a suspended CronJob has not been tried.

## Related

Builds on [0035](0035-directive-copilot-data-on-nfs.md) and
[0037](0037-directive-copilot-migrates-in-a-sync-hook.md).
