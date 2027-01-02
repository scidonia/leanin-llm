# Loopback OpenAI gateway streaming delivery behavior

The `packages/gateway-leanin` package serves streaming `POST /openai/v1/chat/completions`
requests over a loopback HTTP/1.1 server on `127.0.0.1`. `tests/gateway/run.sh` builds the
gateway library and its `gateway-check` and `gateway-import-closure-check` executables through
Lake, generates runtime TLS certificates in a temporary directory outside the repository,
starts the scripted loopback HTTPS upstream stub `tests/gateway/upstream-stub.bun.js` on
`127.0.0.1:0`, drives raw loopback HTTP/1.1 requests from `gateway-check`, and runs the
compiler-resolved import closure check. The stub records each received request's method, path,
headers, body size and body bytes in a temporary sync directory. No request leaves loopback, no
real provider or model is called, and TLS certificates and stub state live outside the
repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh
nix develop "path:$PWD" -c bash tests/gateway/run.sh <scenario-or-group> [...]
nix develop "path:$PWD" -c bash tests/gateway/run.sh closure
nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-streaming closure
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GO2 — A streaming OpenAI Chat request relays chunked SSE bytes with allowlisted streaming headers, emits one payload-free observer record per dispatched exchange, bounds pending events and observation bytes, and returns finite sanitized envelopes for pre-commit streaming failures without leaking provider or caller secrets

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, invoked by
`tests/gateway/run.sh`, sending one raw HTTP request per probe over loopback TCP to the route
at `127.0.0.1:<port>`; the scripted loopback HTTPS upstream stub `tests/gateway/upstream-stub.bun.js`
recording every received request; the DeepSeek-typed and OpenAI-typed credential-store lookup
counters inside `gateway-check`; the observer records delivered to the configured `onExchange`
hook; and the `gateway-import-closure-check` executable.

**Boundary.** A loopback TCP request to the route at `127.0.0.1:<port>` and the parsed HTTP
response (status, headers, raw or chunked-decoded body bytes, terminal-chunk presence, complete
or incomplete termination) plus provider-shaped error envelopes; the stub's recorded upstream
requests (method, path, host, Authorization value and count, Content-Type, Content-Length,
Accept, header count and names, body bytes) and its request count; the DeepSeek and OpenAI
credential lookup counters; the payload-free `GatewayExchangeRecord` observations
(`observation.provider`, `observedModel`, `outcome`, `observationTruncated`, `usage`,
`sseEvents`, `responseBytes`, `upstreamCompleted`, `delivery`); and the compiler-resolved
import-closure output.

**Given.** The route is configured with the synthetic OpenAI deployments `openai-chat-main`
(provider `openai`, requested and upstream model `gpt-synthetic-gateway`, desired stub loopback
origin, credential ref `synthetic-gateway`) and `openai-rewrite-main`, together with the
DeepSeek deployments; synthetic static caller bearer `synthetic-gateway-caller-bearer`;
synthetic OpenAI provider secret `sk-synthetic-gateway-openai-key`; credential stores that count
deepseek- and OpenAI-typed lookups and return the synthetic secrets, with the OpenAI store
selectable among modes `ok`, `missing`, `refused` and `throw`; the streaming request fixture
`requests/openai_stream_chat.json`, which contains `stream: true`; and the response fixtures
`responses/openai_stream_success.sse`, `responses/openai_stream_tool_usage.sse`,
`responses/openai_stream_no_completion.sse`, `responses/openai_stream_limit_pending.sse`, and
the S1 OpenAI fixtures `responses/openai_success.json`,
`responses/openai_provider_error.json`, `responses/openai_provider_error_type_only.json`,
`responses/openai_provider_error_bad_code.json`,
`responses/openai_provider_error_long_code.json`. The scripted stub branches are
`openai-stream-success` (chunked SSE success carrying forbidden upstream headers,
`X-Request-Id: synthetic-openai-request-id-stream`, `Retry-After: 120`),
`openai-stream-tool-fragments` (byte-fragmented chunking of the comment, tool-call fragment
and split multi-line usage frames with forbidden headers), `openai-stream-no-completion` (clean
EOF without `data: [DONE]`), `openai-stream-limit-single` and `openai-stream-limit-crossing`
(pending-event breach with release-file coordination), `openai-stream-non-sse-error` (JSON `200`
to a streaming request), `openai-stream-malformed-head`, `openai-stream-slow-head` (delayed
head under `exchangeDeadlineMs := 250`), and the `openai-status-*` pre-commit branches. The
pending-limit rows run with `streamLimits := { maxPendingEventBytes := 64, maxResponseBytes :=
some 1024 }`; the observation-truncation row runs with outer `maxResponseBytes := 4096` and
`streamLimits := { maxPendingEventBytes := 1048576, maxResponseBytes := some 553 }`.
`run.sh` first builds the gateway library and both executables.

