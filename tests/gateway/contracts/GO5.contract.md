# Loopback OpenAI Responses gateway streaming delivery behavior

The `packages/gateway-leanin` package serves streaming `POST /openai/v1/responses` requests over
a loopback HTTP/1.1 server on `127.0.0.1`. `tests/gateway/run.sh` builds the gateway library and
its `gateway-check` and `gateway-import-closure-check` executables through Lake, generates
runtime TLS certificates in a temporary directory outside the repository, starts the scripted
loopback HTTPS upstream stub `tests/gateway/upstream-stub.bun.js` on `127.0.0.1:0`, drives raw
loopback HTTP/1.1 requests from `gateway-check`, and runs the compiler-resolved import closure
check. The stub records each received request's method, path, headers, body size and body bytes
in a temporary sync directory. No request leaves loopback, no real provider or model is called,
and TLS certificates and stub state live outside the repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh
nix develop "path:$PWD" -c bash tests/gateway/run.sh <scenario-or-group> [...]
nix develop "path:$PWD" -c bash tests/gateway/run.sh closure
nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-responses-streaming closure
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GO5 — Streaming POST /openai/v1/responses relays chunked Responses SSE bytes with allowlisted headers, verifies named-event completion before terminal framing, enforces pending-event and observation-only limits, emits one payload-free observer record per dispatched exchange, and returns finite sanitized envelopes for pre-commit failures without leaking provider or caller secrets

**Actor.** The raw loopback HTTP/1.1 streaming client inside `gateway-check`, invoked by
`tests/gateway/run.sh`, sending one raw HTTP request per probe over loopback TCP to the route at
`127.0.0.1:<port>`; the scripted loopback HTTPS upstream stub
`tests/gateway/upstream-stub.bun.js` recording every received request; the DeepSeek-typed and
OpenAI-typed credential lookup counters inside `gateway-check`; the observer records delivered
to the configured `onExchange` hook; and the `gateway-import-closure-check` executable.

**Boundary.** A loopback TCP request to `POST /openai/v1/responses` and the parsed HTTP/1.1
response (status, headers, chunked transfer encoding, decoded bytes, terminal-chunk presence,
complete or incomplete termination) plus finite sanitized error envelopes; the stub's recorded
upstream request fields (method, path, host, Authorization value and count, Content-Type,
Content-Length, Accept, header names and count, body bytes), request count and
`peer_closed`/`stub_ended` fields; the credential lookup counters; the payload-free
`GatewayExchangeRecord` fields (`observation.provider`, `observation.operation`,
`observation.requestedModel`, `observedModel`, `outcome`, `observationTruncated`, usage
availability and counts, `sseEvents`, `responseBytes`, `upstreamCompleted`, `delivery`); and
the compiler-resolved import-closure output.

