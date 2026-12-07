#!/usr/bin/env bash
# Tests for argocd/apps/directive-copilot/base/pull-model.sh with `ollama`
# faked on PATH and OLLAMA_MODELS in a temp dir, so no server or network is
# needed. The fake `pull` writes the manifest file the way a real pull does.
#
# Run: bash scripts/tests/pull-model.test.sh
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../argocd/apps/directive-copilot/base/pull-model.sh"
ORIG_PATH="$PATH"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

OUT=""
RC=0
S=""
M="" # OLLAMA_MODELS of the current case
MANIFEST_BODY='{"fake":"manifest"}'
GOOD="" # digest of MANIFEST_BODY

fail() { printf '    %s\n' "$*" >&2; exit 1; }

make_stubs() {
  local d="$1"
  cat > "$d/ollama" <<'STUB'
#!/usr/bin/env bash
echo "ollama $*" >> "$S/calls.log"
case "$1" in
  serve) exec sleep 300 ;;
  list) exit 0 ;;
  show) [ -n "${STUB_PRESENT:-}" ] ;;
  pull)
    f="$OLLAMA_MODELS/manifests/registry.ollama.ai/library/nomic-embed-text"
    mkdir -p "$f"
    printf '%s' "$STUB_MANIFEST" > "$f/v1.5"
    ;;
esac
STUB
  chmod +x "$d/ollama"
}

put_manifest() {
  local dir="$M/manifests/registry.ollama.ai/library/nomic-embed-text"
  mkdir -p "$dir"
  printf '%s' "$1" > "$dir/v1.5"
}

new_env() {
  local root
  root="$(mktemp -d "$TMP_ROOT/env.XXXXXX")"
  S="$root/state"
  M="$root/models"
  mkdir -p "$S" "$M" "$root/bin"
  : > "$S/calls.log"
  export S
  make_stubs "$root/bin"
  export PATH="$root/bin:$ORIG_PATH"
  export OLLAMA_MODELS="$M"
  export MODEL=nomic-embed-text:v1.5
  GOOD="sha256:$(printf '%s' "$MANIFEST_BODY" | sha256sum | cut -d' ' -f1)"
  export EXPECTED_DIGEST="$GOOD"
  export STUB_MANIFEST="$MANIFEST_BODY"
  unset STUB_PRESENT
  cd "$root" || exit 1
}

run() {
  OUT="$(bash "$SCRIPT" 2>&1)"
  RC=$?
}

assert_ok() { [ "$RC" -eq 0 ] || fail "expected rc 0, got $RC; output: $OUT"; }
assert_failed() { [ "$RC" -eq 1 ] || fail "expected rc 1, got $RC; output: $OUT"; }
assert_out_contains() {
  case "$OUT" in *"$1"*) ;; *) fail "output lacks '$1'; output: $OUT" ;; esac
}
assert_pulled() { grep -q '^ollama pull ' "$S/calls.log" || fail "pull never ran"; }
assert_not_pulled() { ! grep -q '^ollama pull ' "$S/calls.log" || fail "pull ran"; }

# ---- cases -----------------------------------------------------------------

test_present_model_with_matching_digest_passes_without_a_pull() {
  put_manifest "$MANIFEST_BODY"
  STUB_PRESENT=1 run
  assert_ok
  assert_not_pulled
}

test_pulled_model_with_matching_digest_passes() {
  run
  assert_ok
  assert_pulled
}

test_digest_mismatch_fails_and_logs_both_digests() {
  put_manifest "$MANIFEST_BODY"
  EXPECTED_DIGEST="sha256:$(printf '0%.0s' {1..64})" STUB_PRESENT=1 run
  assert_failed
  assert_out_contains "pull-model: digest mismatch for nomic-embed-text:v1.5: expected sha256:$(printf '0%.0s' {1..64}), actual $GOOD"
}

test_digest_mismatch_after_a_pull_fails() {
  STUB_MANIFEST=moved run
  assert_failed
  assert_pulled
  assert_out_contains "digest mismatch"
}

test_missing_expected_digest_fails() {
  unset EXPECTED_DIGEST
  run
  assert_failed
  assert_out_contains EXPECTED_DIGEST
}

test_malformed_expected_digest_fails() {
  local bad
  for bad in "${GOOD#sha256:}" "sha256:abc" "sha256:$(printf 'A%.0s' {1..64})" "sha256:$(printf 'a%.0s' {1..65})"; do
    put_manifest "$MANIFEST_BODY"
    EXPECTED_DIGEST="$bad" STUB_PRESENT=1 run
    assert_failed
    assert_out_contains EXPECTED_DIGEST
  done
}

test_present_model_with_no_manifest_file_fails() {
  STUB_PRESENT=1 run
  assert_failed
  assert_out_contains manifest
}

test_model_with_a_slash_fails_instead_of_guessing() {
  MODEL=hf.co/someone/model:v1 STUB_PRESENT=1 run
  assert_failed
  assert_out_contains "MODEL"
}

# ---- runner ----------------------------------------------------------------

passed=0
failed=0
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  new_env
  if ( "$t" ); then
    printf 'ok   %s\n' "$t"
    passed=$((passed + 1))
  else
    printf 'FAIL %s\n' "$t"
    failed=$((failed + 1))
  fi
done
printf '%d passed, %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