**When.** `gateway-check` sends separate raw HTTP/1.1 streaming requests to the route: each
parity, tool-usage, unverified-completion, pending-limit, observation-truncation and pre-commit
error probe listed below, plus the closure check run separately.

**Then.** Each request produces the named response, counters and observer records, where every
response binds both operands to the exact fixture bytes or expected typed value, an accepted
dispatched exchange increases only the OpenAI lookup count by `1` and the stub request count by
`1` while the DeepSeek lookup count stays unchanged (`+0`), a no-dispatch refusal leaves both
lookup counts and the stub request count unchanged (`+0`), upstream requests carry exactly `5`
headers over `Host`, `Authorization`, `Content-Type`, `Content-Length`, `Accept` with
`Accept: text/event-stream`, `Authorization: Bearer sk-synthetic-gateway-openai-key` with
exactly `1` Authorization header, `Content-Length` equal to the decimal size of
`requests/openai_stream_chat.json`, and body bytes equal to `requests/openai_stream_chat.json`
byte-for-byte, and every absence claim carries a same-run detector control with a negative
control on the allowed-header detector. The relations are:

1. **Streaming parity (`openai-stream-parity`).** With fixture controls showing
   `responses/openai_stream_success.sse` contains `: synthetic openai stream comment` and
   `data: [DONE]`, and synthetic chunked-response controls showing terminal-chunk and
   decoded-body detection positive on a complete chunked response and terminal-chunk detection
   negative on a head-only response, a `POST /openai/v1/chat/completions` request carrying
   `requests/openai_stream_chat.json` returns status `200` with exactly one
   `Content-Type: text/event-stream`, exactly one chunked `Transfer-Encoding`, no
   `Content-Length`, only allowlisted headers over `Content-Type`, `Transfer-Encoding`,
   `Connection` and `X-Request-Id` (with forbidden and streaming-forbidden header detector
   controls, each and combined, and the allowed-header negative control), forwarded
   `X-Request-Id: synthetic-openai-request-id-stream` with count `1`, stripped `Retry-After`
   and forbidden upstream headers, chunked SSE decoded bytes equal to
   `responses/openai_stream_success.sse` byte-for-byte, terminal chunk present and response
   complete; the OpenAI provider secret and caller bearer are absent from the decoded body with
   same-run detector controls, OpenAI lookup `+1`, DeepSeek lookup `+0`, stub request `+1`,
   and exactly one upstream `POST /v1/chat/completions` with the streaming header and body
   relations.
1. **Tool-fragment and usage record (`openai-stream-tool-usage`).** The same streaming request
   against the byte-fragmented `responses/openai_stream_tool_usage.sse` response returns status
   `200`, chunked, only allowlisted streaming headers with no `X-Request-Id` and no forbidden
   headers, decoded bytes equal to the tool-usage fixture byte-for-byte including the comment
   line, fragmented tool-call deltas and split multi-line usage `data:` frame, terminal chunk
   present and response complete, provider secret and caller bearer absent with controls,
   OpenAI lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, and one upstream
   `POST /v1/chat/completions` with the streaming header and body relations; and exactly one new
   observer record (`record_count_delta == 1`) with `observation.provider == openai`,
   `observedModel == some "gpt-synthetic-gateway"`, `outcome == success`,
   `upstreamCompleted == true`, `delivery == delivered`, `sseEvents == 4`, usage
   `availability == complete`, `input == known 9`, `output == known 4`,
   `totalReported == known 13`, `cacheRead == missing`, and `reasoning == missing`.
