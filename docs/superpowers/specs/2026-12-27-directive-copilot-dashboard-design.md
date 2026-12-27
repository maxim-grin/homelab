# directive-copilot Grafana dashboard: design

Status: **data source written; the dashboard waits for the `metrics` view SQL.** This file is a working
spec. It is force-added to the draft PR so it can be reviewed, and is
removed (`git rm`) before the PR is marked ready.

## Intent

See how directive-copilot behaves: how much it is asked, how often it
holds, fails or finds nothing, what it costs and how long it takes.
Traffic is a few questions a day.

## Scope

One homelab PR with a Grafana data source and one dashboard.

Not in it:

- Step times, failure reasons and feedback: a second PR, once the app
  stores them.
- Alerts: at this traffic they would mostly be noise.
- The `metrics` schema and `metrics_reader`: built in the
  `directive-copilot` repository by separate work.

## Approaches

1. **Views in a `metrics` schema, read by `metrics_reader`** (chosen):
   the app owns the definitions, and the dashboard reads only what the
   views expose. Needs an app release first.
2. **Query the app's tables:** works sooner, but lets Grafana read
   question and answer text and breaks on any app schema change.
3. **Export Prometheus metrics from the app:** fits the other dashboards,
   but needs app code and keeps no history from before the change.

## Data source

| Setting   | Value                                                        |
| --------- | ------------------------------------------------------------ |
| Type      | Postgres                                                     |
| Host      | `postgres.directive-copilot.svc:5432`                        |
| Database  | `copilot`                                                    |
| User      | `metrics_reader`                                             |
| Password  | `<path:kv-prod/data/monitoring/directive-copilot-db#password>` |
| uid       | fixed: `directive-copilot-db`                                |
| Default   | no                                                           |
| TLS       | off (the in-cluster Postgres serves none)                    |

- A Secret in namespace `monitoring`, in
  `argocd/apps/monitoring-secrets/prod`, labelled
  `grafana_datasource: "1"`.
- The datasource sidecar should read Secrets: Grafana chart 13.5.0
  defaults `sidecar.datasources.resource` to `both`, our values do not
  override it, and it watches its own namespace. Read from chart
  defaults; confirm on the live cluster after sync.
- The password must be hex (or at least free of `$`): Grafana expands
  variables in provisioning files.
- It starts in `secret.yaml`, reaches Vault through `playbooks/vault.yaml`
  and the Secret through AVP. A directive-copilot 0.12.0 migration creates
  `metrics_reader` without a login; the operator sets the password and
  allows login by hand (`docs/rebuild.md`), with no job.

## Dashboard

`dashboards/src/directive-copilot.jsonnet`, uid `directive-copilot`,
rendered to `argocd/apps/grafana-dashboards/prod/` and listed in its
kustomization. It queries only the `metrics` schema. The helpers in
`dashboards/lib/homelab.libsonnet` are Prometheus-only, so it needs a SQL
query helper. No `env` variable: the data source is prod only.

Top row, for the chosen period:

| Panel                                    | Shows             |
| ---------------------------------------- | ----------------- |
| Questions                                | count             |
| Held rate                                | rate and count    |
| "Couldn't find" rate, without off-topic  | rate and count    |
| Failure rate                             | rate and count    |
| Average cost per question                | USD               |
| Answer time                              | p50 and p95       |

Below: questions per day by status; cost per day by model; why answers
were held; reviewer decisions on held answers; tokens per question.

Rules:

- Every rate shows the number of questions beside it.
- Runs still in progress do not count in rates.
- An unknown cost (`cost_unknown`) is left out of the average, and the
  panel shows how many there are. A period with nothing to divide by
  shows no rate.

## Definitions (from the approved app design)

- **In progress:** status `running`; in no rate. Everything else counts,
  failed runs included. **Failed:** status `failed`.
- **Held:** `was_held`, not status; it stays true after review or expiry.
  Reason `held_reason`, reviewer's choice `review_decision`.
- **Couldn't find:** not answerable and not off-topic, over finished runs
  that are neither off-topic nor failed. Panel description: "Replies from
  before the current off-topic wording count as couldn't find."
- **Answer time:** `seconds_to_answer`; for a held answer it ends at the
  hold, never at the review.

## Planned views

Not final; test against the pasted SQL.

- `metrics.runs`: `id`, `created_at`, `status`, `answerable`, `off_topic`,
  `was_held`, `held_reason`, `review_decision`, `seconds_to_answer`,
  `input_tokens`, `output_tokens`, `cost_usd`, `cost_unknown`.
- `metrics.usage`: `run_id`, `created_at`, `node`, `kind`, `model`,
  `input_tokens`, `output_tokens`, `cost_usd`.
- `metrics_reader`: `USAGE` on the schema, `SELECT` on the views only.

## Panel sketch (untested)

Every query filters `$__timeFilter(created_at)`. `done` means
`status <> 'running'`; `found` means
`done AND status <> 'failed' AND off_topic IS NOT TRUE`.

| Panel | From `metrics.runs` unless said |
| --- | --- |
| Questions | `count(*)`, running included |
| Held rate | `count(*) FILTER (WHERE was_held)` over `done`; also both counts |
| Couldn't find | `answerable IS FALSE` within `found`, over `found`; also both counts |
| Failure rate | `status = 'failed'` over `done`; also both counts |
| Average cost | `avg(cost_usd)` where `done AND NOT cost_unknown`; count of `cost_unknown` |
| p50, p95 | `percentile_cont` of `seconds_to_answer` |
| Per day by status | `$__timeGroupAlias(created_at, '1d'), status, count(*)` |
| Cost per day by model | `metrics.usage`: `sum(cost_usd)` by day and `model` |
| Why held | count by `held_reason` where `was_held` |
| Reviewer decisions | count by `coalesce(review_decision, 'no decision')` where `was_held` |
| Tokens per question | `avg(input_tokens)`, `avg(output_tokens)` over `done` |

Rates divide by `NULLIF(count, 0)`.

Proposed, not from the app design:

- Average cost and tokens leave out running runs, whose totals are partial.
- Answer time leaves out failed runs: they gave no answer.
- Cost by model counts only rows with a `run_id`, so eval runs stay out.
- One run is one question.
- Days are UTC days.

## Verification

- A local Postgres from the image pinned in
  `argocd/apps/directive-copilot/prod/kustomization.yaml`, with the views
  and made-up rows: days with no questions, runs in progress, unknown
  costs. Every panel's query runs as `metrics_reader`.
- `scripts/check-dashboards.sh`, `scripts/check-manifests.sh`,
  `pre-commit run --all-files`.
- After the merge: the data source connects and the panels load.

## Also in the PR

- A `vault_kv` entry for `monitoring/directive-copilot-db` in
  `ansible/secret.yaml.example`.
- The `docs/rebuild.md` step that sets the role's password.

## Merge gate

Merge only after the Vault value exists **and** `metrics_reader` has that
password. ArgoCD syncs on merge, and a missing Vault path can fail the
whole `monitoring-secrets` app, not only the new Secret.
