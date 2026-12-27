// directive-copilot: questions, rates, cost and answer time, from the
// Postgres views metrics.runs and metrics.usage (directive-copilot
// migration 0009). The SQL helpers live here: no other dashboard reads SQL.
//
// Definitions:
//   finished      status <> 'running'; only these count in rates
//   failed        status = 'failed'
//   held          was_held, not status; null (no grade) is not held
//   couldn't find answerable and off_topic both false, over finished runs
//                 that are neither failed nor off-topic
//   answer time   seconds_to_answer: ends when the app finished, not at review
// Days are America/Edmonton days (ADR 0041).
local g = import 'grafonnet-v11.4.0/main.libsonnet';
local h = import 'homelab.libsonnet';

local ds = { type: 'grafana-postgresql-datasource', uid: 'directive-copilot-db' };

local period = '$__timeFilter(created_at)';
local finished = period + " AND status <> 'running'";
local day = "date_trunc('day', created_at, 'America/Edmonton')";

local query(sql, format='table') = {
  datasource: ds,
  editorMode: 'code',
  format: format,
  rawQuery: true,
  rawSql: sql,
  refId: 'A',
};

local percent(field) = {
  matcher: { id: 'byName', options: field },
  properties: [{ id: 'unit', value: 'percentunit' }, { id: 'decimals', value: 1 }],
};
local unit(field, u) = {
  matcher: { id: 'byName', options: field },
  properties: [{ id: 'unit', value: u }],
};

// One panel showing every numeric column of a single row by name.
local stat(title, sql, overrides=[], description='') =
  g.panel.stat.new(title)
  + g.panel.stat.panelOptions.withDescription(description)
  + g.panel.stat.queryOptions.withDatasource(ds.type, ds.uid)
  + g.panel.stat.queryOptions.withTargets([query(sql)])
  + g.panel.stat.options.withTextMode('value_and_name')
  + g.panel.stat.options.withOrientation('horizontal')
  + g.panel.stat.options.withColorMode('none')
  + g.panel.stat.options.withGraphMode('none')
  + g.panel.stat.options.reduceOptions.withFields('/.*/')
  + g.panel.stat.options.reduceOptions.withCalcs(['lastNotNull'])
  + g.panel.stat.standardOptions.withNoValue('no data')
  + g.panel.stat.standardOptions.withOverrides(overrides);

// A rate beside its two counts. An empty period divides by NULL: no rate.
local rate(title, hit, where, hitName, ofName, description='') =
  stat(
    title,
    'SELECT count(*) FILTER (WHERE ' + hit + ')::float / NULLIF(count(*), 0) AS "rate", '
    + 'count(*) FILTER (WHERE ' + hit + ') AS "' + hitName + '", '
    + 'count(*) AS "' + ofName + '" FROM metrics.runs WHERE ' + where,
    [percent('rate')],
    description,
  );

// Stacked daily bars, one series per value of the query's "metric" column.
local daily(title, sql, u='short', description='') =
  g.panel.timeSeries.new(title)
  + g.panel.timeSeries.panelOptions.withDescription(description)
  + g.panel.timeSeries.queryOptions.withDatasource(ds.type, ds.uid)
  + g.panel.timeSeries.queryOptions.withTargets([query(sql, 'time_series')])
  + g.panel.timeSeries.standardOptions.withUnit(u)
  + g.panel.timeSeries.fieldConfig.defaults.custom.withDrawStyle('bars')
  + g.panel.timeSeries.fieldConfig.defaults.custom.withFillOpacity(80)
  + g.panel.timeSeries.fieldConfig.defaults.custom.stacking.withMode('normal');

local counts(title, column, description='') =
  g.panel.barChart.new(title)
  + g.panel.barChart.panelOptions.withDescription(description)
  + g.panel.barChart.queryOptions.withDatasource(ds.type, ds.uid)
  + g.panel.barChart.queryOptions.withTargets([query(
    'SELECT ' + column + ' AS "name", count(*) AS "questions" FROM metrics.runs WHERE '
    + period + ' AND was_held GROUP BY 1 ORDER BY 2 DESC, 1'
  )])
  + g.panel.barChart.options.withOrientation('horizontal')
  + g.panel.barChart.standardOptions.withDecimals(0)
  + g.panel.barChart.standardOptions.withMin(0);

