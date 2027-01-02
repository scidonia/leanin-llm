#!/usr/bin/env bash
# Gateway behavior suite: loopback route check + scripted loopback HTTPS upstream stub +
# compiler-resolved dependency/manifest closure check.
#
# Invoked from the repository root inside the pinned dev shell:
#   nix develop "path:$PWD" -c bash tests/gateway/run.sh [scenario ...]
#
# With no arguments it runs every gateway-check scenario and the import-closure check.
# Scenario names select focused gateway-check runs (route-method, route-target, route-version,
# route-headers, media-type-charset, route-expect-continue-refusal,
# route-expect-no-header-control, auth-missing, auth-accepted, admission, body-limit-exact,
# stream-parity, stream-tool-fragments, stream-precommit-errors, stream-sibling-isolation,
# lane-capacity-ownership, cross-lane-capacity, cancel-queued-data,
# stall-after-chunk, stall-waiting-headers, stall-downstream-writes, stall-cancelled,
# stream-late-claim,
# stream-pending-limit,
# stream-observation-pending-limit,
# stream-observation-eof-unverified, stream-response-bound, stream-early-close,
# stream-delivery-distinction, stream-deadline-races, owner-expiry,
# finite-record-success, finite-record-provider-error, finite-record-timeout,
# finite-record-no-dispatch, finite-record-mixed,
# body-limit-too-large, body-limit-streamed, body-trailers, body-read-deadline-stalled,
# body-read-deadline-control, unknown-extension,
# trailing-whitespace, deployment, deployment-duplicate-key, forwarding,
# response-no-content-type, forward-x-request-id-valid, forward-x-request-id-invalid,
# forward-x-request-id-oversized, upstream-provider-error, upstream-status-400,
# upstream-status-422, upstream-status-429, upstream-status-422-type-only,
# upstream-status-400-unsafe-code, upstream-status-401, upstream-status-403,
# upstream-status-500, upstream-status-500-long-code, upstream-status-503,
# upstream-status-429-retry, upstream-status-503-retry-date,
# upstream-status-429-retry-invalid, upstream-status-429-retry-oversized,
# upstream-status-500-retry, upstream-malformed, upstream-deadline,
# upstream-oversized, upstream-transport, credential-missing, credential-refused,
# credential-throws, credential-ordering, capacity, lane-capacity-ownership,
# cross-lane-capacity, cancel-queued-data,
# stall-after-chunk, stall-waiting-headers, stall-downstream-writes, stall-cancelled,
# bounded-shutdown,
# bounded-shutdown-report, bounded-shutdown-incomplete, shutdown-data-capacity,
# openai-route, openai-auth, openai-admission, openai-deployment, openai-credential,
# openai-finite-success, openai-upstream-error, openai-upstream-status-400,
# openai-upstream-status-422, openai-upstream-status-429,
# openai-upstream-status-422-type-only, openai-upstream-status-400-unsafe-code,
# openai-upstream-status-401, openai-upstream-status-403,
# openai-upstream-status-500, openai-upstream-status-500-long-code,
# openai-upstream-status-503, openai-upstream-status-429-retry,
# openai-upstream-status-503-retry-date, openai-upstream-status-429-retry-invalid,
# openai-upstream-status-429-retry-oversized, openai-upstream-status-500-retry,
# openai-upstream-malformed, openai-stream-parity, openai-stream-tool-usage,
# openai-stream-no-completion, openai-stream-pending-limit,
# openai-stream-observation-truncated, openai-stream-precommit-errors,
# openai-unimplemented-targets, openai-deadline, openai-capacity, openai-handoff,
# openai-stream-late-claim, openai-stream-early-close, openai-stream-sibling,
# openai-shutdown, openai-shutdown-incomplete, openai-finite-records,
# openai-stream-records,
# openai-responses-route, openai-responses-auth, openai-responses-admission,
# openai-responses-deployment, openai-responses-credential,
# openai-responses-finite-success, openai-responses-upstream-error,
# openai-responses-upstream-status-400, openai-responses-upstream-status-422,
# openai-responses-upstream-status-429,
# openai-responses-upstream-status-422-type-only,
# openai-responses-upstream-status-400-unsafe-code,
# openai-responses-upstream-status-401, openai-responses-upstream-status-403,
# openai-responses-upstream-status-500,
# openai-responses-upstream-status-500-long-code,
# openai-responses-upstream-status-503,
# openai-responses-upstream-status-429-retry,
# openai-responses-upstream-status-503-retry-date,
# openai-responses-upstream-status-429-retry-invalid,
# openai-responses-upstream-status-429-retry-oversized,
# openai-responses-upstream-status-500-retry,
# openai-responses-upstream-malformed, openai-responses-stream-parity,
# openai-responses-stream-tool-usage, openai-responses-stream-error,
# openai-responses-stream-failed, openai-responses-stream-incomplete,
# openai-responses-stream-no-completion, openai-responses-stream-pending-limit,
# openai-responses-stream-observation-truncated,
# openai-responses-stream-precommit-errors, openai-responses-deadline,
# openai-responses-capacity, openai-responses-handoff,
# openai-responses-stream-late-claim, openai-responses-stream-early-close,
# openai-responses-stream-sibling, openai-responses-shutdown,
# openai-responses-shutdown-incomplete, openai-responses-finite-records,
# openai-responses-stream-records,
# or the groups
# route, auth, admission, deployment, forwarding, headers, upstream-errors, credential,
# expect, body-deadline, streaming, runtime, finite, openai, openai-streaming,
# openai-runtime, openai-responses, openai-responses-streaming,
# openai-responses-runtime, all);
# `closure` selects only the closure check.
set -euo pipefail
export LC_ALL=C

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../.." && pwd -P)"
gateway_dir="$repo_root/tests/gateway"
pkg_dir="$repo_root/packages/gateway-leanin"
fixtures_dir="$gateway_dir/fixtures"

