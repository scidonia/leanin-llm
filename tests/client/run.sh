#!/usr/bin/env bash
# Client behavior suite: loopback TLS stub + LeanIn client check executable.
#
# Invoked from the repository root inside the pinned dev shell:
#   nix develop "path:$PWD" -c bash tests/client/run.sh [scenario ...]
#
# With no arguments it runs every scenario plus the compiler-resolved import closure check.
# Scenarios: finite, finite-no-usage, finite-tool-call-no-text, finite-error-object,
# finite-malformed-empty, finite-malformed-invalid, finite-non-200-error,
# stream-pending-limit-exact-plus-one, stream-pending-limit-crossing-chunk,
# stream-observation-cap, stream-pair, tls-trusted,
# api-version, tls-unknown-ca, tls-wrong-host, cancel-opening, cancel-pending-head,
# early-scope-exit, deadline-race, one-post, cleanup-once, credential-refusal, finite-limit,
# refused-admission, record-finite, record-stream, record-cancel-opening,
# record-early-scope-exit, record-deadline, record-tls-failure, record-malformed-failure,
# record-limit-breach, record-refused-predispatch, record-parent-ingress, record-concurrent,
# record-payload-free, record-containment, record-noop-parity, closure.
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

all_scenarios=(finite finite-no-usage finite-tool-call-no-text finite-error-object
  finite-malformed-empty finite-malformed-invalid finite-non-200-error
  stream-pending-limit-exact-plus-one stream-pending-limit-crossing-chunk
  stream-observation-cap
  stream-pair tls-trusted api-version tls-unknown-ca tls-wrong-host
  cancel-opening cancel-pending-head early-scope-exit deadline-race one-post cleanup-once
  credential-refusal finite-limit refused-admission
  record-finite record-stream record-cancel-opening record-early-scope-exit record-deadline
  record-tls-failure record-malformed-failure record-limit-breach record-refused-predispatch
  record-parent-ingress record-concurrent record-payload-free record-containment
  record-noop-parity closure)
