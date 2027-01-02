#!/usr/bin/env bash
# Client behavior suite: loopback TLS stub + LeanIn client check executable.
#
# Invoked from the repository root inside the pinned dev shell:
#   nix develop "path:$PWD" -c bash tests/client/run.sh [scenario ...]
#
# With no arguments it runs every scenario plus the compiler-resolved import closure check.
# Scenarios: openai-finite, openai-stream, openai-finite-no-usage,
# openai-finite-tool-call-no-text, openai-finite-error-object,
# openai-finite-malformed-empty, openai-finite-malformed-invalid,
# openai-finite-non-200-error, openai-stream-tool-usage, openai-stream-error,
# openai-tls-unknown-ca, openai-tls-wrong-host, openai-cancel-opening,
# openai-cancel-pending-head, openai-early-scope-exit, openai-deadline-race,
# openai-one-post, openai-cleanup-once, openai-credential-refusal,
# openai-refused-admission, openai-planning-refusal, unknown-provider-refusal,
# openai-responses-finite, openai-responses-stream,
# openai-responses-planning-refusal, openai-responses-credential-refusal,
# openai-responses-admission-refusal,
# openai-responses-finite-no-usage, openai-responses-finite-tool-call-no-text,
# openai-responses-finite-error-object, openai-responses-finite-malformed-empty,
# openai-responses-finite-malformed-invalid, openai-responses-finite-non-200-error,
# openai-responses-stream-tool-usage, openai-responses-stream-error,
# openai-responses-stream-no-terminal, openai-responses-stream-observation-cap,
# openai-responses-stream-pending-limit, openai-responses-tls-unknown-ca,
# openai-responses-tls-wrong-host, openai-responses-cancel-opening,
# openai-responses-cancel-pending-head, openai-responses-early-scope-exit,
# openai-responses-deadline-race, openai-responses-one-post,
# openai-responses-cleanup-once,
# finite, finite-no-usage,
# finite-tool-call-no-text, finite-error-object,
# finite-malformed-empty, finite-malformed-invalid, finite-non-200-error,
# stream-pending-limit-exact-plus-one, stream-pending-limit-crossing-chunk,
# stream-observation-pending-limit, stream-observation-cap, stream-pair, tls-trusted,
# api-version, tls-unknown-ca, tls-wrong-host, cancel-opening, cancel-pending-head,
# early-scope-exit, deadline-race, one-post, cleanup-once, credential-refusal, finite-limit,
# refused-admission, closure.
set -euo pipefail
export LC_ALL=C

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../.." && pwd -P)"
client_dir="$repo_root/tests/client"
pkg_dir="$repo_root/packages/client-leanin"
fixtures_dir="$client_dir/fixtures"
stream_usage_event='data: {"model":"deepseek-chat","choices":[],"usage":{"prompt_tokens":11,"completion_tokens":7,"total_tokens":18}}'
stream_usage_event_bytes=$(( ${#stream_usage_event} + 2 ))
pending_event_limit=160
pending_breach_expected="pendingEventBytes:$((pending_event_limit + 1)):$pending_event_limit"
hard_breach_prefix_bytes=$(( stream_usage_event_bytes + pending_event_limit ))
observation_pending_breach_expected="pendingEventBytes:13:12"
observation_pending_prefix_bytes=12
observation_pending_first8_bytes=8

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

all_scenarios=(openai-finite openai-stream openai-finite-no-usage
  openai-finite-tool-call-no-text openai-finite-error-object
  openai-finite-malformed-empty openai-finite-malformed-invalid openai-finite-non-200-error
  openai-stream-tool-usage openai-stream-error openai-tls-unknown-ca openai-tls-wrong-host
  openai-cancel-opening openai-cancel-pending-head openai-early-scope-exit
  openai-deadline-race openai-one-post openai-cleanup-once openai-credential-refusal
  openai-refused-admission openai-planning-refusal
  unknown-provider-refusal
  openai-responses-finite openai-responses-stream
  openai-responses-planning-refusal openai-responses-credential-refusal
  openai-responses-admission-refusal
  openai-responses-finite-no-usage openai-responses-finite-tool-call-no-text
  openai-responses-finite-error-object openai-responses-finite-malformed-empty
  openai-responses-finite-malformed-invalid openai-responses-finite-non-200-error
  openai-responses-stream-tool-usage openai-responses-stream-error
  openai-responses-stream-no-terminal openai-responses-stream-observation-cap
  openai-responses-stream-pending-limit openai-responses-tls-unknown-ca
  openai-responses-tls-wrong-host openai-responses-cancel-opening
  openai-responses-cancel-pending-head openai-responses-early-scope-exit
  openai-responses-deadline-race openai-responses-one-post
  openai-responses-cleanup-once
  finite finite-no-usage finite-tool-call-no-text
  finite-error-object
  finite-malformed-empty finite-malformed-invalid finite-non-200-error
  stream-pending-limit-exact-plus-one stream-pending-limit-crossing-chunk
  stream-observation-pending-limit stream-observation-cap
  stream-pair tls-trusted api-version tls-unknown-ca tls-wrong-host
  cancel-opening cancel-pending-head early-scope-exit deadline-race one-post cleanup-once
  credential-refusal finite-limit refused-admission closure)
if [[ $# -eq 0 ]]; then
  scenarios=("${all_scenarios[@]}")
else
  scenarios=("$@")
fi

needs_check=no
needs_closure=no
for scenario in "${scenarios[@]}"; do
  case "$scenario" in
    openai-finite|openai-stream|openai-finite-no-usage|openai-finite-tool-call-no-text|\
      openai-finite-error-object|openai-finite-malformed-empty|\
      openai-finite-malformed-invalid|openai-finite-non-200-error|\
      openai-stream-tool-usage|openai-stream-error|openai-tls-unknown-ca|\
      openai-tls-wrong-host|openai-cancel-opening|openai-cancel-pending-head|\
      openai-early-scope-exit|openai-deadline-race|openai-one-post|openai-cleanup-once|\
      openai-credential-refusal|openai-refused-admission|openai-planning-refusal|\
      unknown-provider-refusal|\
      openai-responses-finite|openai-responses-stream|\
      openai-responses-planning-refusal|openai-responses-credential-refusal|\
      openai-responses-admission-refusal|\
      openai-responses-finite-no-usage|openai-responses-finite-tool-call-no-text|\
      openai-responses-finite-error-object|openai-responses-finite-malformed-empty|\
      openai-responses-finite-malformed-invalid|openai-responses-finite-non-200-error|\
      openai-responses-stream-tool-usage|openai-responses-stream-error|\
      openai-responses-stream-no-terminal|openai-responses-stream-observation-cap|\
      openai-responses-stream-pending-limit|openai-responses-tls-unknown-ca|\
      openai-responses-tls-wrong-host|openai-responses-cancel-opening|\
      openai-responses-cancel-pending-head|openai-responses-early-scope-exit|\
      openai-responses-deadline-race|openai-responses-one-post|\
      openai-responses-cleanup-once|finite|finite-no-usage|\
      finite-tool-call-no-text|\
      finite-error-object|\
      finite-malformed-empty|finite-malformed-invalid|finite-non-200-error|\
      stream-pending-limit-exact-plus-one|stream-pending-limit-crossing-chunk|\
      stream-observation-pending-limit|stream-observation-cap|\
      stream-pair|tls-trusted|api-version|tls-unknown-ca|tls-wrong-host|cancel-opening|\
      cancel-pending-head|early-scope-exit|deadline-race|one-post|cleanup-once|\
      credential-refusal|finite-limit|refused-admission) needs_check=yes ;;
    closure) needs_closure=yes ;;
    *)
      printf 'FAIL %s: unknown scenario\n' "$scenario" >&2
      exit 2
      ;;
  esac
done

# Runtime test certificates: trusted CA + leaf (SAN IP:127.0.0.1,DNS:localhost), an unrelated
# CA signing unknown-leaf, and a CA-signed wrong-host leaf (SAN DNS:wrong.example.test only).
make_certs() {
  local certs="$tmp_dir/certs"
  mkdir -p "$certs"
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$certs/ca.key" -out "$certs/ca.crt" -days 2 \
    -subj "/CN=leanin-llm test CA" >/dev/null 2>&1
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$certs/other-ca.key" -out "$certs/other-ca.crt" -days 2 \
    -subj "/CN=leanin-llm other untrusted CA" >/dev/null 2>&1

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

  openssl req -newkey rsa:2048 -nodes \
    -keyout "$certs/unknown-leaf.key" -out "$certs/unknown-leaf.csr" \
    -subj "/CN=127.0.0.1" >/dev/null 2>&1
  openssl x509 -req -in "$certs/unknown-leaf.csr" -CA "$certs/other-ca.crt" \
    -CAkey "$certs/other-ca.key" -CAcreateserial -out "$certs/unknown-leaf.crt" -days 2 \
    -extfile "$certs/leaf.ext" >/dev/null 2>&1

  openssl req -newkey rsa:2048 -nodes \
    -keyout "$certs/wrong.key" -out "$certs/wrong.csr" \
    -subj "/CN=wrong.example.test" >/dev/null 2>&1
  cat > "$certs/wrong.ext" <<'EOF'
subjectAltName=DNS:wrong.example.test
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EOF
  openssl x509 -req -in "$certs/wrong.csr" -CA "$certs/ca.crt" -CAkey "$certs/ca.key" \
    -CAcreateserial -out "$certs/wrong.crt" -days 2 -extfile "$certs/wrong.ext" >/dev/null 2>&1
}

getv() {
  local file="$1" key="$2"
  sed -n "s/^${key}=//p" "$file" | head -n 1
}

failures=()
check_eq() {
  local report="$1" key="$2" expected="$3"
  local actual
  actual="$(getv "$report" "$key")"
  if [[ "$actual" != "$expected" ]]; then
    failures+=("$key expected '$expected' got '$actual'")
  fi
}

check_request() {
  local report="$1" sync="$2" port="$3" number="$4" accept="$5" fixture="$6"
  check_eq "$report" "request_${number}_method" "POST"
  check_eq "$report" "request_${number}_path" "/chat/completions"
  check_eq "$report" "request_${number}_header_names" \
    "Host,Authorization,Content-Type,Accept,Content-Length"
  check_eq "$report" "request_${number}_header_count" "5"
  check_eq "$report" "request_${number}_authorization_count" "1"
  check_eq "$report" "request_${number}_authorization" "Bearer sk-synthetic-client-test"
  check_eq "$report" "request_${number}_accept" "$accept"
  check_eq "$report" "request_${number}_host" "127.0.0.1:${port}"
  local fixture_size
  fixture_size="$(stat -c%s "$fixture")"
  check_eq "$report" "request_${number}_content_length" "$fixture_size"
  check_eq "$report" "request_${number}_body_size" "$fixture_size"
  if ! cmp -s "$sync/request-${number}.body" "$fixture"; then
    failures+=("request_${number}_body differs from $fixture")
  fi
}

check_openai_request() {
  local report="$1" sync="$2" port="$3" number="$4" accept="$5" fixture="$6"
  check_eq "$report" "request_${number}_method" "POST"
  check_eq "$report" "request_${number}_path" "/v1/chat/completions"
  check_eq "$report" "request_${number}_header_names" \
    "Host,Authorization,Content-Type,Accept,Content-Length"
  check_eq "$report" "request_${number}_header_count" "5"
  check_eq "$report" "request_${number}_authorization_count" "1"
  check_eq "$report" "request_${number}_authorization" \
    "Bearer sk-synthetic-openai-client-test"
  check_eq "$report" "request_${number}_accept" "$accept"
  check_eq "$report" "request_${number}_host" "127.0.0.1:${port}"
  local fixture_size
  fixture_size="$(stat -c%s "$fixture")"
  check_eq "$report" "request_${number}_content_length" "$fixture_size"
  check_eq "$report" "request_${number}_body_size" "$fixture_size"
  if ! cmp -s "$sync/request-${number}.body" "$fixture"; then
    failures+=("request_${number}_body differs from $fixture")
  fi
}

check_openai_responses_request() {
  local report="$1" sync="$2" port="$3" number="$4" accept="$5" fixture="$6"
  check_eq "$report" "request_${number}_method" "POST"
  check_eq "$report" "request_${number}_path" "/v1/responses"
  check_eq "$report" "request_${number}_header_names" \
    "Host,Authorization,Content-Type,Accept,Content-Length"
  check_eq "$report" "request_${number}_header_count" "5"
  check_eq "$report" "request_${number}_authorization_count" "1"
  check_eq "$report" "request_${number}_authorization" \
    "Bearer sk-synthetic-openai-client-test"
  check_eq "$report" "request_${number}_accept" "$accept"
  check_eq "$report" "request_${number}_host" "127.0.0.1:${port}"
  local fixture_size
  fixture_size="$(stat -c%s "$fixture")"
  check_eq "$report" "request_${number}_content_length" "$fixture_size"
  check_eq "$report" "request_${number}_body_size" "$fixture_size"
  if ! cmp -s "$sync/request-${number}.body" "$fixture"; then
    failures+=("request_${number}_body differs from $fixture")
  fi
}

check_finite_classification() {
  local report="$1" sync="$2" port="$3" status="$4" outcome="$5" model="$6" fixture="$7"
  local marker="$8"
  check_eq "$report" "head_status" "$status"
  check_eq "$report" "body_match" "true"
  check_eq "$report" "observation_outcome" "$outcome"
  check_eq "$report" "usage_availability" "unknown"
  check_eq "$report" "usage_input" "missing"
  check_eq "$report" "usage_output" "missing"
  check_eq "$report" "usage_total" "missing"
  check_eq "$report" "usage_cache_read" "missing"
  check_eq "$report" "usage_reasoning" "missing"
  check_eq "$report" "observed_model" "$model"
  check_eq "$report" "sse_events" "0"
  check_eq "$report" "trailing_usage" "false"
  check_eq "$report" "response_bytes" "$(stat -c%s "$fixture")"
  check_eq "$report" "terminal_observations" "1"
  check_eq "$report" "result_calls" "2"
  check_eq "$report" "cleanup_count" "1"
  check_eq "$report" "credential_lookup_count" "1"
  check_eq "$report" "request_count" "1"
  check_eq "$report" "tls_handshake_failures" "0"
  if [[ -n "$marker" ]]; then
    check_eq "$report" "error_text_${marker}_absent" "true"
    check_eq "$report" "control_${marker}_detector" "true"
    check_eq "$report" "prose_markers_absent" "true"
    check_eq "$report" "prose_marker_controls" "true"
  fi
  check_request "$report" "$sync" "$port" 1 "application/json" \
    "$fixtures_dir/requests/finite.json"
}

wait_stub() {
  local sync="$1" key="$2" expected="$3"
  local waited=0
  while (( waited < 200 )); do
    if grep -q "^${key}=${expected}$" "$sync/stub.out" 2>/dev/null; then
      return 0
    fi
    sleep 0.02
    waited=$((waited + 1))
  done
  return 0
}

run_scenario() {
  local scenario="$1"
  local base="$tmp_dir/$scenario"
  local sync="$base/sync"
  mkdir -p "$sync"
  printf '%s\n' "$scenario" > "$sync/scenario"
  : > "$sync/stub.out"
  : > "$sync/stub.json"

  local cert_name="leaf"
  case "$scenario" in
    tls-unknown-ca|openai-tls-unknown-ca|openai-responses-tls-unknown-ca)
      cert_name="unknown-leaf" ;;
    tls-wrong-host|openai-tls-wrong-host|openai-responses-tls-wrong-host)
      cert_name="wrong" ;;
  esac

  bun "$client_dir/stub.bun.js" \
    "$tmp_dir/certs/${cert_name}.crt" "$tmp_dir/certs/${cert_name}.key" \
    "$sync/port" "$sync" >"$sync/stub.log" 2>&1 &
  stub_pid=$!

  local waited=0
  while [[ ! -s "$sync/port" ]]; do
    if (( waited >= 400 )); then
      printf 'FAIL %s: stub did not publish a port\n' "$scenario" >&2
      cat "$sync/stub.log" >&2 || true
      kill "$stub_pid" 2>/dev/null || true
      wait "$stub_pid" 2>/dev/null || true
      stub_pid=""
      return 1
    fi
    sleep 0.05
    waited=$((waited + 1))
  done
  local port
  port="$(tr -d '[:space:]' < "$sync/port")"

  local check_status=0
  if ! (cd "$pkg_dir" && lake exe client-check "$scenario" "$port" \
        "$tmp_dir/certs/ca.crt" "$fixtures_dir" "$sync") \
        >"$sync/check.out" 2>"$sync/check.err"; then
    check_status=1
  fi

  case "$scenario" in
    tls-unknown-ca|tls-wrong-host|openai-tls-unknown-ca|openai-tls-wrong-host|\
      openai-responses-tls-unknown-ca|openai-responses-tls-wrong-host)
      wait_stub "$sync" tls_handshake_failures 1 ;;
    openai-cancel-opening|openai-cancel-pending-head|openai-early-scope-exit|\
      openai-deadline-race|openai-cleanup-once|openai-responses-cancel-opening|\
      openai-responses-cancel-pending-head|openai-responses-early-scope-exit|\
      openai-responses-deadline-race|openai-responses-cleanup-once|\
      openai-responses-stream-pending-limit)
      wait_stub "$sync" peer_closed true ;;
    cancel-opening|cancel-pending-head|early-scope-exit|deadline-race|cleanup-once|finite-limit|\
      stream-pending-limit-exact-plus-one|stream-pending-limit-crossing-chunk|\
      stream-observation-pending-limit|stream-observation-cap)
      wait_stub "$sync" peer_closed true ;;
  esac

  kill "$stub_pid" 2>/dev/null || true
  wait "$stub_pid" 2>/dev/null || true
  stub_pid=""

  cat "$sync/check.out" "$sync/stub.out" > "$sync/report.out"
  local report="$sync/report.out"
  failures=()

  if (( check_status != 0 )); then
    failures+=("client-check exited $check_status")
  fi
  if grep -q '^failure=' "$sync/check.out"; then
    failures+=("reported assertion failure: $(grep '^failure=' "$sync/check.out" | tr '\n' ';')")
  fi
  check_eq "$report" "scenario" "$scenario"

  case "$scenario" in
    openai-finite)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "requested_model" "gpt-synthetic-chat"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "usage_input" "9"
      check_eq "$report" "usage_output" "4"
      check_eq "$report" "usage_total" "13"
      check_eq "$report" "usage_cache_read" "2"
      check_eq "$report" "usage_reasoning" "1"
      check_eq "$report" "observed_model" "gpt-synthetic-chat"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai/responses/finite.json")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      ;;
    openai-stream)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "requested_model" "gpt-synthetic-chat"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "usage_input" "12"
      check_eq "$report" "usage_output" "6"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "gpt-synthetic-chat"
      check_eq "$report" "sse_events" "3"
      check_eq "$report" "trailing_usage" "true"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai/responses/stream_usage.sse")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai/requests/stream.json"
      ;;
    openai-finite-no-usage|openai-finite-tool-call-no-text)
      local fixture_name="finite_no_usage.json"
      local observed_model="gpt-synthetic-chat"
      if [[ "$scenario" == "openai-finite-tool-call-no-text" ]]; then
        fixture_name="finite_tool_call.json"
      fi
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "requested_model" "gpt-synthetic-chat"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "$observed_model"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai/responses/$fixture_name")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      ;;
    openai-finite-error-object)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "requested_model" "gpt-synthetic-chat"
      check_eq "$report" "observation_outcome" \
        "providerError:none:synthetic_openai_finite_error"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "none"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai/responses/finite_error_object.json")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_provider_message_absent" "true"
      check_eq "$report" "control_provider_message_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      check_openai_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      ;;
    openai-finite-malformed-empty|openai-finite-malformed-invalid)
      local fixture_name="finite_empty_object.json"
      if [[ "$scenario" == "openai-finite-malformed-invalid" ]]; then
        fixture_name="finite_invalid.json"
      fi
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "requested_model" "gpt-synthetic-chat"
      check_eq "$report" "observation_outcome" "malformedStream"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "none"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai/responses/$fixture_name")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      ;;
    openai-finite-non-200-error)
      check_eq "$report" "head_status" "503"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "requested_model" "gpt-synthetic-chat"
      check_eq "$report" "observation_outcome" "providerError:503"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "none"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai/responses/finite_error_object.json")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_provider_message_absent" "true"
      check_eq "$report" "control_provider_message_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      check_openai_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      ;;
    openai-stream-tool-usage)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "requested_model" "gpt-synthetic-chat"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "usage_input" "14"
      check_eq "$report" "usage_output" "8"
      check_eq "$report" "usage_total" "22"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "gpt-synthetic-chat"
      check_eq "$report" "sse_events" "4"
      check_eq "$report" "trailing_usage" "true"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai/responses/stream_tool_usage.sse")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai/requests/stream.json"
      ;;
    openai-stream-error)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "requested_model" "gpt-synthetic-chat"
      check_eq "$report" "observation_outcome" \
        "providerError:none:synthetic_openai_stream_error"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "none"
      check_eq "$report" "sse_events" "2"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai/responses/stream_error.sse")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_provider_message_absent" "true"
      check_eq "$report" "control_provider_message_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      check_openai_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai/requests/stream.json"
      ;;
    openai-tls-unknown-ca|openai-tls-wrong-host)
      check_eq "$report" "head_result" "error:tlsFailure"
      check_eq "$report" "observation_outcome" "transportFailure"
      check_eq "$report" "success_observations" "0"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "1"
      ;;
    openai-cancel-opening)
      check_eq "$report" "observed_request" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "head_result" "error:cancelled"
      check_eq "$report" "next_result" "error:cancelled"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_openai_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      ;;
    openai-cancel-pending-head)
      check_eq "$report" "observed_head_sent" "true"
      check_eq "$report" "head_sent" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "head_result" "error:cancelled"
      check_eq "$report" "next_result" "error:cancelled"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_openai_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai/requests/stream.json"
      ;;
    openai-early-scope-exit)
      check_eq "$report" "callback_result" "early-return"
      check_eq "$report" "head_result" "ok:200"
      check_eq "$report" "first_chunk_nonempty" "true"
      check_eq "$report" "first_chunk_prefix" "true"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_eq "$report" "bytes_after_close" "0"
      check_openai_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai/requests/stream.json"
      ;;
    openai-deadline-race)
      check_eq "$report" "deadline_head_result" "error:deadline"
      check_eq "$report" "deadline_observation_outcome" "deadline"
      check_eq "$report" "deadline_terminal_observations" "1"
      check_eq "$report" "deadline_result_calls" "2"
      check_eq "$report" "deadline_cleanup_count" "1"
      check_eq "$report" "deadline_signalled" "true"
      check_eq "$report" "control_head_status" "200"
      check_eq "$report" "control_body_match" "true"
      check_eq "$report" "control_observation_outcome" "success"
      check_eq "$report" "control_later_outcome" "success"
      check_eq "$report" "control_terminal_observations" "1"
      check_eq "$report" "control_cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "2"
      check_eq "$report" "peer_closed" "true"
      check_openai_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      check_openai_request "$report" "$sync" "$port" 2 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      ;;
    openai-one-post)
      check_eq "$report" "head_status_1" "503"
      check_eq "$report" "body_match_1" "true"
      check_eq "$report" "observation_outcome_1" "providerError:503"
      check_eq "$report" "terminal_observations_1" "1"
      check_eq "$report" "cleanup_count_1" "1"
      check_eq "$report" "head_status_2" "302"
      check_eq "$report" "body_match_2" "true"
      check_eq "$report" "observation_outcome_2" "providerError:302"
      check_eq "$report" "terminal_observations_2" "1"
      check_eq "$report" "cleanup_count_2" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "2"
      check_openai_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      check_openai_request "$report" "$sync" "$port" 2 "application/json" \
        "$fixtures_dir/openai/requests/finite.json"
      if grep -q '"/redirected"' "$sync/stub.json"; then
        failures+=("stub observed a /redirected request")
      fi
      ;;
    openai-cleanup-once)
      check_eq "$report" "head_result" "ok:200"
      check_eq "$report" "first_chunk_nonempty" "true"
      check_eq "$report" "first_chunk_prefix" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_openai_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai/requests/stream.json"
      ;;
    openai-credential-refusal)
      check_eq "$report" "open_result_1" "error:credential:missing"
      check_eq "$report" "open_result_2" "error:credential:refused"
      check_eq "$report" "credential_lookup_count_1" "1"
      check_eq "$report" "credential_lookup_count_2" "2"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "handle_obtained_1" "false"
      check_eq "$report" "handle_obtained_2" "false"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    openai-refused-admission)
      check_eq "$report" "credential_lookup_count_before_open" "0"
      check_eq "$report" "deepseek_credential_lookup_count_before_open" "0"
      check_eq "$report" "open_result" \
        "error:refused:routing_override_forbidden"
      check_eq "$report" "refused_error_code" "routing_override_forbidden"
      check_eq "$report" "refused_error_param" "base_url"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "result_calls" "0"
      check_eq "$report" "credential_lookup_count" "0"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "error_text_routing_override_url_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "control_routing_override_url_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    openai-planning-refusal)
      check_eq "$report" "credential_lookup_count_before_open" "0"
      check_eq "$report" "deepseek_credential_lookup_count_before_open" "0"
      check_eq "$report" "open_result" "error:refused:deployment_not_found"
      check_eq "$report" "refused_error_code" "deployment_not_found"
      check_eq "$report" "refused_error_param" "none"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "result_calls" "0"
      check_eq "$report" "credential_lookup_count" "0"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "error_text_unknown_model_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "control_unknown_model_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    openai-responses-finite)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "usage_input" "9"
      check_eq "$report" "usage_output" "4"
      check_eq "$report" "usage_total" "13"
      check_eq "$report" "usage_cache_read" "2"
      check_eq "$report" "usage_reasoning" "1"
      check_eq "$report" "observed_model" "gpt-synthetic-responses"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/finite.json")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_responses_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      ;;
    openai-responses-stream)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "usage_input" "12"
      check_eq "$report" "usage_output" "6"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "gpt-synthetic-responses"
      check_eq "$report" "sse_events" "3"
      check_eq "$report" "trailing_usage" "true"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/stream_usage.sse")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    openai-responses-planning-refusal)
      check_eq "$report" "credential_lookup_count_before_open" "0"
      check_eq "$report" "deepseek_credential_lookup_count_before_open" "0"
      check_eq "$report" "open_result" "error:refused:deployment_not_found"
      check_eq "$report" "refused_error_code" "deployment_not_found"
      check_eq "$report" "refused_error_param" "none"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "result_calls" "0"
      check_eq "$report" "credential_lookup_count" "0"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "error_text_unknown_model_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "control_unknown_model_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    openai-responses-credential-refusal)
      check_eq "$report" "open_result_1" "error:credential:missing"
      check_eq "$report" "open_result_2" "error:credential:refused"
      check_eq "$report" "credential_lookup_count_1" "1"
      check_eq "$report" "credential_lookup_count_2" "2"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "handle_obtained_1" "false"
      check_eq "$report" "handle_obtained_2" "false"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    openai-responses-admission-refusal)
      check_eq "$report" "credential_lookup_count_before_open" "0"
      check_eq "$report" "deepseek_credential_lookup_count_before_open" "0"
      check_eq "$report" "open_result" "error:refused:routing_override_forbidden"
      check_eq "$report" "refused_error_code" "routing_override_forbidden"
      check_eq "$report" "refused_error_param" "base_url"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "result_calls" "0"
      check_eq "$report" "credential_lookup_count" "0"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "error_text_routing_override_url_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "control_routing_override_url_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    openai-responses-finite-no-usage|openai-responses-finite-tool-call-no-text)
      local fixture_name="finite_no_usage.json"
      if [[ "$scenario" == "openai-responses-finite-tool-call-no-text" ]]; then
        fixture_name="finite_tool_call.json"
      fi
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "gpt-synthetic-responses"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/$fixture_name")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_responses_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      ;;
    openai-responses-finite-error-object)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" \
        "providerError:none:synthetic_openai_responses_finite_error"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "none"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/finite_error_object.json")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_provider_message_absent" "true"
      check_eq "$report" "control_provider_message_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      check_openai_responses_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      ;;
    openai-responses-finite-malformed-empty|openai-responses-finite-malformed-invalid)
      local fixture_name="finite_empty_object.json"
      if [[ "$scenario" == "openai-responses-finite-malformed-invalid" ]]; then
        fixture_name="finite_invalid.json"
      fi
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "malformedStream"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "none"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/$fixture_name")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_responses_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      ;;
    openai-responses-finite-non-200-error)
      check_eq "$report" "head_status" "503"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "providerError:503"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "none"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/finite_error_object.json")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_provider_message_absent" "true"
      check_eq "$report" "control_provider_message_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      check_openai_responses_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      ;;
    openai-responses-stream-tool-usage)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "usage_input" "14"
      check_eq "$report" "usage_output" "8"
      check_eq "$report" "usage_total" "22"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "gpt-synthetic-responses"
      check_eq "$report" "sse_events" "4"
      check_eq "$report" "trailing_usage" "true"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/stream_tool_usage.sse")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    openai-responses-stream-error)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" \
        "providerError:none:synthetic_openai_responses_stream_error"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "gpt-synthetic-responses"
      check_eq "$report" "sse_events" "2"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/stream_error.sse")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_provider_message_absent" "true"
      check_eq "$report" "control_provider_message_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    openai-responses-stream-no-terminal)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "truncated"
      check_eq "$report" "usage_availability" "unknown"
      check_eq "$report" "usage_input" "missing"
      check_eq "$report" "usage_output" "missing"
      check_eq "$report" "usage_total" "missing"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "none"
      check_eq "$report" "sse_events" "1"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" \
        "$(stat -c%s "$fixtures_dir/openai_responses/responses/stream_no_terminal.sse")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    openai-responses-stream-observation-cap)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "outcome_breach" "none"
      check_eq "$report" "observation_response_bytes" "160"
      check_eq "$report" "observation_truncated" "true"
      check_eq "$report" "usage_availability" "partial"
      check_eq "$report" "usage_input" "12"
      check_eq "$report" "usage_output" "6"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "gpt-synthetic-responses"
      check_eq "$report" "sse_events" "1"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    openai-responses-stream-pending-limit)
      check_eq "$report" "delivered_bytes" "318"
      check_eq "$report" "delivered_matches_prefix" "true"
      check_eq "$report" "terminal_next_matches_pending" "true"
      check_eq "$report" "subsequent_next_matches_pending" "true"
      check_eq "$report" "observation_provider" "openai"
      check_eq "$report" "observation_operation" "responses"
      check_eq "$report" "requested_model" "gpt-synthetic-responses"
      check_eq "$report" "observation_outcome" "limitBreach"
      check_eq "$report" "outcome_breach" "pendingEventBytes:161:160"
      check_eq "$report" "observation_response_bytes" "318"
      check_eq "$report" "usage_availability" "partial"
      check_eq "$report" "usage_input" "12"
      check_eq "$report" "usage_output" "6"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "usage_cache_read" "missing"
      check_eq "$report" "usage_reasoning" "missing"
      check_eq "$report" "observed_model" "gpt-synthetic-responses"
      check_eq "$report" "sse_events" "1"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "peer_closed" "true"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    openai-responses-tls-unknown-ca|openai-responses-tls-wrong-host)
      check_eq "$report" "head_result" "error:tlsFailure"
      check_eq "$report" "observation_outcome" "transportFailure"
      check_eq "$report" "success_observations" "0"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "1"
      if [[ -e "$sync/request-1.body" ]]; then
        failures+=("stub recorded a request body file for a TLS failure")
      fi
      ;;
    openai-responses-cancel-opening)
      check_eq "$report" "observed_request" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "head_result" "error:cancelled"
      check_eq "$report" "next_result" "error:cancelled"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_openai_responses_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      ;;
    openai-responses-cancel-pending-head)
      check_eq "$report" "observed_head_sent" "true"
      check_eq "$report" "head_sent" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "head_result" "error:cancelled"
      check_eq "$report" "next_result" "error:cancelled"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    openai-responses-early-scope-exit)
      check_eq "$report" "callback_result" "early-return"
      check_eq "$report" "head_result" "ok:200"
      check_eq "$report" "first_chunk_nonempty" "true"
      check_eq "$report" "first_chunk_prefix" "true"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_eq "$report" "bytes_after_close" "0"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    openai-responses-deadline-race)
      check_eq "$report" "deadline_head_result" "error:deadline"
      check_eq "$report" "deadline_observation_outcome" "deadline"
      check_eq "$report" "deadline_terminal_observations" "1"
      check_eq "$report" "deadline_result_calls" "2"
      check_eq "$report" "deadline_cleanup_count" "1"
      check_eq "$report" "deadline_signalled" "true"
      check_eq "$report" "control_head_status" "200"
      check_eq "$report" "control_body_match" "true"
      check_eq "$report" "control_observation_outcome" "success"
      check_eq "$report" "control_later_outcome" "success"
      check_eq "$report" "control_terminal_observations" "1"
      check_eq "$report" "control_cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "2"
      check_eq "$report" "peer_closed" "true"
      check_openai_responses_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      check_openai_responses_request "$report" "$sync" "$port" 2 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      ;;
    openai-responses-one-post)
      check_eq "$report" "head_status_1" "503"
      check_eq "$report" "body_match_1" "true"
      check_eq "$report" "observation_outcome_1" "providerError:503"
      check_eq "$report" "terminal_observations_1" "1"
      check_eq "$report" "cleanup_count_1" "1"
      check_eq "$report" "head_status_2" "302"
      check_eq "$report" "body_match_2" "true"
      check_eq "$report" "observation_outcome_2" "providerError:302"
      check_eq "$report" "terminal_observations_2" "1"
      check_eq "$report" "cleanup_count_2" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "2"
      check_openai_responses_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      check_openai_responses_request "$report" "$sync" "$port" 2 "application/json" \
        "$fixtures_dir/openai_responses/requests/finite.json"
      if grep -q '"/redirected"' "$sync/stub.json"; then
        failures+=("stub observed a /redirected request")
      fi
      ;;
    openai-responses-cleanup-once)
      check_eq "$report" "head_result" "ok:200"
      check_eq "$report" "first_chunk_nonempty" "true"
      check_eq "$report" "first_chunk_prefix" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_openai_responses_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/openai_responses/requests/stream.json"
      ;;
    unknown-provider-refusal)
      check_eq "$report" "credential_lookup_count_before_open" "0"
      check_eq "$report" "deepseek_credential_lookup_count_before_open" "0"
      check_eq "$report" "open_result" "error:refused:unsupported_parameter"
      check_eq "$report" "refused_error_code" "unsupported_parameter"
      check_eq "$report" "refused_error_param" "provider"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "result_calls" "0"
      check_eq "$report" "credential_lookup_count" "0"
      check_eq "$report" "deepseek_credential_lookup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    finite)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "usage_input" "10"
      check_eq "$report" "usage_output" "5"
      check_eq "$report" "usage_total" "15"
      check_eq "$report" "usage_cache_read" "4"
      check_eq "$report" "usage_reasoning" "2"
      check_eq "$report" "observed_model" "deepseek-chat"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "trailing_usage" "false"
      check_eq "$report" "response_bytes" "$(stat -c%s "$fixtures_dir/responses/finite.json")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      ;;
    finite-no-usage)
      check_finite_classification "$report" "$sync" "$port" "200" "success" \
        "deepseek-chat" "$fixtures_dir/responses/finite_no_usage.json" "response_marker"
      ;;
    finite-tool-call-no-text)
      check_finite_classification "$report" "$sync" "$port" "200" "success" \
        "deepseek-chat" "$fixtures_dir/responses/finite_tool_call.json" "response_marker"
      ;;
    finite-error-object)
      check_finite_classification "$report" "$sync" "$port" "200" \
        "providerError:none:synthetic_finite_error" "none" \
        "$fixtures_dir/responses/finite_error_object.json" "provider_message"
      ;;
    finite-malformed-empty)
      check_finite_classification "$report" "$sync" "$port" "200" "malformedStream" \
        "none" "$fixtures_dir/responses/finite_empty_object.json" ""
      ;;
    finite-malformed-invalid)
      check_finite_classification "$report" "$sync" "$port" "200" "malformedStream" \
        "none" "$fixtures_dir/responses/finite_invalid.json" ""
      ;;
    finite-non-200-error)
      check_finite_classification "$report" "$sync" "$port" "503" "providerError:503" \
        "none" "$fixtures_dir/responses/finite_error_object.json" "provider_message"
      ;;
    stream-pending-limit-exact-plus-one)
      check_eq "$report" "open_result" "ok:handle"
      check_eq "$report" "head_status" "200"
      check_eq "$report" "pre_breach_delivered_bytes" "$hard_breach_prefix_bytes"
      check_eq "$report" "pre_breach_prefix_match" "true"
      check_eq "$report" "pre_breach_next_error" "false"
      check_eq "$report" "live_after_exact" "true"
      check_eq "$report" "delivered_bytes" "$hard_breach_prefix_bytes"
      check_eq "$report" "delivered_matches_prefix" "true"
      check_eq "$report" "breach_next_matches_pending" "true"
      check_eq "$report" "subsequent_next_matches_pending" "true"
      check_eq "$report" "observation_outcome" "limitBreach"
      check_eq "$report" "outcome_breach" "$pending_breach_expected"
      check_eq "$report" "observation_response_bytes" "$hard_breach_prefix_bytes"
      check_eq "$report" "usage_availability" "partial"
      check_eq "$report" "usage_input" "11"
      check_eq "$report" "usage_output" "7"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "observed_model" "deepseek-chat"
      check_eq "$report" "sse_events" "1"
      check_eq "$report" "trailing_usage" "true"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "late_cancel_calls" "2"
      check_eq "$report" "late_cancel_preserved" "true"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    stream-pending-limit-crossing-chunk)
      check_eq "$report" "open_result" "ok:handle"
      check_eq "$report" "head_status" "200"
      check_eq "$report" "delivered_bytes" "$hard_breach_prefix_bytes"
      check_eq "$report" "delivered_matches_prefix" "true"
      check_eq "$report" "terminal_next_matches_pending" "true"
      check_eq "$report" "subsequent_next_matches_pending" "true"
      check_eq "$report" "observation_outcome" "limitBreach"
      check_eq "$report" "outcome_breach" "$pending_breach_expected"
      check_eq "$report" "observation_response_bytes" "$hard_breach_prefix_bytes"
      check_eq "$report" "usage_availability" "partial"
      check_eq "$report" "usage_input" "11"
      check_eq "$report" "usage_output" "7"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "observed_model" "deepseek-chat"
      check_eq "$report" "sse_events" "1"
      check_eq "$report" "trailing_usage" "true"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "late_cancel_calls" "2"
      check_eq "$report" "late_cancel_preserved" "true"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "open_result_2" "ok:handle"
      check_eq "$report" "head_status_2" "200"
      check_eq "$report" "pre_breach_delivered_bytes_2" "$hard_breach_prefix_bytes"
      check_eq "$report" "pre_breach_prefix_match_2" "true"
      check_eq "$report" "live_after_exact_2" "true"
      check_eq "$report" "breach_next_matches_pending_2" "true"
      check_eq "$report" "subsequent_next_matches_pending_2" "true"
      check_eq "$report" "delivered_bytes_2" "$hard_breach_prefix_bytes"
      check_eq "$report" "delivered_matches_prefix_2" "true"
      check_eq "$report" "observation_outcome_2" "limitBreach"
      check_eq "$report" "outcome_breach_2" "$pending_breach_expected"
      check_eq "$report" "observation_response_bytes_2" "$hard_breach_prefix_bytes"
      check_eq "$report" "usage_availability_2" "partial"
      check_eq "$report" "usage_input_2" "11"
      check_eq "$report" "usage_output_2" "7"
      check_eq "$report" "usage_total_2" "18"
      check_eq "$report" "observed_model_2" "deepseek-chat"
      check_eq "$report" "sse_events_2" "1"
      check_eq "$report" "trailing_usage_2" "true"
      check_eq "$report" "terminal_observations_2" "1"
      check_eq "$report" "result_calls_2" "2"
      check_eq "$report" "late_cancel_calls_2" "2"
      check_eq "$report" "late_cancel_preserved_2" "true"
      check_eq "$report" "cleanup_count_2" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "request_count" "2"
      check_eq "$report" "connection_count" "2"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      check_request "$report" "$sync" "$port" 2 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    stream-observation-pending-limit)
      for row in single split tie; do
        check_eq "$report" "open_result_${row}" "ok:handle"
        check_eq "$report" "head_status_${row}" "200"
        check_eq "$report" "delivered_bytes_${row}" "$observation_pending_prefix_bytes"
        check_eq "$report" "delivered_matches_prefix_${row}" "true"
        check_eq "$report" "terminal_next_matches_pending_${row}" "true"
        check_eq "$report" "subsequent_next_matches_pending_${row}" "true"
        check_eq "$report" "observation_outcome_${row}" "limitBreach"
        check_eq "$report" "outcome_breach_${row}" "$observation_pending_breach_expected"
        check_eq "$report" "terminal_observations_${row}" "1"
        check_eq "$report" "result_calls_${row}" "2"
        check_eq "$report" "late_cancel_calls_${row}" "2"
        check_eq "$report" "late_cancel_preserved_${row}" "true"
        check_eq "$report" "cleanup_count_${row}" "1"
        check_eq "$report" "credential_lookup_count_${row}" "1"
        check_eq "$report" "peer_closed_${row}" "true"
      done
      check_eq "$report" "pre_breach_delivered_bytes_split" \
        "$observation_pending_first8_bytes"
      check_eq "$report" "pre_breach_prefix_match_split" "true"
      check_eq "$report" "pre_breach_next_error_split" "false"
      check_eq "$report" "live_after_chunk_split" "true"
      check_eq "$report" "observation_response_bytes_single" "8"
      check_eq "$report" "observation_response_bytes_split" "8"
      check_eq "$report" "observation_response_bytes_tie" "12"
      check_eq "$report" "observation_truncated_single" "true"
      check_eq "$report" "observation_truncated_split" "true"
      check_eq "$report" "observation_truncated_tie" "false"
      check_eq "$report" "connection_count" "3"
      check_eq "$report" "request_count" "3"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "peer_closed" "true"
      check_eq "$report" "socket_end_calls" "0"
      check_eq "$report" "head_sent" "true"
      check_eq "$report" "bytes_after_close" "0"
      check_eq "$report" "request_1_peer_closed" "true"
      check_eq "$report" "request_2_peer_closed" "true"
      check_eq "$report" "request_3_peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      check_request "$report" "$sync" "$port" 2 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      check_request "$report" "$sync" "$port" 3 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    stream-observation-cap)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "delivered_bytes" \
        "$(stat -c%s "$fixtures_dir/responses/stream_usage.sse")"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "outcome_breach" "none"
      check_eq "$report" "observation_response_bytes" "520"
      check_eq "$report" "observation_truncated" "true"
      check_eq "$report" "usage_availability" "partial"
      check_eq "$report" "usage_input" "11"
      check_eq "$report" "usage_output" "7"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "observed_model" "deepseek-chat"
      check_eq "$report" "sse_events" "2"
      check_eq "$report" "trailing_usage" "true"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    stream-pair)
      check_eq "$report" "first_finite_outcome" "success"
      check_eq "$report" "first_finite_body_match" "true"
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "usage_input" "11"
      check_eq "$report" "usage_output" "7"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "usage_cache_read" "3"
      check_eq "$report" "usage_reasoning" "2"
      check_eq "$report" "observed_model" "deepseek-chat"
      check_eq "$report" "sse_events" "3"
      check_eq "$report" "trailing_usage" "true"
      check_eq "$report" "response_bytes" "$(stat -c%s "$fixtures_dir/responses/stream_usage.sse")"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "request_count" "2"
      check_eq "$report" "tls_handshake_failures" "0"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      check_request "$report" "$sync" "$port" 2 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    tls-trusted|api-version)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observation_outcome" "success"
      check_eq "$report" "usage_availability" "complete"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      if [[ "$scenario" == "api-version" ]]; then
        check_eq "$report" "deployment_api_version" "v-syn-2026-01"
      fi
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      ;;
    tls-unknown-ca|tls-wrong-host)
      check_eq "$report" "head_result" "error:tlsFailure"
      check_eq "$report" "observation_outcome" "transportFailure"
      check_eq "$report" "success_observations" "0"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "1"
      ;;
    cancel-opening)
      check_eq "$report" "observed_request" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "head_result" "error:cancelled"
      check_eq "$report" "next_result" "error:cancelled"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      ;;
    cancel-pending-head)
      check_eq "$report" "observed_head_sent" "true"
      check_eq "$report" "head_sent" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "head_result" "error:cancelled"
      check_eq "$report" "next_result" "error:cancelled"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    early-scope-exit)
      check_eq "$report" "callback_result" "early-return"
      check_eq "$report" "head_result" "ok:200"
      check_eq "$report" "first_chunk_nonempty" "true"
      check_eq "$report" "first_chunk_prefix" "true"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_eq "$report" "bytes_after_close" "0"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    deadline-race)
      check_eq "$report" "deadline_head_result" "error:deadline"
      check_eq "$report" "deadline_observation_outcome" "deadline"
      check_eq "$report" "deadline_terminal_observations" "1"
      check_eq "$report" "deadline_result_calls" "2"
      check_eq "$report" "deadline_cleanup_count" "1"
      check_eq "$report" "deadline_signalled" "true"
      check_eq "$report" "control_head_status" "200"
      check_eq "$report" "control_body_match" "true"
      check_eq "$report" "control_observation_outcome" "success"
      check_eq "$report" "control_later_outcome" "success"
      check_eq "$report" "control_terminal_observations" "1"
      check_eq "$report" "control_cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "request_count" "2"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      check_request "$report" "$sync" "$port" 2 "application/json" \
        "$fixtures_dir/requests/finite.json"
      ;;
    one-post)
      check_eq "$report" "head_status_1" "503"
      check_eq "$report" "body_match_1" "true"
      check_eq "$report" "observation_outcome_1" "providerError:503"
      check_eq "$report" "terminal_observations_1" "1"
      check_eq "$report" "cleanup_count_1" "1"
      check_eq "$report" "head_status_2" "302"
      check_eq "$report" "body_match_2" "true"
      check_eq "$report" "observation_outcome_2" "providerError:302"
      check_eq "$report" "terminal_observations_2" "1"
      check_eq "$report" "cleanup_count_2" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "request_count" "2"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      check_request "$report" "$sync" "$port" 2 "application/json" \
        "$fixtures_dir/requests/finite.json"
      if grep -q '"/redirected"' "$sync/stub.json"; then
        failures+=("stub observed a /redirected request")
      fi
      ;;
    cleanup-once)
      check_eq "$report" "head_result" "ok:200"
      check_eq "$report" "first_chunk_nonempty" "true"
      check_eq "$report" "first_chunk_prefix" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "observation_outcome" "cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    credential-refusal)
      check_eq "$report" "open_result_1" "error:credential:missing"
      check_eq "$report" "open_result_2" "error:credential:refused"
      check_eq "$report" "credential_lookup_count_1" "1"
      check_eq "$report" "credential_lookup_count_2" "2"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "handle_obtained_1" "false"
      check_eq "$report" "handle_obtained_2" "false"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    finite-limit)
      check_eq "$report" "finite_max_response_bytes" "32"
      check_eq "$report" "open_result" "ok:handle"
      check_eq "$report" "head_status" "200"
      check_eq "$report" "head_headers" "Content-Type: application/json, Content-Length: $(stat -c%s "$fixtures_dir/responses/finite.json"), Connection: close"
      check_eq "$report" "head_content_type" "application/json"
      check_eq "$report" "head_content_length" "$(stat -c%s "$fixtures_dir/responses/finite.json")"
      check_eq "$report" "next_result" "error:bodyTooLarge:33"
      check_eq "$report" "observation_outcome" "limitBreach"
      check_eq "$report" "response_bytes" "33"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "connection_count" "1"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "peer_closed" "true"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
    refused-admission)
      check_eq "$report" "credential_lookup_count_before_open" "0"
      check_eq "$report" "open_result" "error:refused:unsupported_header"
      check_eq "$report" "refused_error_code" "unsupported_header"
      check_eq "$report" "refused_error_param" "none"
      check_eq "$report" "credential_lookup_count" "0"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "cleanup_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      check_eq "$report" "error_text_url_absent" "true"
      check_eq "$report" "error_text_secret_absent" "true"
      check_eq "$report" "error_text_request_body_absent" "true"
      check_eq "$report" "error_text_response_payload_absent" "true"
      check_eq "$report" "error_text_provider_prose_absent" "true"
      check_eq "$report" "error_text_header_name_absent" "true"
      check_eq "$report" "error_text_header_value_absent" "true"
      check_eq "$report" "control_url_detector" "true"
      check_eq "$report" "control_secret_detector" "true"
      check_eq "$report" "control_request_body_detector" "true"
      check_eq "$report" "control_response_payload_detector" "true"
      check_eq "$report" "control_provider_prose_detector" "true"
      check_eq "$report" "control_header_name_detector" "true"
      check_eq "$report" "control_header_value_detector" "true"
      check_eq "$report" "prose_markers_absent" "true"
      check_eq "$report" "prose_marker_controls" "true"
      ;;
  esac

  if (( ${#failures[@]} == 0 )); then
    printf 'PASS %s\n' "$scenario"
    return 0
  fi
  printf 'FAIL %s: %s\n' "$scenario" "$(IFS='; '; printf '%s' "${failures[*]}")" >&2
  if [[ -s "$sync/check.err" ]]; then
    sed 's/^/  stderr: /' "$sync/check.err" >&2
  fi
  return 1
}

run_closure() {
  local out="$tmp_dir/closure.out"
  if ! (cd "$pkg_dir" && lake exe client-import-closure-check) >"$out" 2>&1; then
    printf 'FAIL closure: client-import-closure-check exited nonzero\n' >&2
    sed 's/^/  /' "$out" >&2
    return 1
  fi
  if grep -q '^FAIL ' "$out"; then
    printf 'FAIL closure: %s\n' "$(grep '^FAIL ' "$out" | tr '\n' ';')" >&2
    return 1
  fi
  local last
  last="$(tail -n 1 "$out")"
  if [[ "$last" != "client-leanin import closure check: all assertions passed" ]]; then
    printf "FAIL closure: unexpected final line '%s'\n" "$last" >&2
    return 1
  fi
  printf 'PASS closure\n'
  return 0
}

if [[ "$needs_check" == yes ]]; then
  if ! (cd "$pkg_dir" && lake build client-check) >"$tmp_dir/build-check.log" 2>&1; then
    printf 'FAIL client-check: build failed\n' >&2
    tail -n 40 "$tmp_dir/build-check.log" >&2 || true
    exit 1
  fi
fi
if [[ "$needs_closure" == yes ]]; then
  if ! (cd "$pkg_dir" && lake build client-import-closure-check) >"$tmp_dir/build-closure.log" 2>&1; then
    printf 'FAIL client-import-closure-check: build failed\n' >&2
    tail -n 40 "$tmp_dir/build-closure.log" >&2 || true
    exit 1
  fi
fi

if [[ "$needs_check" == yes ]]; then
  make_certs
fi

failed=0
for scenario in "${scenarios[@]}"; do
  if [[ "$scenario" == closure ]]; then
    if ! run_closure; then
      failed=1
    fi
  else
    if ! run_scenario "$scenario"; then
      failed=1
    fi
  fi
done

if (( failed != 0 )); then
  exit 1
fi
printf 'PASS client\n'