local at(x, y, w, hgt) = { gridPos: { x: x, y: y, w: w, h: hgt } };

h.dashboard('directive-copilot', 'directive-copilot', ['app'])
+ g.dashboard.withDescription('directive-copilot usage from Postgres. Prod only. Days are Alberta days.')
// Grafana's own time zone data is older than Alberta's move to permanent
// UTC-6, which Regina already has. Switch back to America/Edmonton once a
// Grafana upgrade includes tzdata 2026c or later.
+ g.dashboard.withTimezone('America/Regina')
+ g.dashboard.time.withFrom('now-30d')
+ g.dashboard.withRefresh('5m')
+ g.dashboard.withPanels([
  // Top row, for the chosen period.
  stat('Questions', 'SELECT count(*) AS "questions" FROM metrics.runs WHERE ' + period) + at(0, 0, 4, 7),
  rate('Held rate', 'was_held', finished, 'held', 'of questions') + at(4, 0, 4, 7),
  rate(
    "Couldn't find rate",
    'answerable IS FALSE',
    finished + " AND status <> 'failed' AND off_topic IS FALSE",
    'not found',
    'of questions',
    "Off-topic and failed questions are left out. Replies from before the current off-topic wording count as couldn't find.",
  ) + at(8, 0, 4, 7),
  rate('Failure rate', "status = 'failed'", finished, 'failed', 'of questions') + at(12, 0, 4, 7),
  stat(
    'Average cost per question',
    'SELECT avg(cost_usd)::float AS "average", count(cost_usd) AS "questions", '
    + 'count(*) FILTER (WHERE cost_unknown) AS "unknown cost" FROM metrics.runs WHERE ' + finished,
    [unit('average', 'currencyUSD') + { properties+: [{ id: 'decimals', value: 4 }] }],
    'Questions with unknown cost are left out of the average and counted beside it.',
  ) + at(16, 0, 4, 7),
  stat(
    'Answer time',
    'SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY seconds_to_answer)::float AS "p50", '
    + 'percentile_cont(0.95) WITHIN GROUP (ORDER BY seconds_to_answer)::float AS "p95", '
    + 'count(seconds_to_answer) AS "questions" FROM metrics.runs WHERE ' + finished + " AND status <> 'failed'",
    [unit('p50', 's'), unit('p95', 's')],
    'Until the app finished its work; for a held answer, until it was held. Failed questions are left out.',
  ) + at(20, 0, 4, 7),

  daily(
    'Questions per day by status',
    'SELECT ' + day + ' AS "time", status AS "metric", count(*) AS "questions" FROM metrics.runs WHERE '
    + period + ' GROUP BY 1, 2 ORDER BY 1, 2',
  ) + at(0, 7, 12, 8),
  daily(
    'Cost per day by model',
    'SELECT ' + day + ' AS "time", model AS "metric", sum(cost_usd)::float AS "cost" FROM metrics.usage WHERE '
    + period + ' GROUP BY 1, 2 ORDER BY 1, 2',
    'currencyUSD',
    'Live questions only, not eval runs. Calls with unknown cost are not in the sum.',
  ) + at(12, 7, 12, 8),

  counts('Why answers were held', "coalesce(held_reason, 'unknown')") + at(0, 15, 8, 8),
  counts(
    'Reviewer decisions on held answers',
    "coalesce(review_decision, 'no decision')",
    'No decision: still waiting for review, or expired unreviewed.',
  ) + at(8, 15, 8, 8),
  stat(
    'Tokens per question',
    'SELECT avg(input_tokens)::float AS "input", avg(output_tokens)::float AS "output", '
    + 'count(*) AS "questions" FROM metrics.runs WHERE ' + finished + ' AND input_tokens + output_tokens > 0',
    [],
    'Average over finished questions that used a model.',
  ) + at(16, 15, 8, 8),
])