**Given.** The route is configured with the synthetic deployments including
`openai-responses-main` (provider `openai`, operation `.responses`, requested and upstream
model `gpt-synthetic-responses`, stub loopback origin, credential ref `synthetic-gateway`) and
`openai-responses-rewrite-main`, together with the DeepSeek and OpenAI Chat deployments;
synthetic static caller bearer `synthetic-gateway-caller-bearer`; synthetic OpenAI provider
secret `sk-synthetic-gateway-openai-key`; synthetic DeepSeek provider secret
`sk-synthetic-gateway-provider-key`; credential stores that count DeepSeek- and OpenAI-typed
lookups and return the synthetic secrets, with the OpenAI store selectable among modes `ok`,
`missing`, `refused` and `throw`. The streaming request fixture is
`requests/openai_responses_stream.json` (contains `stream: true`) and the unknown-model fixture
is `requests/openai_responses_stream_unknown.json`. The response fixtures are
`responses/openai_responses_stream_success.sse` (four named events: `response.created`,
`response.output_text.delta` twice, terminal `response.completed` with usage input `12`, output
`6`, total `18`, containing no `data: [DONE]`),
`responses/openai_responses_stream_tool_usage.sse` (four named events:
`response.output_item.added` function_call, `response.function_call_arguments.delta` twice,
terminal `response.completed` with usage `14/8/22`),
`responses/openai_responses_stream_error.sse` (`response.created`,
`response.output_text.delta`, `event: error` carrying code
`synthetic_openai_responses_error`; no `event: response.completed`),
`responses/openai_responses_stream_failed.sse` (`response.created`,
`response.output_text.delta`, `event: response.failed` carrying code
`synthetic_openai_responses_failed`; no completed),
`responses/openai_responses_stream_incomplete.sse` (`response.output_text.delta`,
`event: response.incomplete` with usage `5/2/7`; no completed),
`responses/openai_responses_stream_no_terminal.sse` (`response.created`,
`response.output_text.delta`, clean EOF with no terminal event),
`responses/openai_responses_stream_limit_pending.sse` (exact `120` bytes: first `data:` usage
frame `{"usage":{"input_tokens":14,"output_tokens":6}}` and a second `data:` frame; the
accepted prefix under limit `64` is the `119`-byte fixture minus its final byte),
`responses/openai_responses_stream_observation_limit.sse` (exact `463` bytes: three named
events `response.output_text.delta`, `response.in_progress` with usage `12/6/18`,
`response.completed`; the observation-only bound `some 458` truncates after two events), and
`responses/openai_responses_stream_hold.sse` (one named `response.in_progress` frame with usage
`5/4/9`). Existing controls are unchanged: `responses/openai_stream_success.sse` contains
`data: [DONE]`, and `responses/openai_responses_provider_error.json` contains
`provider-secret-marker`. The scripted stub branches are the `openai-responses-*` branches
`openai-responses-stream-success`, `-stream-tool-fragments`, `-stream-error`, `-stream-failed`,
`-stream-incomplete`, `-stream-no-completion`, `-stream-limit-single`,
`-stream-limit-crossing`, `-stream-observation-limit`, `-stream-non-sse-error`,
`-stream-malformed-head`, `-stream-slow-head`, `-stream-hold`, and the
`openai-responses-status-*` branches. The pending-limit rows use
`streamLimits := { maxPendingEventBytes := 64, maxResponseBytes := some 1024 }`,
`maxInFlight := 1`, `exchangeDeadlineMs := 5000`; the observation-truncation row uses outer
`maxResponseBytes := 4096`, `streamLimits := { maxPendingEventBytes := 1048576,
maxResponseBytes := some 458 }`; the slow-head pre-commit row uses `exchangeDeadlineMs := 250`.
All fixtures and credentials are synthetic. `run.sh` first builds the gateway library and both
executables.

**When.** `gateway-check` sends separate raw HTTP/1.1 streaming requests to the route: each
parity, tool-usage, error, failed, incomplete, no-completion, pending-limit,
observation-truncation and pre-commit error probe listed below, plus the closure check run
separately. The focused command from the repository root inside the pinned dev shell, under
the heavy-build flock wrapper, is:

```bash
flock /tmp/maren-heavy-build.lock bash -c 'nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-responses-streaming closure'
```

**Then.** The command exits `0`, prints `PASS gateway` with `failed_assertions=0`,
`check_passed=true`, and closure prints
`gateway-leanin import closure check: all assertions passed`. On accepted streaming exchanges
the single upstream request is `POST /v1/responses` with exactly the five allowlisted headers
`Host`, `Authorization`, `Content-Type`, `Content-Length`, `Accept` (header count `5`, each
name present; no positional order is asserted),
`Authorization: Bearer sk-synthetic-gateway-openai-key` with exactly one Authorization header,
`Accept: text/event-stream`, `Content-Length` equal to the decimal request fixture size, and
body bytes equal to `requests/openai_responses_stream.json` byte-for-byte; OpenAI lookup `+1`,
DeepSeek lookup `+0`, stub request `+1`. A committed streaming response has status `200`,
`Content-Type: text/event-stream`, server-owned `Transfer-Encoding: chunked`, no
`Content-Length`, only allowlisted streaming headers (`content-type`, `transfer-encoding`,
`connection`, optional `x-request-id`), and no forbidden or streaming-forbidden headers;
decoded response bytes are compared byte-for-byte with the stub-sent fixture; provider secret
and caller bearer are absent from delivered bytes with same-run detector controls; absence
claims carry affirmative same-run detector controls and negative controls on the allowed-header
detector. Terminal records are compared with a local `beforeRecords.size` snapshot and
delivered exactly once (`record_count_delta == 1`) for each dispatched exchange, with
payload-free markers absent and positive controls; the dispatched pre-commit record is pinned
in GO6 `openai-responses-stream-records`, and pre-dispatch refusal silence in GO6
`openai-responses-finite-records`. Each relation binds both operands to exact fixture bytes or
expected typed values:

1. **Streaming parity (`openai-responses-stream-parity`).** Fixture controls show
   `responses/openai_responses_stream_success.sse` contains `event: response.completed` and no
   `data: [DONE]`, while `responses/openai_stream_success.sse` contains `data: [DONE]`;
   synthetic chunked-response controls show terminal-chunk and decoded-body detection positive
   on a complete chunked response and terminal-chunk detection negative on a head-only
   response. A streaming request carrying `requests/openai_responses_stream.json` returns
   status `200`, chunked, only allowlisted streaming headers with forwarded
   `X-Request-Id: synthetic-responses-request-id-stream` count `1`, decoded bytes equal to
   `responses/openai_responses_stream_success.sse` byte-for-byte, terminal chunk present and
   response complete; OpenAI lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, provider
   secret and caller bearer absent with same-run controls, and one upstream
   `POST /v1/responses` with the streaming header and body relations.
1. **Tool-fragment and usage record (`openai-responses-stream-tool-usage`).** Against the
   byte-fragmented `openai-responses-stream-tool-fragments` response, the streaming request
   returns status `200`, chunked, only allowlisted streaming headers, decoded bytes equal to
   `responses/openai_responses_stream_tool_usage.sse` byte-for-byte, terminal chunk present and
   response complete, provider secret and caller bearer absent with controls, OpenAI lookup
   `+1`, DeepSeek lookup `+0`, stub request `+1`, and one upstream `POST /v1/responses` with
   the streaming header and body relations; and exactly one new observer record
   (`record_count_delta == 1`) with `observation.provider == openai`,
   `observation.operation == responses`, requested and observed model `gpt-synthetic-responses`,
   `outcome == success`, `upstreamCompleted == true`, `delivery == delivered`, `sseEvents ==
   4`, usage `availability == complete`, `input == known 14`, `output == known 8`,
   `totalReported == known 22`, `cacheRead == missing`, `reasoning == missing`, payload-free
   marker and secret/bearer assertions with same-run positive controls.
1. **Provider error event (`openai-responses-stream-error`).** A fixture control confirms
   `event: error` is present in `responses/openai_responses_stream_error.sse` and
   `event: response.completed` is absent there (with the success fixture as control); the
   streaming request returns status `200`, chunked, decoded bytes equal to
   `responses/openai_responses_stream_error.sse` byte-for-byte, no terminal chunk, incomplete
   termination, provider secret and caller bearer absent with controls; and exactly one new
   observer record with `observation.provider == openai`,
   `observation.operation == responses`, requested and observed model
   `gpt-synthetic-responses`, `outcome == providerError none (some
   "synthetic_openai_responses_error")`, `upstreamCompleted == false`, `delivery == failed`,
   `responseBytes == fixture.size`, `sseEvents == 3`, usage `availability == unknown` with
   input, output and total `missing`, and payload-free markers absent with controls.
1. **Failed terminal event (`openai-responses-stream-failed`).** A fixture control confirms
   `event: response.failed` is present in `responses/openai_responses_stream_failed.sse` and
   `event: response.completed` is absent; the streaming request returns status `200`, chunked,
   decoded bytes equal to `responses/openai_responses_stream_failed.sse` byte-for-byte, no
   terminal chunk, incomplete termination, provider secret and caller bearer absent with
   controls; and exactly one new observer record with `observation.provider == openai`,
   `observation.operation == responses`, requested and observed model
   `gpt-synthetic-responses`, `outcome == providerError none (some
   "synthetic_openai_responses_failed")`, `upstreamCompleted == false`, `delivery == failed`,
   `responseBytes == fixture.size`, `sseEvents == 3`, usage `availability == unknown` with
   input, output and total `missing`, and payload-free markers absent with controls.