1. **Unverified completion (`openai-stream-no-completion`).** With a fixture control showing
   `data: [DONE]` is absent from `responses/openai_stream_no_completion.sse` and present in the
   success fixture, the same streaming request returns status `200` with chunked encoding,
   decoded bytes equal to `responses/openai_stream_no_completion.sse` byte-for-byte, no
   terminal chunk, incomplete termination, provider secret and caller bearer absent with
   controls, OpenAI lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, and one upstream
   `POST /v1/chat/completions` with the streaming header and body relations; and exactly one new
   observer record with `observation.provider == openai`, `outcome == truncated`,
   `observationTruncated == false`, `upstreamCompleted == false`, `delivery == failed`,
   `responseBytes == fixture.size`, `sseEvents == 2`, usage `availability == partial`,
   `input == known 11`, `output == known 7`, and `totalReported == known 18`.
1. **Pending-event limit (`openai-stream-pending-limit`).** `responses/openai_stream_limit_pending.sse`
   is exactly `125` bytes. Under a direct observer control at `maxPendingEventBytes := 64` the
   result has `breach == some (.pendingEventBytes 65 64)` with `acceptedBytes == validPrefix.size`
   (`124`, the fixture minus its final byte), and a small-limit control at `4` yields
   `breach == some (.pendingEventBytes 5 4)` with accepted prefix `4`; the full-fixture
   observation control reports usage partial with `input == known 14`, `output == known 6` and
   `totalReported == missing`. For both rows `openai-stream-limit-single` (the stub writes the
   whole `125`-byte fixture as one chunk and holds) and `openai-stream-limit-crossing` (the stub
   writes the `124`-byte prefix, waits for the release signal, then writes the final offending
   byte), the response has status `200`, chunked encoding, decoded bytes exactly equal to the
   `124`-byte accepted prefix byte-for-byte and never the offending byte, no terminal chunk,
   incomplete termination, provider secret and caller bearer absent with controls, OpenAI lookup
   `+1`, DeepSeek lookup `+0`, stub request `+1`, and one upstream `POST /v1/chat/completions`
   with the streaming header and body relations; and exactly one new observer record with
   `observation.provider == openai`, `outcome == .limitBreach (pendingEventBytes 65 64)`,
   `delivery == .limitBreach (pendingEventBytes 65 64)`, `upstreamCompleted == false`,
   `responseBytes == 124`, `sseEvents == 1`, usage `availability == partial`,
   `input == known 14`, `output == known 6`, `totalReported == missing`, and
   `observationTruncated == false`.
1. **Observation budget truncation (`openai-stream-observation-truncated`).** With fixture
   controls showing `responses/openai_stream_success.sse` contains `data: [DONE]` and its
   `553`-byte prefix does not, a direct observer control at `maxResponseBytes := some 553`
   reports `observationTruncated == true`, `breach == none`, `done == true`,
   `classifyCleanEnd == success`, `observedBytes == 553`, `eventCount == 2`, and usage partial
   with `input == known 13`, `output == known 5` and `totalReported == known 18`. Over the route
   with `streamLimits.maxResponseBytes := 553` and outer `maxResponseBytes := 4096`, the
   streaming request returns status `200` with full chunked decoded bytes equal to all `567`
   bytes of `responses/openai_stream_success.sse` byte-for-byte, terminal chunk present and
   response complete, forwarded `X-Request-Id: synthetic-openai-request-id-stream`, only
   allowlisted streaming headers, provider secret and caller bearer absent with controls, OpenAI
   lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, and one upstream
   `POST /v1/chat/completions` with the streaming header and body relations; and exactly one new
   observer record with `observation.provider == openai`, `outcome == success`,
   `observationTruncated == true`, `delivery == delivered`, `upstreamCompleted == true`,
   `responseBytes == 553`, `sseEvents == 2`, and usage partial with `input == known 13`,
   `output == known 5`, and `totalReported == known 18`.