tmp_dir="$(mktemp -d)"
stub_pid=""
cleanup() {
  if [[ -n "$stub_pid" ]]; then
    kill "$stub_pid" 2>/dev/null || true
    wait "$stub_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

requested=("$@")
needs_check=yes
needs_closure=yes
if [[ ${#requested[@]} -gt 0 ]]; then
  needs_check=no
  needs_closure=no
  for scenario in "${requested[@]}"; do
    if [[ "$scenario" == "closure" ]]; then
      needs_closure=yes
    else
      needs_check=yes
    fi
  done
fi

# Build the gateway library and both check executables by name through the dev shell's Lake.
if ! (cd "$pkg_dir" && lake build gateway-check gateway-import-closure-check); then
  printf 'FAIL gateway: build failed\n' >&2
  exit 1
fi

# Runtime test certificates outside the repository: trusted CA + leaf for 127.0.0.1/localhost.
make_certs() {
  local certs="$tmp_dir/certs"
  mkdir -p "$certs"
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$certs/ca.key" -out "$certs/ca.crt" -days 2 \
    -subj "/CN=leanin-llm gateway test CA" >/dev/null 2>&1
  openssl req -newkey rsa:2048 -nodes \
    -keyout "$certs/leaf.key" -out "$certs/leaf.csr" \
    -subj "/CN=127.0.0.1" >/dev/null 2>&1
  cat > "$certs/leaf.ext" <<'EOF'
subjectAltName=IP:127.0.0.1,DNS:localhost
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EOF
  openssl x509 -req -in "$certs/leaf.csr" -CA "$certs/ca.crt" -CAkey "$certs/ca.key" \
    -CAcreateserial -out "$certs/leaf.crt" -days 2 -extfile "$certs/leaf.ext" >/dev/null 2>&1
}

if [[ "$needs_check" == yes ]]; then
  make_certs
  sync_dir="$tmp_dir/sync"
  mkdir -p "$sync_dir"
  : > "$sync_dir/stub.out"
  : > "$sync_dir/stub.json"
  printf 'success\n' > "$sync_dir/upstream-scenario"

  bun "$gateway_dir/upstream-stub.bun.js" \
    "$tmp_dir/certs/leaf.crt" "$tmp_dir/certs/leaf.key" \
    "$sync_dir/port" "$sync_dir" >"$sync_dir/stub.log" 2>&1 &
  stub_pid=$!

  waited=0
  while [[ ! -s "$sync_dir/port" ]]; do
    if (( waited >= 400 )); then
      printf 'FAIL gateway: upstream stub did not publish a port\n' >&2
      cat "$sync_dir/stub.log" >&2 || true
      exit 1
    fi
    sleep 0.05
    waited=$((waited + 1))
  done
  stub_port="$(tr -d '[:space:]' < "$sync_dir/port")"

  check_args=("$stub_port" "$tmp_dir/certs/ca.crt" "$fixtures_dir" "$sync_dir")
  for scenario in "${requested[@]}"; do
    if [[ "$scenario" != "closure" ]]; then
      check_args+=("$scenario")
    fi
  done
  if ! (cd "$pkg_dir" && lake exe gateway-check "${check_args[@]}") \
      >"$sync_dir/check.out" 2>"$sync_dir/check.err"; then
    cat "$sync_dir/check.out" || true
    cat "$sync_dir/check.err" >&2 || true
    printf 'FAIL gateway: gateway-check failed\n' >&2
    exit 1
  fi
  cat "$sync_dir/check.out"
  if grep -q '^failure=' "$sync_dir/check.out"; then
    printf 'FAIL gateway: reported assertion failure\n' >&2
    exit 1
  fi

  kill "$stub_pid" 2>/dev/null || true
  wait "$stub_pid" 2>/dev/null || true
  stub_pid=""
fi

if [[ "$needs_closure" == yes ]]; then
  if ! (cd "$pkg_dir" && lake exe gateway-import-closure-check); then
    printf 'FAIL gateway: import closure check failed\n' >&2
    exit 1
  fi
fi

printf 'PASS gateway\n'