1. **Incomplete terminal event (`openai-responses-stream-incomplete`).** A fixture control
   confirms `event: response.incomplete` is present in
   `responses/openai_responses_stream_incomplete.sse` and `event: response.completed` is
   absent; the streaming request returns status `200`, chunked, decoded bytes equal to
   `responses/openai_responses_stream_incomplete.sse` byte-for-byte, no terminal chunk,
   incomplete termination, provider secret and caller bearer absent with controls; and exactly
   one new observer record with `observation.provider == openai`,
   `observation.operation == responses`, requested and observed model
   `gpt-synthetic-responses`, `outcome == truncated`, `upstreamCompleted == false`,
   `delivery == failed`, `responseBytes == fixture.size`, `sseEvents == 2`, usage
   `availability == partial`, `input == known 5`, `output == known 2`, `totalReported ==
   known 7`, payload-free markers absent with controls.
1. **Unverified completion (`openai-responses-stream-no-completion`).** A fixture control
   confirms `responses/openai_responses_stream_success.sse` contains
   `event: response.completed` and `responses/openai_responses_stream_no_terminal.sse` does
   not; the streaming request against the no-completion branch returns status `200`, chunked,
   decoded bytes equal to `responses/openai_responses_stream_no_terminal.sse` byte-for-byte,
   no terminal chunk, incomplete termination, provider secret and caller bearer absent with
   controls; and exactly one new observer record with `observation.provider == openai`,
   `observation.operation == responses`, requested and observed model
   `gpt-synthetic-responses`, `outcome == truncated`, `upstreamCompleted == false`,
   `delivery == failed`, `responseBytes == fixture.size`, `sseEvents == 2`, usage
   `availability == unknown` with input, output and total `missing`, payload-free.
1. **Pending-event limit (`openai-responses-stream-pending-limit`).** The fixture
   `responses/openai_responses_stream_limit_pending.sse` is asserted exactly `120` bytes.
   Direct observer controls: limit `4` on `"data: x"` yields breach
   `pendingEventBytes 5 4` with accepted prefix `4`; limit `64` on the fixture yields breach
   `pendingEventBytes 65 64` with accepted prefix `119` bytes, observation usage
   `availability == partial`, `input == known 14`, `output == known 6`, `totalReported ==
   missing`, `observedModel == none`. Over the route with
   `streamLimits.maxPendingEventBytes := 64` and `maxResponseBytes := some 1024`, both stub rows
   `openai-responses-stream-limit-single` and `openai-responses-stream-limit-crossing` return
   status `200`, chunked, decoded bytes equal to the exact `119`-byte accepted prefix
   byte-for-byte and never the offending byte, no terminal chunk, incomplete termination,
   provider secret and caller bearer absent with controls, OpenAI lookup `+1`, DeepSeek lookup
   `+0`, stub request `+1`, one upstream `POST /v1/responses` with the streaming header and
   body relations; and exactly one new observer record with `observation.provider == openai`,
   `observation.operation == responses`, observed model `none`, `outcome == limitBreach
   (pendingEventBytes 65 64)`, `delivery == limitBreach (pendingEventBytes 65 64)`,
   `upstreamCompleted == false`, `responseBytes == 119`, `sseEvents == 1`, usage
   `availability == partial`, `input == known 14`, `output == known 6`, `totalReported ==
   missing`, `observationTruncated == false`, payload-free.