1. **Pre-commit streaming errors (`openai-stream-precommit-errors`).** Each probe sends the
   streaming body fixture with `Accept`-less ingress headers to the OpenAI route, so the gateway
   must itself send `Accept: text/event-stream` upstream. Each row returns one finite sanitized
   error envelope (`Content-Type: application/json`, single `Content-Length` equal to its body
   byte count, `error.param == null`, no `Transfer-Encoding`, no streaming commitment, OpenAI
   provider marker `provider-secret-marker` and URL/account markers `provider.invalid` and
   `account-9876` absent from the response body with a same-run fixture detector control, and
   the OpenAI provider secret and caller bearer absent with same-run detector controls), OpenAI
   lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, and exactly one upstream
   `POST /v1/chat/completions` with the streaming header and body relations. Stub status `400`,
   `422`, `429`, `500` and `503` return that same status with `error.code ==
   "synthetic_openai_code"` and `error.type == "invalid_request_error"` for `400`/`422`/`429`
   or `error.type == "server_error"` for `500`/`503`; the type-only `422` row returns status
   `422`, `error.code == "synthetic_openai_type"`, `error.type == "invalid_request_error"`; the
   unsafe-code `400` row returns status `400`, `error.code == "upstream_error"`,
   `error.type == "invalid_request_error"`; the long-code `500` row returns status `500`,
   `error.code == "upstream_error"`, `error.type == "server_error"`; upstream `401` and `403`
   each return status `502`, `error.code == "upstream_credential_failed"`,
   `error.type == "server_error"`. The `429-retry` row relays exactly
   `X-Request-Id: synthetic-openai-request-id-429` and `Retry-After: 120`; the
   `503-retry-date` row relays exactly
   `X-Request-Id: synthetic-openai-request-id-503` and
   `Retry-After: Wed, 21 Oct 2026 07:28:00 GMT`; the `500-retry` row and every non-retry row
   carries neither `Retry-After` nor `X-Request-Id`. A `200` JSON (non-SSE) upstream response
   and a malformed-head upstream response each return status `502`, `error.code ==
   "upstream_failed"`, `error.type == "server_error"`; a slow-head upstream under
   `exchangeDeadlineMs := 250` returns status `504`, `error.code ==
   "upstream_deadline_exceeded"`, `error.type == "server_error"`; each of those three rows also
   records one upstream streaming POST with the same header and body relations. With the OpenAI
   store in `missing`, `refused` or `throw` mode, the streaming request returns status `500`,
   `error.code == "provider_credential_failed"`, `error.type == "server_error"`, OpenAI lookup
   `+1`, DeepSeek lookup `+0`, and stub request `+0`. A streaming request for unknown model
   `gpt-synthetic-unknown` returns status `404`, `error.code == "deployment_not_found"`,
   `error.type == "invalid_request_error"`, with both lookup counters and the stub request
   count unchanged (`+0`).
1. The closure check exits `0` and prints
   `gateway-leanin import closure check: all assertions passed`; the scenario run exits `0` and
   prints `PASS gateway`, with `failed_assertions=0` and `check_passed=true`.

**Why.** The loopback route delivers an upstream streaming OpenAI response incrementally with
chunked encoding, allowlisted streaming headers and forwarded request id, keeps provider and
caller secrets out of downstream bytes, records exactly one payload-free observation capturing
provider, outcome, completion, delivery, SSE event count, bounded response bytes and parsed
usage, enforces pending-event and observation byte limits without dropping the delivered
stream, and reports any upstream failure before stream commitment as one finite sanitized JSON
envelope with bounded retry metadata.

**Scenarios and group.** `openai-stream-parity`, `openai-stream-tool-usage`,
`openai-stream-no-completion`, `openai-stream-pending-limit`,
`openai-stream-observation-truncated`, `openai-stream-precommit-errors`; group
`openai-streaming` (all 6).

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-streaming closure`
