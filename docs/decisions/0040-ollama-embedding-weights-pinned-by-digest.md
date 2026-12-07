# 0040. The ollama embedding weights are pinned by digest

**Status:** Accepted (2026-12-07)

## Context

The `pull-model` init container pulled `nomic-embed-text:v1.5` by tag. A tag
on Ollama's registry can be re-pointed, and the app allows one embedding
model per `chunks` table: pgvector dimensions are fixed, so silently
different weights would mix incompatible vectors into one table.

The first design pinned the manifest digest Ollama reports (`/api/tags`,
`sha256:0a109f42...`) and compared it with `sha256sum` of the manifest file
on the volume. That failed on prod (#204, reverted in #206) and the pod crash-looped. Checked on an
Ollama 0.40.19 container: Ollama re-serializes the manifest when it stores
it, so the file is 871 bytes on disk against 708 as served, and hashes to
`8688dbc0...`, not the reported digest. The weights layer is stable: the
manifest lists the `application/vnd.ollama.image.model` layer as
`sha256:970aa74c0a90ef7482477cf803618e776e173c007bf957f635f1015bfcfef0e6` (274290656 bytes), stored as
`blobs/sha256-970aa74c0a90ef7482477cf803618e776e173c007bf957f635f1015bfcfef0e6`, and `sha256sum` of that file equals its name (0.85 s to
hash). Hashing the weights also verifies the bytes that are loaded, which is
stronger than hashing a manifest.

## Decision

**The init container checks that the model's manifest lists the weights
digest in `EXPECTED_WEIGHTS_DIGEST` and that the weights blob hashes to it,
and exits 1 otherwise.** The value is an env var on the init container in
`ollama-deployment.yaml`, changed only by a reviewed pull request. The check
runs on every start, for a pulled and for an already present model.

Rejected:

- **Tag only**: a moved tag swaps the model unnoticed.
- **Manifest file hash**: not the digest Ollama reports; failed on prod.
- **Reported manifest digest via the API**: needs a client in the image (no
  curl, python or jq there) and does not cover the blob's bytes.

## Consequences

- A moved tag, a different model, or a damaged weights file stops Ollama
  from serving until a reviewed bump of `EXPECTED_WEIGHTS_DIGEST`
  ([runbook](../runbooks/checks.md#read-an-ollama-weights-mismatch)).
- A different embedding model still needs a new `chunks` table and a
  re-ingest.
- Every start reads the whole weights file (0.85 s for the 274 MB blob).
  Other layers (tokenizer, params) are not hashed; Ollama checks them when it
  pulls.