1. **Observation budget truncation (`openai-responses-stream-observation-truncated`).** The
   fixture `responses/openai_responses_stream_observation_limit.sse` is asserted exactly `463`
   bytes; the observation bound is `fixture.size - 5` (`458`). Direct observer controls:
   unlimited observation yields `observationTruncated == false`, `done == true`,
   `eventCount == 3`; observation bound `some 458` yields `observationTruncated == true`,
   breach `none`, `done == true`, `classifyCleanEnd == success`, `observedBytes == 458`,
   `eventCount == 2`, usage `availability == partial`, `input == known 12`, `output ==
   known 6`, `totalReported == known 18`. Over the route with outer `maxResponseBytes := 4096`
   and observation-only bound `some 458`, the streaming request returns status `200`, chunked,
   with all `463` fixture bytes decoded byte-equal to
   `responses/openai_responses_stream_observation_limit.sse` byte-for-byte, terminal chunk
   present and response complete, forwarded `X-Request-Id:
   synthetic-responses-request-id-stream`, only allowlisted streaming headers, provider secret
   and caller bearer absent with controls, OpenAI lookup `+1`, DeepSeek lookup `+0`, stub
   request `+1`, and one upstream `POST /v1/responses` with the streaming header and body
   relations; and exactly one new observer record with `observation.provider == openai`,
   `observation.operation == responses`, requested and observed model
   `gpt-synthetic-responses`, `outcome == success`, `observationTruncated == true`,
   `delivery == delivered`, `upstreamCompleted == true`, `responseBytes == 458`, `sseEvents
   == 2`, usage `availability == partial`, `input == known 12`, `output == known 6`,
   `totalReported == known 18`, payload-free.
1. **Pre-commit streaming errors (`openai-responses-stream-precommit-errors`).** Each probe
   sends `requests/openai_responses_stream.json`; each finite sanitized error envelope carries
   `Content-Type: application/json`, one `Content-Length` equal to its body byte count,
   `error.param == null`, no `Transfer-Encoding` and no streaming commitment, with provider
   marker `provider-secret-marker` and URL/account markers `provider.invalid` and
   `account-9876` absent from the response body with a same-run fixture detector control, and
   the OpenAI provider secret and caller bearer absent with same-run detector controls; OpenAI
   lookup `+1`, DeepSeek lookup `+0`, stub request `+1`, and one upstream streaming
   `POST /v1/responses` with the streaming header and body relations. Stub status `400`, `422`
   and `429` return that same status with `error.code ==
   "synthetic_openai_responses_code"` and `error.type == "invalid_request_error"`; the
   type-only `422` row returns status `422`, `error.code ==
   "synthetic_openai_responses_type"`, `error.type == "invalid_request_error"`; the
   unsafe-code `400` row returns status `400`, `error.code == "upstream_error"`,
   `error.type == "invalid_request_error"`; the `500` and `503` rows return that same status
   with `error.code == "synthetic_openai_responses_code"` and
   `error.type == "server_error"`; the long-code `500` row returns status `500`,
   `error.code == "upstream_error"`, `error.type == "server_error"`; upstream `401` and `403`
   each return status `502`, `error.code == "upstream_credential_failed"`,
   `error.type == "server_error"`. The `429-retry` row relays exactly `X-Request-Id:
   synthetic-responses-request-id-429` and `Retry-After: 120`; the `503-retry-date` row relays
   exactly `X-Request-Id: synthetic-responses-request-id-503` and `Retry-After: Wed, 21 Oct
   2026 07:28:00 GMT`; the `500-retry` row and every non-retry row carry neither `Retry-After`
   nor `X-Request-Id`. A `200` JSON (non-SSE) upstream response and a malformed-head upstream
   response each return status `502`, `error.code == "upstream_failed"`,
   `error.type == "server_error"`; a slow-head upstream under `exchangeDeadlineMs := 250`
   returns status `504`, `error.code == "upstream_deadline_exceeded"`,
   `error.type == "server_error"`. With the OpenAI store in `missing`, `refused` or `throw`
   mode, the streaming request returns status `500`, `error.code ==
   "provider_credential_failed"`, `error.type == "server_error"`, OpenAI lookup `+1`,
   DeepSeek lookup `+0`, and stub request `+0`. A streaming request for unknown model
   `gpt-synthetic-responses-unknown` returns status `404`, `error.code ==
   "deployment_not_found"`, `error.type == "invalid_request_error"`, with both lookup counters
   and the stub request count unchanged (`+0`).
