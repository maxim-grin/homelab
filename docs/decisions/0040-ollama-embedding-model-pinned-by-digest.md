# 0040. The ollama embedding model is pinned by digest

**Status:** Accepted (2026-12-07)

## Context

The `pull-model` init container pulled `nomic-embed-text:v1.5` by tag. A tag
on Ollama's registry can be re-pointed, and the app allows one embedding
model per `chunks` table: pgvector dimensions are fixed, so silently
different weights would mix incompatible vectors into one table. On
2026-12-07 the registry's manifest digest and the prod cluster's `/api/tags`
digest agreed, and the owner confirmed that `sha256sum` of the manifest file
on the prod volume equals the pin.

## Decision

**The init container checks the model's manifest digest against
`EXPECTED_DIGEST` and exits 1 on a mismatch.** The value is an env var on the
init container in `ollama-deployment.yaml`, changed only by a reviewed pull
request. The check runs on every start, for a pulled and for an already
present model.

Rejected:

- **Tag only**: a moved tag swaps the model unnoticed.
- **Verifying blobs at runtime**: costs a read of the whole model on every
  start for a threat the manifest hash already covers.

## Consequences

- A moved tag, or a different model on the volume, stops Ollama from serving
  until a reviewed bump of `EXPECTED_DIGEST`
  ([runbook](../runbooks/checks.md#read-an-ollama-digest-mismatch)).
- A different embedding model still needs a new `chunks` table and a
  re-ingest.
- Only the manifest is hashed at start. Blobs are not re-verified at runtime;
  Ollama checks them when it pulls.
