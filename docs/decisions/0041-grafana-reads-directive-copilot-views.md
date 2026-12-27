# 0041. Grafana reads directive-copilot's Postgres through views

**Status:** Accepted (2026-12-27)

## Context

A dashboard of directive-copilot's questions, rates, cost and answer time
needs per-run data. It is in the app's Postgres, beside question and answer
text.

## Decision

**Grafana gets a Postgres data source that signs in as `metrics_reader`,
which can read only the views in the `metrics` schema.** The app owns the
role, the schema and the views (its migration 0009). This repository holds
the data source Secret and the dashboard. The password starts in
`secret.yaml`; the operator sets it on the role by hand.

Rejected: querying the app's tables (exposes text, breaks on any schema
change) and Prometheus metrics from the app (needs app code, no history).

## Consequences

- Changing a column the dashboard reads takes a change in both
  repositories.
- A rebuilt server needs the manual password step (`docs/rebuild.md`).
- Grafana reaches into the app's namespace to Postgres, without TLS.
- Days are `America/Edmonton` days in the queries, but the dashboard's
  timezone is `America/Regina` (UTC-6 all year). Grafana 13.2.3's own time
  zone data (2025a) is older than Alberta's move to permanent UTC-6 and
  would draw winter days under the previous date. Switch back to
  `America/Edmonton` once a Grafana upgrade includes tzdata 2026c or later.