1. The closure check exits `0` and prints
   `gateway-leanin import closure check: all assertions passed`; the scenario run exits `0` and
   prints `PASS gateway`, with `failed_assertions=0` and `check_passed=true`.

**Why.** The loopback route delivers OpenAI Responses streaming bytes unchanged through chunked
server-owned framing, preserves named Responses event semantics without Chat Completions
`[DONE]` assumptions, writes clean terminal framing only on verified `response.completed`,
enforces the hard pending-event and observation-only limits while preserving the accepted prefix
and retained usage facts, emits one payload-free terminal record per dispatched exchange with
correct completion and delivery outcomes, and refuses every pre-commit upstream failure with a
bounded sanitized finite error envelope before any streaming commitment.

**Reachability and Base observation.** At base revision
`0142b047405d63f80f97b94ac69ff15bba2c2495`, `Reachability` for all nine GO5 scenarios is
`new surface`, sharing the base observation for the intended external boundary
`POST /openai/v1/responses` absent under any name. Absence evidence observed on an isolated
`git archive` copy of the base revision outside the repository (the base archive's own
`openai-unimplemented-targets`, `openai-finite-success` and `openai-route` scenarios exited
`0`): base `LlmGatewayLeanin/Config.lean` has no `openAIResponsesPath` and defines only
`chatCompletionsPath := "/deepseek/v1/chat/completions"` and
`openAIChatCompletionsPath := "/openai/v1/chat/completions"`; base `Policy.checkHead` accepts
only those two exact targets and throws `.routeNotFound` for every other target before any
body read; base `admitAndPlan` hardcodes `operation := .chatCompletions`. The base archive has
no Responses fixture; its own `openai-unimplemented-targets` scenario drives
`POST /openai/v1/responses` with the base's available valid synthetic JSON body and observes
status `404` with JSON `error.code == "route_not_found"`,
`error.type == "invalid_request_error"`, `error.param == null`, zero DeepSeek and OpenAI
lookups, zero upstream requests and zero records, so no streaming commitment or
terminal-record outcome is observable pre-change. Because base `Policy.checkHead` refuses the
target before any body read, the base's available valid JSON body suffices to observe absence.
Detector-validity control (a separate role, same raw loopback response/header/body parser and
counters): on the same isolated base archive, the base revision's own `openai-finite-success`
and `openai-route` scenarios exited `0` and observe the byte-pinned existing
`POST /openai/v1/chat/completions` and the DeepSeek route control returning status `200` with
fixture byte-equal bodies and expected lookup and upstream counters through the same response
and counter detectors; base existing streaming scenarios are byte-pinned and exercise the same
chunked and SSE parser. Equivalent-exposure check: base has no other ingress route dispatching
`Operation.responses`, no Responses observer or classification wiring in gateway error mapping,
and `tests/core/scenarios/openai_chat_check.lean` guards gateway sources against
`openai_responses`, `openai-responses`, `openairesponses` and `/v1/responses`; no equivalent
OpenAI Responses gateway exposure exists under another name. Because this is a `new surface`,
no pre-fix assertion red is reconstructed or manufactured, no staged cut and no watchdog
timeout substitute; the approved contract is pinned and green on the final bytes. Deviation
note: the base archive lacks a Responses fixture, so the base absence observation used the
base's own `openai-unimplemented-targets`, `openai-finite-success` and `openai-route` scenarios
and base source evidence rather than a raw Responses-body probe; the shared evidence roles are
unchanged.

**Scenarios and group.** `openai-responses-stream-parity`,
`openai-responses-stream-tool-usage`, `openai-responses-stream-error`,
`openai-responses-stream-failed`, `openai-responses-stream-incomplete`,
`openai-responses-stream-no-completion`, `openai-responses-stream-pending-limit`,
`openai-responses-stream-observation-truncated`,
`openai-responses-stream-precommit-errors`; group `openai-responses-streaming` (all 9).

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh
openai-responses-streaming closure` (wrapped in
`flock /tmp/maren-heavy-build.lock bash -c '...'` under the pinned dev shell).