if [[ $# -eq 0 ]]; then
  scenarios=("${all_scenarios[@]}")
else
  scenarios=("$@")
fi

needs_check=no
needs_closure=no
for scenario in "${scenarios[@]}"; do
  case "$scenario" in
    finite|finite-no-usage|finite-tool-call-no-text|finite-error-object|\
      finite-malformed-empty|finite-malformed-invalid|finite-non-200-error|\
      stream-pending-limit-exact-plus-one|stream-pending-limit-crossing-chunk|\
      stream-observation-cap|\
      stream-pair|tls-trusted|api-version|tls-unknown-ca|tls-wrong-host|cancel-opening|\
      cancel-pending-head|early-scope-exit|deadline-race|one-post|cleanup-once|\
      credential-refusal|finite-limit|refused-admission|\
      record-finite|record-stream|record-cancel-opening|record-early-scope-exit|\
      record-deadline|record-tls-failure|record-malformed-failure|record-limit-breach|\
      record-refused-predispatch|record-parent-ingress|record-concurrent|\
      record-payload-free|record-containment|record-noop-parity) needs_check=yes ;;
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

check_owned_hook_cycle() {
  local report="$1" mode="$2" ingress_outcome="$3" outcome="$4"
  check_eq "$report" "ingress_start_count" "1"
  check_eq "$report" "ingress_surface" "client"
  check_eq "$report" "ingress_start_handle_some" "true"
  check_eq "$report" "attempt_start_count" "1"
  check_eq "$report" "attempt_end_count" "1"
  check_eq "$report" "ingress_end_count" "1"
  check_eq "$report" "attempt_provider" "deepseek"
  check_eq "$report" "attempt_operation" "chatCompletions"
  check_eq "$report" "attempt_mode" "$mode"
  check_eq "$report" "attempt_usage_role" "owner"
  check_eq "$report" "attempt_deployment_id" "deepseek-synthetic"
  check_eq "$report" "attempt_parent_matches_ingress" "true"
  check_eq "$report" "attempt_start_handle_some" "true"
  check_eq "$report" "attempt_end_handle_matches_start" "true"
  check_eq "$report" "attempt_end_observation_equals_result" "true"
  check_eq "$report" "ingress_end_matches_start" "true"
  check_eq "$report" "ingress_end_token_matches" "true"
  check_eq "$report" "ingress_end_outcome" "$ingress_outcome"
  check_eq "$report" "ingress_end_mode" "$mode"
  check_eq "$report" "event_order" "ingressStart,attemptStart,attemptEnd,ingressEnd"
  check_eq "$report" "late_hook_counts_unchanged" "true"
  check_eq "$report" "hook_records_payload_absent" "true"
  check_eq "$report" "hook_records_marker_controls" "true"
  check_eq "$report" "hook_benign_control_present" "true"
  check_eq "$report" "observation_outcome" "$outcome"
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
    tls-unknown-ca|record-tls-failure) cert_name="unknown-leaf" ;;
    tls-wrong-host) cert_name="wrong" ;;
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
    tls-unknown-ca|tls-wrong-host|record-tls-failure)
      wait_stub "$sync" tls_handshake_failures 1 ;;
    cancel-opening|cancel-pending-head|early-scope-exit|deadline-race|cleanup-once|finite-limit|\
      stream-pending-limit-exact-plus-one|stream-pending-limit-crossing-chunk|\
      stream-observation-cap|record-cancel-opening|record-early-scope-exit|record-deadline|\
      record-limit-breach)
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
    stream-observation-cap)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "delivered_bytes" \
        "$(stat -c%s "$fixtures_dir/responses/stream_usage.sse")"
      check_eq "$report" "observation_outcome" "limitBreach"
      check_eq "$report" "outcome_breach" "responseBytes:521:520"
      check_eq "$report" "observation_response_bytes" "520"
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
    record-finite)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observed_model" "deepseek-chat"
      check_eq "$report" "usage_input" "10"
      check_eq "$report" "usage_output" "5"
      check_eq "$report" "usage_total" "15"
      check_eq "$report" "usage_cache_read" "4"
      check_eq "$report" "usage_reasoning" "2"
      check_eq "$report" "sse_events" "0"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_owned_hook_cycle "$report" "finite" "completed" "success"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      ;;
    record-stream)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "observed_model" "deepseek-chat"
      check_eq "$report" "usage_input" "11"
      check_eq "$report" "usage_output" "7"
      check_eq "$report" "usage_total" "18"
      check_eq "$report" "usage_cache_read" "3"
      check_eq "$report" "usage_reasoning" "2"
      check_eq "$report" "sse_events" "3"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_owned_hook_cycle "$report" "stream" "completed" "success"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    record-cancel-opening)
      check_eq "$report" "observed_request" "true"
      check_eq "$report" "cancel_calls" "2"
      check_eq "$report" "head_result" "error:cancelled"
      check_eq "$report" "next_result" "error:cancelled"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_owned_hook_cycle "$report" "finite" "cancelled" "cancelled"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      ;;
    record-early-scope-exit)
      check_eq "$report" "callback_result" "early-return"
      check_eq "$report" "head_result" "ok:200"
      check_eq "$report" "first_chunk_nonempty" "true"
      check_eq "$report" "first_chunk_prefix" "true"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_owned_hook_cycle "$report" "stream" "cancelled" "cancelled"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_eq "$report" "bytes_after_close" "0"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    record-deadline)
      check_eq "$report" "head_result" "error:deadline"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "cleanup_count_repeat" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_owned_hook_cycle "$report" "finite" "deadline" "deadline"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      ;;
    record-tls-failure)
      check_eq "$report" "head_result" "error:tlsFailure"
      check_eq "$report" "success_observations" "0"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_owned_hook_cycle "$report" "finite" "failed" "transportFailure"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "tls_handshake_failures" "1"
      ;;
    record-malformed-failure)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_owned_hook_cycle "$report" "finite" "failed" "malformedStream"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "tls_handshake_failures" "0"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      ;;
    record-limit-breach)
      check_eq "$report" "head_status" "200"
      check_eq "$report" "body_match" "true"
      check_eq "$report" "delivered_bytes" \
        "$(stat -c%s "$fixtures_dir/responses/stream_usage.sse")"
      check_eq "$report" "outcome_breach" "responseBytes:521:520"
      check_eq "$report" "observation_response_bytes" "520"
      check_eq "$report" "terminal_observations" "1"
      check_eq "$report" "result_calls" "2"
      check_eq "$report" "cleanup_count" "1"
      check_eq "$report" "credential_lookup_count" "1"
      check_owned_hook_cycle "$report" "stream" "limitBreach" "limitBreach"
      check_eq "$report" "request_count" "1"
      check_eq "$report" "peer_closed" "true"
      check_request "$report" "$sync" "$port" 1 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    record-refused-predispatch)
      check_eq "$report" "open_result_1" "error:refused:unsupported_header"
      check_eq "$report" "open_result_2" "error:credential:missing"
      check_eq "$report" "ingress_start_count_1" "1"
      check_eq "$report" "ingress_surface_1" "client"
      check_eq "$report" "ingress_start_handle_some_1" "true"
      check_eq "$report" "ingress_end_count_1" "1"
      check_eq "$report" "ingress_end_matches_start_1" "true"
      check_eq "$report" "ingress_end_outcome_1" "refused"
      check_eq "$report" "ingress_end_mode_1" "none"
      check_eq "$report" "attempt_start_count_1" "0"
      check_eq "$report" "attempt_end_count_1" "0"
      check_eq "$report" "credential_lookup_count_1" "0"
      check_eq "$report" "ingress_start_count_2" "1"
      check_eq "$report" "ingress_surface_2" "client"
      check_eq "$report" "ingress_start_handle_some_2" "true"
      check_eq "$report" "ingress_end_count_2" "1"
      check_eq "$report" "ingress_end_matches_start_2" "true"
      check_eq "$report" "ingress_end_outcome_2" "refused"
      check_eq "$report" "ingress_end_mode_2" "none"
      check_eq "$report" "attempt_start_count_2" "0"
      check_eq "$report" "attempt_end_count_2" "0"
      check_eq "$report" "credential_lookup_count_2" "1"
      check_eq "$report" "ingress_start_total" "2"
      check_eq "$report" "ingress_end_total" "2"
      check_eq "$report" "attempt_start_total" "0"
      check_eq "$report" "attempt_end_total" "0"
      check_eq "$report" "event_order" "ingressStart,ingressEnd,ingressStart,ingressEnd"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "credential_lookup_count" "1"
      check_eq "$report" "hook_records_payload_absent" "true"
      check_eq "$report" "hook_records_marker_controls" "true"
      check_eq "$report" "hook_benign_control_present" "true"
      check_eq "$report" "request_count" "0"
      check_eq "$report" "connection_count" "0"
      check_eq "$report" "tls_handshake_failures" "0"
      ;;
    record-parent-ingress)
      check_eq "$report" "ingress_start_count" "0"
      check_eq "$report" "ingress_end_count" "0"
      check_eq "$report" "attempt_start_count" "2"
      check_eq "$report" "attempt_end_count" "2"
      check_eq "$report" "event_order" "attemptStart,attemptEnd,attemptStart,attemptEnd"
      check_eq "$report" "late_hook_counts_unchanged" "true"
      check_eq "$report" "head_status_1" "200"
      check_eq "$report" "body_match_1" "true"
      check_eq "$report" "attempt_parent_matches_supplied_1" "true"
      check_eq "$report" "attempt_parent_token_1" "4242"
      check_eq "$report" "attempt_mode_1" "finite"
      check_eq "$report" "attempt_provider_1" "deepseek"
      check_eq "$report" "attempt_operation_1" "chatCompletions"
      check_eq "$report" "attempt_usage_role_1" "owner"
      check_eq "$report" "attempt_deployment_id_1" "deepseek-synthetic"
      check_eq "$report" "attempt_start_handle_some_1" "true"
      check_eq "$report" "attempt_end_handle_matches_start_1" "true"
      check_eq "$report" "attempt_end_observation_equals_result_1" "true"
      check_eq "$report" "observation_outcome_1" "success"
      check_eq "$report" "observed_model_1" "deepseek-chat"
      check_eq "$report" "usage_availability_1" "complete"
      check_eq "$report" "usage_input_1" "10"
      check_eq "$report" "usage_output_1" "5"
      check_eq "$report" "usage_total_1" "15"
      check_eq "$report" "usage_cache_read_1" "4"
      check_eq "$report" "usage_reasoning_1" "2"
      check_eq "$report" "sse_events_1" "0"
      check_eq "$report" "trailing_usage_1" "false"
      check_eq "$report" "terminal_observations_1" "1"
      check_eq "$report" "result_calls_1" "2"
      check_eq "$report" "cleanup_count_1" "1"
      check_eq "$report" "credential_lookup_count_1" "1"
      check_eq "$report" "head_status_2" "200"
      check_eq "$report" "body_match_2" "true"
      check_eq "$report" "attempt_parent_matches_supplied_2" "true"
      check_eq "$report" "attempt_parent_token_2" "4243"
      check_eq "$report" "attempt_mode_2" "stream"
      check_eq "$report" "attempt_provider_2" "deepseek"
      check_eq "$report" "attempt_operation_2" "chatCompletions"
      check_eq "$report" "attempt_usage_role_2" "owner"
      check_eq "$report" "attempt_deployment_id_2" "deepseek-synthetic"
      check_eq "$report" "attempt_start_handle_some_2" "true"
      check_eq "$report" "attempt_end_handle_matches_start_2" "true"
      check_eq "$report" "attempt_end_observation_equals_result_2" "true"
      check_eq "$report" "observation_outcome_2" "success"
      check_eq "$report" "observed_model_2" "deepseek-chat"
      check_eq "$report" "usage_availability_2" "complete"
      check_eq "$report" "usage_input_2" "11"
      check_eq "$report" "usage_output_2" "7"
      check_eq "$report" "usage_total_2" "18"
      check_eq "$report" "usage_cache_read_2" "3"
      check_eq "$report" "usage_reasoning_2" "2"
      check_eq "$report" "sse_events_2" "3"
      check_eq "$report" "trailing_usage_2" "true"
      check_eq "$report" "terminal_observations_2" "1"
      check_eq "$report" "result_calls_2" "2"
      check_eq "$report" "cleanup_count_2" "1"
      check_eq "$report" "credential_lookup_count_2" "2"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "request_count" "2"
      check_eq "$report" "connection_count" "2"
      check_eq "$report" "tls_handshake_failures" "0"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      check_request "$report" "$sync" "$port" 2 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    record-concurrent)
      check_eq "$report" "ingress_start_count" "2"
      check_eq "$report" "attempt_start_count" "2"
      check_eq "$report" "attempt_end_count" "2"
      check_eq "$report" "ingress_end_count" "2"
      check_eq "$report" "starts_precede_ends" "true"
      check_eq "$report" "start_handles_some" "true"
      check_eq "$report" "ingress_tokens_distinct" "true"
      check_eq "$report" "attempt_tokens_distinct" "true"
      check_eq "$report" "ingress_handle_bijection" "true"
      check_eq "$report" "attempt_handle_bijection" "true"
      check_eq "$report" "attempt_modes_partitioned" "true"
      check_eq "$report" "attempt_finite_count" "1"
      check_eq "$report" "attempt_stream_count" "1"
      check_eq "$report" "ingress_end_modes_partitioned" "true"
      check_eq "$report" "ingress_end_finite_count" "1"
      check_eq "$report" "ingress_end_stream_count" "1"
      check_eq "$report" "ingress_outcomes_completed" "true"
      check_eq "$report" "attempt_end_outcomes_success" "true"
      check_eq "$report" "finite_ingress_handle_ends_once" "true"
      check_eq "$report" "stream_ingress_handle_ends_once" "true"
      check_eq "$report" "finite_attempt_handle_ends_once" "true"
      check_eq "$report" "stream_attempt_handle_ends_once" "true"
      check_eq "$report" "finite_attempt_parent_matches_finite_ingress" "true"
      check_eq "$report" "stream_attempt_parent_matches_stream_ingress" "true"
      check_eq "$report" "finite_attempt_parent_not_stream_ingress" "true"
      check_eq "$report" "stream_attempt_parent_not_finite_ingress" "true"
      check_eq "$report" "finite_attempt_end_observation_equals_result" "true"
      check_eq "$report" "stream_attempt_end_observation_equals_result" "true"
      check_eq "$report" "finite_attempt_end_observation_differs_stream" "true"
      check_eq "$report" "stream_attempt_end_observation_differs_finite" "true"
      check_eq "$report" "attempt_end_observations_match_results" "true"
      check_eq "$report" "finite_stream_attempt_handles_distinct" "true"
      check_eq "$report" "finite_stream_ingress_handles_distinct" "true"
      check_eq "$report" "late_hook_counts_unchanged" "true"
      check_eq "$report" "head_status_finite" "200"
      check_eq "$report" "head_status_stream" "200"
      check_eq "$report" "body_matches_finite" "true"
      check_eq "$report" "body_matches_stream" "true"
      check_eq "$report" "finite_observation_outcome" "success"
      check_eq "$report" "finite_observed_model" "deepseek-chat"
      check_eq "$report" "finite_usage_availability" "complete"
      check_eq "$report" "finite_usage_input" "10"
      check_eq "$report" "finite_usage_output" "5"
      check_eq "$report" "finite_usage_total" "15"
      check_eq "$report" "finite_usage_cache_read" "4"
      check_eq "$report" "finite_usage_reasoning" "2"
      check_eq "$report" "finite_sse_events" "0"
      check_eq "$report" "finite_trailing_usage" "false"
      check_eq "$report" "stream_observation_outcome" "success"
      check_eq "$report" "stream_observed_model" "deepseek-chat"
      check_eq "$report" "stream_usage_availability" "complete"
      check_eq "$report" "stream_usage_input" "11"
      check_eq "$report" "stream_usage_output" "7"
      check_eq "$report" "stream_usage_total" "18"
      check_eq "$report" "stream_usage_cache_read" "3"
      check_eq "$report" "stream_usage_reasoning" "2"
      check_eq "$report" "stream_sse_events" "3"
      check_eq "$report" "stream_trailing_usage" "true"
      check_eq "$report" "result_observations_distinct" "true"
      check_eq "$report" "terminal_observations_finite" "1"
      check_eq "$report" "terminal_observations_stream" "1"
      check_eq "$report" "result_calls_finite" "2"
      check_eq "$report" "result_calls_stream" "2"
      check_eq "$report" "cleanup_count_finite" "1"
      check_eq "$report" "cleanup_count_stream" "1"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "request_count" "2"
      check_eq "$report" "connection_count" "2"
      check_eq "$report" "tls_handshake_failures" "0"
      local accept1 accept2
      accept1="$(getv "$report" "request_1_accept")"
      accept2="$(getv "$report" "request_2_accept")"
      if [[ "$accept1" == "application/json" && "$accept2" == "text/event-stream" ]]; then
        check_request "$report" "$sync" "$port" 1 "application/json" \
          "$fixtures_dir/requests/finite.json"
        check_request "$report" "$sync" "$port" 2 "text/event-stream" \
          "$fixtures_dir/requests/stream.json"
      elif [[ "$accept1" == "text/event-stream" && "$accept2" == "application/json" ]]; then
        check_request "$report" "$sync" "$port" 1 "text/event-stream" \
          "$fixtures_dir/requests/stream.json"
        check_request "$report" "$sync" "$port" 2 "application/json" \
          "$fixtures_dir/requests/finite.json"
      else
        failures+=("requests are not one application/json and one text/event-stream: request_1_accept='$accept1' request_2_accept='$accept2'")
      fi
      ;;
    record-payload-free)
      check_eq "$report" "head_status_1" "200"
      check_eq "$report" "body_match_1" "true"
      check_eq "$report" "observation_outcome_1" "success"
      check_eq "$report" "observed_model_1" "deepseek-chat"
      check_eq "$report" "usage_availability_1" "complete"
      check_eq "$report" "usage_input_1" "10"
      check_eq "$report" "usage_output_1" "5"
      check_eq "$report" "usage_total_1" "15"
      check_eq "$report" "usage_cache_read_1" "4"
      check_eq "$report" "usage_reasoning_1" "2"
      check_eq "$report" "sse_events_1" "0"
      check_eq "$report" "trailing_usage_1" "false"
      check_eq "$report" "terminal_observations_1" "1"
      check_eq "$report" "result_calls_1" "2"
      check_eq "$report" "cleanup_count_1" "1"
      check_eq "$report" "head_status_2" "200"
      check_eq "$report" "body_match_2" "true"
      check_eq "$report" "observation_outcome_2" "success"
      check_eq "$report" "observed_model_2" "deepseek-chat"
      check_eq "$report" "usage_availability_2" "complete"
      check_eq "$report" "usage_input_2" "11"
      check_eq "$report" "usage_output_2" "7"
      check_eq "$report" "usage_total_2" "18"
      check_eq "$report" "usage_cache_read_2" "3"
      check_eq "$report" "usage_reasoning_2" "2"
      check_eq "$report" "sse_events_2" "3"
      check_eq "$report" "trailing_usage_2" "true"
      check_eq "$report" "terminal_observations_2" "1"
      check_eq "$report" "result_calls_2" "2"
      check_eq "$report" "cleanup_count_2" "1"
      check_eq "$report" "open_result_3" "error:refused:unsupported_header"
      check_eq "$report" "handle_count" "0"
      check_eq "$report" "credential_lookup_count" "2"
      check_eq "$report" "ingress_start_count" "3"
      check_eq "$report" "ingress_end_count" "3"
      check_eq "$report" "attempt_start_count" "2"
      check_eq "$report" "attempt_end_count" "2"
      check_eq "$report" "hook_records_include_pairs" "true"
      check_eq "$report" "hook_records_payload_absent" "true"
      check_eq "$report" "hook_records_marker_controls" "true"
      check_eq "$report" "hook_benign_control_present" "true"
      check_eq "$report" "payload_free_fields" "true"
      check_eq "$report" "request_count" "2"
      check_eq "$report" "connection_count" "2"
      check_eq "$report" "tls_handshake_failures" "0"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      check_request "$report" "$sync" "$port" 2 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      ;;
    record-containment)
      check_eq "$report" "control_finite_outcome" "success"
      check_eq "$report" "control_finite_body_match" "true"
      check_eq "$report" "control_finite_cleanup_count" "1"
      check_eq "$report" "control_stream_outcome" "success"
      check_eq "$report" "control_stream_body_match" "true"
      check_eq "$report" "control_stream_cleanup_count" "1"
      check_eq "$report" "raw_controls_throw" "true"
      check_eq "$report" "throw_is_identical" "true"
      check_eq "$report" "throw_as_identical" "true"
      check_eq "$report" "throw_ie_identical" "true"
      check_eq "$report" "throw_ae_identical" "true"
      check_eq "$report" "throw_all_identical" "true"
      check_eq "$report" "throw_stream_identical" "true"
      check_eq "$report" "all_lookup_deltas_one" "true"
      check_eq "$report" "credential_lookup_count" "8"
      check_eq "$report" "throw_is_hooks_ok" "true"
      check_eq "$report" "throw_as_hooks_ok" "true"
      check_eq "$report" "throw_ie_hooks_ok" "true"
      check_eq "$report" "throw_ae_hooks_ok" "true"
      check_eq "$report" "throw_all_hooks_ok" "true"
      check_eq "$report" "throw_stream_hooks_ok" "true"
      check_eq "$report" "hook_records_payload_absent" "true"
      check_eq "$report" "hook_records_marker_controls" "true"
      check_eq "$report" "hook_benign_control_present" "true"
      check_eq "$report" "request_count" "8"
      check_eq "$report" "connection_count" "8"
      check_eq "$report" "tls_handshake_failures" "0"
      for number in 1 2 3 4 5 6; do
        check_request "$report" "$sync" "$port" "$number" "application/json" \
          "$fixtures_dir/requests/finite.json"
      done
      for number in 7 8; do
        check_request "$report" "$sync" "$port" "$number" "text/event-stream" \
          "$fixtures_dir/requests/stream.json"
      done
      ;;
    record-noop-parity)
      check_eq "$report" "lookup_per_exchange_one" "true"
      check_eq "$report" "credential_lookup_count" "4"
      check_eq "$report" "default_finite_head_status" "200"
      check_eq "$report" "default_finite_body_match" "true"
      check_eq "$report" "default_finite_outcome" "success"
      check_eq "$report" "default_finite_observed_model" "deepseek-chat"
      check_eq "$report" "default_finite_usage_availability" "complete"
      check_eq "$report" "default_finite_usage_input" "10"
      check_eq "$report" "default_finite_usage_output" "5"
      check_eq "$report" "default_finite_usage_total" "15"
      check_eq "$report" "default_finite_usage_cache_read" "4"
      check_eq "$report" "default_finite_usage_reasoning" "2"
      check_eq "$report" "default_finite_sse_events" "0"
      check_eq "$report" "default_finite_trailing_usage" "false"
      check_eq "$report" "default_finite_terminal_observations" "1"
      check_eq "$report" "default_finite_result_calls" "2"
      check_eq "$report" "default_finite_cleanup_count" "1"
      check_eq "$report" "explicit_finite_head_status" "200"
      check_eq "$report" "explicit_finite_body_match" "true"
      check_eq "$report" "explicit_finite_outcome" "success"
      check_eq "$report" "explicit_finite_cleanup_count" "1"
      check_eq "$report" "finite_results_identical" "true"
      check_eq "$report" "default_stream_head_status" "200"
      check_eq "$report" "default_stream_body_match" "true"
      check_eq "$report" "default_stream_outcome" "success"
      check_eq "$report" "default_stream_observed_model" "deepseek-chat"
      check_eq "$report" "default_stream_usage_availability" "complete"
      check_eq "$report" "default_stream_usage_input" "11"
      check_eq "$report" "default_stream_usage_output" "7"
      check_eq "$report" "default_stream_usage_total" "18"
      check_eq "$report" "default_stream_usage_cache_read" "3"
      check_eq "$report" "default_stream_usage_reasoning" "2"
      check_eq "$report" "default_stream_sse_events" "3"
      check_eq "$report" "default_stream_trailing_usage" "true"
      check_eq "$report" "default_stream_terminal_observations" "1"
      check_eq "$report" "default_stream_result_calls" "2"
      check_eq "$report" "default_stream_cleanup_count" "1"
      check_eq "$report" "explicit_stream_head_status" "200"
      check_eq "$report" "explicit_stream_body_match" "true"
      check_eq "$report" "explicit_stream_outcome" "success"
      check_eq "$report" "explicit_stream_cleanup_count" "1"
      check_eq "$report" "stream_results_identical" "true"
      check_eq "$report" "request_count" "4"
      check_eq "$report" "tls_handshake_failures" "0"
      check_request "$report" "$sync" "$port" 1 "application/json" \
        "$fixtures_dir/requests/finite.json"
      check_request "$report" "$sync" "$port" 2 "application/json" \
        "$fixtures_dir/requests/finite.json"
      check_request "$report" "$sync" "$port" 3 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
      check_request "$report" "$sync" "$port" 4 "text/event-stream" \
        "$fixtures_dir/requests/stream.json"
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
