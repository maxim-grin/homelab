#!/usr/bin/env bash
# Init container: put $MODEL on the volume before the server starts. Exits 0
# without touching the registry when the model is already there, so a restart
# with no internet still succeeds. Then checks the manifest's sha256 against
# $EXPECTED_WEIGHTS_DIGEST: the tag must still list the pinned weights layer
# and the weights file must hash to it, so a moved registry tag or a damaged
# blob cannot swap the model silently. Any failure exits non-zero.
set -euo pipefail

: "${MODEL:?MODEL must name the model to pull}"
: "${EXPECTED_WEIGHTS_DIGEST:?EXPECTED_WEIGHTS_DIGEST must be sha256:<64 hex digits>}"
[[ "$EXPECTED_WEIGHTS_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] \
  || { echo "pull-model: EXPECTED_WEIGHTS_DIGEST must be sha256: plus 64 lowercase hex digits" >&2; exit 1; }
# shortcut: only bare library models (name:tag) map to a manifest path; add
# registry or namespace handling when a model needs it.
[[ "$MODEL" =~ ^[^/:]+:[^/:]+$ ]] \
  || { echo "pull-model: MODEL must be <name>:<tag> with no registry host or namespace: $MODEL" >&2; exit 1; }

# The server runs only for this pull. It is stopped on exit, so the server
# container starts on a clean pod with no second process from this one.
ollama serve &
server=$!
trap 'kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true' EXIT

# `ollama list` talks to the server, so success means it is answering.
up=0
for _ in $(seq 60); do
  if ollama list >/dev/null 2>&1; then
    up=1
    break
  fi
  # A server that died early is not worth waiting out.
  kill -0 "$server" 2>/dev/null || break
  sleep 1
done
[ "$up" -eq 1 ] || { echo "pull-model: ollama serve not answering within 60s" >&2; exit 1; }

# `ollama show` reads the local manifest only, so it works with no network.
if ollama show "$MODEL" >/dev/null 2>&1; then
  echo "pull-model: $MODEL already present"
else
  ollama pull "$MODEL"
  echo "pull-model: pulled $MODEL"
fi

# Not the manifest's own hash: Ollama re-serializes the manifest when it
# stores it, so the file never hashes to the digest the API reports. The
# weights blob is stored as-is and its name is its sha256.
manifest="$OLLAMA_MODELS/manifests/registry.ollama.ai/library/${MODEL%%:*}/${MODEL#*:}"
[ -f "$manifest" ] || { echo "pull-model: no manifest file at $manifest" >&2; exit 1; }
hex="${EXPECTED_WEIGHTS_DIGEST#sha256:}"
if ! grep -q "$EXPECTED_WEIGHTS_DIGEST" "$manifest"; then
  listed="$(grep -o 'sha256:[0-9a-f]\{64\}' "$manifest" | tr '\n' ' ' || true)"
  echo "pull-model: weights mismatch for $MODEL: manifest does not reference expected $EXPECTED_WEIGHTS_DIGEST; digests it lists: ${listed% }" >&2
  exit 1
fi
blob="$OLLAMA_MODELS/blobs/sha256-$hex"
[ -f "$blob" ] || { echo "pull-model: weights blob missing for $MODEL: $blob" >&2; exit 1; }
actual="$(sha256sum "$blob" | cut -d' ' -f1)"
if [ "$actual" != "$hex" ]; then
  echo "pull-model: weights mismatch for $MODEL: expected $EXPECTED_WEIGHTS_DIGEST, actual sha256:$actual" >&2
  exit 1
fi
echo "pull-model: $MODEL weights verified"
