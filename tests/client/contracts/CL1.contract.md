# Finite DeepSeek exchange and optional apiVersion metadata

The `packages/client-leanin` package exposes the public `LlmClientLeanin.Client` /
`ExchangeHandle` API over a loopback TLS stub, and `tests/client/run.sh` drives the
`client-check` executable against scripted scenarios, validating both the Lean `name=value`
report and the stub's recorded wire, connection and TLS observations and printing
`PASS <scenario>` or `FAIL <scenario>: <detail>` lines.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh finite api-version
```

### CL1 — A finite DeepSeek exchange observes the bounded response and usage while optional apiVersion stays metadata

**Actor.** A LeanIn client program (`client-check`, scenarios `finite` and `api-version`) run by
`tests/client/run.sh` in the pinned dev shell against a scripted loopback TLS stub; the stub
plays the upstream peer and records the received HTTP request bytes, header order, method,
path, body bytes, connection and TLS observations. The check prints `name=value` observations
and exits nonzero on any failed assertion; `run.sh` validates both the check and stub reports.

**Boundary.** The public `LlmClientLeanin.Client` / `ExchangeHandle` API
(`Client.openExchange`, `ExchangeHandle.head`, `next`, `result`, `cleanupCount`) and the stub's
recorded wire, connection and TLS observations. `ClientConfig` supplies the synthetic deployment
registry (origin `https://127.0.0.1:<port>`, requested model `deepseek-chat`,
`apiVersion := some "v-syn-2026-01"`, usage role `.owner`), a credential store that counts
lookups and returns the synthetic secret `sk-synthetic-client-test`, and `caFile := ca.crt`. No
real provider, network, model, or clock is reached.

**Given.** The package and test harness exist; `run.sh` generates a runtime test CA `ca.crt` and
leaf `leaf.crt` signed by it with SAN `IP:127.0.0.1,DNS:localhost`, starts the stub serving that
leaf, and reads `tests/client/fixtures/requests/finite.json` (114 bytes) and
`tests/client/fixtures/responses/finite.json` (394 bytes). The deployment registry used by every
scenario carries `apiVersion := some "v-syn-2026-01"`; the `api-version` scenario additionally
emits `deployment_api_version=v-syn-2026-01`.

**When.** From the repository root the client runs the focused command above:
`tests/client/run.sh finite api-version`.

**Then.** The command exits 0, prints `PASS finite`, `PASS api-version` and final
`PASS client`, and prints no `FAIL` line; the two scenarios' validated reports establish:

1. **Observed wire request for both scenarios (request 1), bound to the fixtures.** The stub
   report equals `request_1_method=POST`, `request_1_path=/chat/completions` (no query string),
   `request_1_header_names=Host,Authorization,Content-Type,Accept,Content-Length` (the exact
   observed wire order emitted by the pinned H1 renderer; the request model's allowlisted header
   set is exactly these five headers, each once), `request_1_header_count=5`,
   `request_1_authorization_count=1`,
   `request_1_authorization=Bearer sk-synthetic-client-test`,
   `request_1_accept=application/json`, `request_1_host=127.0.0.1:<port>`,
   `request_1_content_length` equal to the byte size of `requests/finite.json` (114), and
   `request_1_body_size` equal to 114; `cmp` confirms `request-1.body` is byte-identical to
   `requests/finite.json` (body bytes unchanged).
1. **Finite response and terminal observation (`finite`).** The check report equals
   `scenario=finite`, `head_status=200`, `body_match=true` (exact response body bytes equal
   `responses/finite.json`), `observation_outcome=success`, `usage_availability=complete`,
   `usage_input=10`, `usage_output=5`, `usage_total=15`, `usage_cache_read=4`,
   `usage_reasoning=2` (nested cache/reasoning kept separate and not summed into input/output),
   `observed_model=deepseek-chat`, `sse_events=0`, `trailing_usage=false`, `response_bytes` equal
   to the byte size of `responses/finite.json` (394), `terminal_observations=1` (the two `result`
   calls return the same single observation), `result_calls=2`, `cleanup_count=1`,
   `credential_lookup_count=1`, `request_count=1`, `tls_handshake_failures=0`.
1. **Optional apiVersion remains metadata (`api-version`).** The check report equals
   `scenario=api-version`, `deployment_api_version=v-syn-2026-01`, `head_status=200`,
   `body_match=true`, `observation_outcome=success`, `usage_availability=complete`,
   `terminal_observations=1`, `result_calls=2`, `cleanup_count=1`,
   `credential_lookup_count=1`, `request_count=1`, `tls_handshake_failures=0`; and the
   request-1 relation of paragraph 1 holds unchanged (same `POST /chat/completions`, same exact
   five-header wire list and order with no version header, no query string, same body bytes).

**Why.** A no-server LeanIn program must submit a native finite DeepSeek request over loopback
TLS, observe byte-identical bounded response bytes and separate usage counts with one terminal
observation and one cleanup, and keep optional `apiVersion` out of the wire when the core
defines no version header or query form; the contract binds the actual received wire bytes
rather than the internal request model order.

**Reachability.** `new surface` at base `e88772605dde4b5c640ff4172e024dfe0c65a7ea`: the
`LlmClientLeanin` package, its `Client`/`ExchangeHandle` API, the `client-check` executable, the
`tests/client/run.sh` harness, the stub and fixtures are absent under any name at that revision.
