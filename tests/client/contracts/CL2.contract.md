# Streaming second exchange observes trailing usage and terminal outcome

The `packages/client-leanin` package exposes a finite exchange and a streaming exchange through
its public `LlmClientLeanin.Client` / `ExchangeHandle` API, and `tests/client/run.sh` drives the
`client-check` executable against a scripted loopback TLS stub for the `stream-pair` scenario,
validating both the Lean `name=value` report and the stub's recorded wire, connection and TLS
observations and printing `PASS <scenario>` or `FAIL <scenario>: <detail>` lines.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/client/run.sh stream-pair
```

### CL2 — A streaming second exchange delivers native SSE bytes in order and observes trailing usage with one terminal outcome

**Actor.** The LeanIn `client-check` program (scenario `stream-pair`) run by
`tests/client/run.sh` against the scripted loopback TLS stub; the check first runs a finite
exchange through `Client.runFinite` and then a streaming exchange through
`Client.openExchange`/`head`/`next`/`result`/`cleanupCount`; the stub serves the finite body on
connection 1 and chunked `200 text/event-stream` with the synthetic SSE fixture split across a
UTF-8/CRLF boundary on connection 2.

**Boundary.** The public `Client` / `ExchangeHandle` API and the stub's recorded requests,
headers, body bytes and TLS observations; same synthetic deployment registry
(`apiVersion := some "v-syn-2026-01"`), credential store and `caFile := ca.crt`. No real
provider, network, model, or clock is reached.

**Given.** Runtime `ca.crt` / `leaf.crt` (SAN `IP:127.0.0.1,DNS:localhost`); fixture
`requests/finite.json` (114 bytes) with `stream:false`; `requests/stream.json` (116 bytes) with
`stream:true`; `responses/finite.json` (394 bytes); `responses/stream_usage.sse` (526 bytes)
containing three `data:` events (model chunk with `finish_reason:"stop"`, trailing usage chunk
with `prompt_tokens:11`, `completion_tokens:7`, `total_tokens:18`, `prompt_cache_hit_tokens:3`,
`prompt_cache_miss_tokens:8`, `completion_tokens_details.reasoning_tokens:2`, then
`data: [DONE]`).

**When.** From the repository root the client runs the focused command above:
`tests/client/run.sh stream-pair`.

**Then.** The command exits 0, prints `PASS stream-pair` and final `PASS client`, and prints no
`FAIL` line; the validated check and stub reports establish:

1. **First exchange is finite.** `first_finite_outcome=success`,
   `first_finite_body_match=true` (the first response body bytes equal
   `responses/finite.json`), and request 1 has the wire relation in paragraph 3.
1. **Second exchange streams the SSE fixture byte-identically in order.** `head_status=200`,
   `body_match=true` (the ordered `next` chunks concatenated in delivery order are byte-identical
   to `responses/stream_usage.sse`, including the UTF-8 and chunk-split boundaries),
   `observation_outcome=success`, `usage_availability=complete`, `usage_input=11`,
   `usage_output=7`, `usage_total=18`, `usage_cache_read=3`, `usage_reasoning=2` (nested values
   kept separate, never summed), `observed_model=deepseek-chat`, `sse_events=3`,
   `trailing_usage=true`, `response_bytes` equal to the byte size of
   `responses/stream_usage.sse` (526), `terminal_observations=1` (the two `result` calls return
   the same single observation), `result_calls=2`, `cleanup_count=1`.
1. **Exactly one POST per exchange, each bound to its fixture.** `credential_lookup_count=2`,
   `request_count=2`, `tls_handshake_failures=0`; request 1 equals
   `request_1_method=POST`, `request_1_path=/chat/completions`,
   `request_1_header_names=Host,Authorization,Content-Type,Accept,Content-Length` (exact
   observed wire order; five allowlisted headers each once), `request_1_header_count=5`,
   `request_1_authorization_count=1`,
   `request_1_authorization=Bearer sk-synthetic-client-test`,
   `request_1_accept=application/json`, `request_1_host=127.0.0.1:<port>`,
   `request_1_content_length=114`, `request_1_body_size=114`, with `request-1.body`
   byte-identical via `cmp` to `requests/finite.json`; request 2 equals
   `request_2_method=POST`, `request_2_path=/chat/completions`,
   `request_2_header_names=Host,Authorization,Content-Type,Accept,Content-Length`,
   `request_2_header_count=5`, `request_2_authorization_count=1`,
   `request_2_authorization=Bearer sk-synthetic-client-test`,
   `request_2_accept=text/event-stream`, `request_2_host=127.0.0.1:<port>`,
   `request_2_content_length=116`, `request_2_body_size=116`, with `request-2.body`
   byte-identical via `cmp` to `requests/stream.json`.

**Why.** A second exchange must stream native DeepSeek SSE bytes unchanged in order, fold SSE
once into complete trailing usage with nested counts separate, classify `[DONE]` as success,
return one terminal observation and clean up once, with one upstream POST per exchange and the
mode-appropriate `Accept` header.

**Reachability.** `new surface` at base `e88772605dde4b5c640ff4172e024dfe0c65a7ea`: the client
package, streaming exchange path, `client-check`, `tests/client/run.sh`, stub and SSE fixtures
are absent under any name at that revision.
