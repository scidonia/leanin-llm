# Loopback OpenAI gateway ownership and lifecycle behavior

The `packages/gateway-leanin` package serves loopback HTTP/1.1 requests for the OpenAI
deployments over `127.0.0.1`, in addition to the DeepSeek route. `tests/gateway/run.sh` builds
the gateway library and its `gateway-check` and `gateway-import-closure-check` executables
through Lake, generates runtime TLS certificates in a temporary directory outside the
repository, starts the scripted loopback HTTPS upstream stub `tests/gateway/upstream-stub.bun.js`
on `127.0.0.1:0`, optionally starts the concurrent raw loopback peer
`tests/gateway/stream-peer.bun.js`, drives raw loopback HTTP/1.1 requests from `gateway-check`,
and runs the compiler-resolved import closure check. The stub records each received request's
method, path, headers, body size and body bytes in a temporary sync directory, together with
`peer_closed` and `stub_ended` fields. No request leaves loopback, no real provider or model is
called, and TLS certificates and stub state live outside the repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh
nix develop "path:$PWD" -c bash tests/gateway/run.sh <scenario-or-group> [...]
nix develop "path:$PWD" -c bash tests/gateway/run.sh closure
nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-runtime closure
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GO3 — OpenAI requests are owned through deadline, capacity, handoff and expiry, cancel cleanly on early close, isolate siblings, bound shutdown, emit one payload-free terminal record per dispatched exchange, and keep unimplemented-provider targets absent

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, invoked by
`tests/gateway/run.sh`; the scripted loopback HTTPS upstream stub
`tests/gateway/upstream-stub.bun.js`; the concurrent raw loopback peer
`tests/gateway/stream-peer.bun.js` in `openai-sibling` mode; the DeepSeek-typed and OpenAI-typed
credential-store lookup counters inside `gateway-check`; the payload-free
`GatewayExchangeRecord` observer records delivered to the configured `onExchange` hook (local
per-scenario observer lists, with the default process-wide observer checked untouched where
relevant); the runner/server read-only observations (`inFlightCount`, `activeExchangeCount`,
`shutdownRemainingIds`, `shutdownIncomplete`, `shutdownIncompleteCount`, `lastShutdownReport`,
carrier and lane observations); and the `gateway-import-closure-check` executable.

**Boundary.** Loopback TCP requests to the route at `127.0.0.1:<port>` and parsed responses
(status, headers, chunked-decoded body bytes, terminal-chunk presence, complete or incomplete
termination) plus provider-shaped error envelopes; the stub's recorded
upstream requests (method, path, host, Authorization value and count, Content-Type,
Content-Length, Accept, header names and count, body bytes), request count and
`peer_closed`/`stub_ended` fields; the DeepSeek and OpenAI credential lookup counters;
payload-free `GatewayExchangeRecord` fields (`exchangeId`, `observation.provider`,
`observedModel`, `outcome`, `observationTruncated`, `usage.{availability,input,output,totalReported}`,
`sseEvents`, `responseBytes`, `upstreamCompleted`, `delivery`) and their absence/payload-free
markers; runner/server shutdown and carrier/lane observations; and the compiler-resolved
import-closure output.

**Given.** The route is configured with the synthetic OpenAI deployments `openai-chat-main`
(provider `openai`, requested and upstream model `gpt-synthetic-gateway`, stub loopback origin,
credential ref `synthetic-gateway`) and `openai-rewrite-main`, together with the DeepSeek
deployments; synthetic static caller bearer `synthetic-gateway-caller-bearer`; synthetic OpenAI
provider secret `sk-synthetic-gateway-openai-key`; credential stores that count DeepSeek- and
OpenAI-typed lookups and return the synthetic secrets, with the OpenAI store selectable among
modes `ok`, `missing`, `refused` and `throw`; request fixtures
`requests/openai_success_chat.json`, `requests/openai_stream_chat.json`, and
`requests/openai_stream_chat_sibling.json` (the streaming fixtures contain `stream: true`; the
sibling body contains `sibling request` to select the stub's held-request branch); response
fixtures `responses/openai_success.json`, `responses/openai_stream_success.sse`,
`responses/openai_stream_no_completion.sse`, `responses/openai_stream_limit_pending.sse`, and
`responses/openai_stream_hold.sse` (288 bytes, one SSE `data:` frame with usage prompt 5,
completion 4, total 9); and the scripted stub branches `openai-deadline` (5s delayed finite
head), `openai-slow-success` (release-file held finite success), `openai-success`,
`openai-status-400`, `openai-stream-success`, `openai-stream-tool-fragments`,
`openai-stream-no-completion`, `openai-stream-slow-head` (5s delayed head),
`openai-stream-hold` (head plus hold frame then waits close), `openai-stream-late-claim` (head
then waits close), `openai-stream-sibling` (held A head until release; held B split success
with `X-Request-Id: synthetic-openai-request-id-sibling`), `openai-shutdown-phases` (role-file
finite held response; role-file stream head plus hold frame then waits close), `openai-success`
and the existing S1/S2 stub branches. Peer mode `openai-sibling` accepts the optional target
path `/openai/v1/chat/completions`. Deterministic and jumping clocks serve handoff expiry and
deadline rows, with fixed `maxInFlight`, handoff deadlines/limits, stream limits
`{ maxPendingEventBytes := 64, maxResponseBytes := some 1024 }`, exchange deadline `150` ms for
deadline rows, and shutdown deadline `3000` ms for shutdown rows.

**When.** `gateway-check` drives separate raw HTTP/1.1 requests to the route at
`127.0.0.1:<port>`, the scripted stub role transitions, the `openai-sibling` peer connection,
and runner/server shutdown calls, plus the closure check run separately.

**Then.** Every row binds both operands to their intended source: parsed response
status/code/type/param compared with expected literals; response body or decoded bytes compared
byte-for-byte with the exact synthetic fixture bytes or hold prefix; upstream request
path/Authorization/Accept/body compared with provider-specific streaming literals/fixtures and
the snapshot's request number; lookup, upstream and record counts compared with pre-request
snapshots (`+1`/`+2`/`+4` or unchanged `+0`) or local observer `beforeCount` deltas; observer
record typed fields compared with expected values and `record.exchangeId` distinctness compared
across records; payload-free assertions bind each forbidden marker, secret or bearer to its
positive same-run detector control and to the record's `reprStr`; absence of a record, upstream
request or lookup after a refusal is compared with the snapshot taken before that probe; and
every absence claim carries a same-run detector control on the same detector. No row asserts
mere token presence in concatenated text, and no scenario writes to the shared `ctx.records`
observer list except through its own local observer ref; the default-observer-untouched
assertions compare global deltas against a snapshot. The relations are:

1. **Unimplemented-provider targets and supported-route controls (`openai-unimplemented-targets`).**
   With OpenAI store and DeepSeek store `ok`, a valid `POST /openai/v1/chat/completions` with
   `requests/openai_success_chat.json` returns status `200` with body bytes equal to
   `responses/openai_success.json`, provider secret and caller bearer absent with same-run
   detector controls, DeepSeek lookup `+0`, OpenAI lookup `+1`, stub request count `+1`, and one
   upstream `POST /v1/chat/completions` with the OpenAI `Authorization`, `Content-Type:
   application/json`, `Content-Length` equal to the request fixture size and request body bytes
   equal to the fixture. A valid `POST /openai/v1/responses` with
   `requests/openai_responses_finite.json` returns status `200` with body bytes equal to
   `responses/openai_responses_finite.json`, provider secret and caller bearer absent with
   same-run detector controls, DeepSeek lookup `+0`, OpenAI lookup `+1`, stub request count
   `+1`, and one upstream `POST /v1/responses` with the OpenAI `Authorization`, `Content-Type:
   application/json`, `Content-Length` equal to the request fixture size and request body bytes
   equal to the fixture. Then each of `POST /anthropic/v1/messages`,
   `POST /azure/openai/deployments/synthetic/chat/completions`, `POST /v1/responses`,
   `POST /openai/v1/completions`, `POST /openai/v1/embeddings` and
   `POST /openai/v1/audio/speech` with the same valid headers and Responses body returns status
   `404`, error code `route_not_found`, error type `invalid_request_error`, param `null`, with
   DeepSeek lookup `+0`, OpenAI lookup `+0`, stub request count `+0` relative to each probe's
   snapshot; no observer record is added by the refusal probes (`record_count_delta == 0`
   against the snapshot taken after both supported controls); response bodies contain neither
   secret nor caller bearer (detector controls on the synthetic probe text). `/openai/v1/responses`
   is removed from the refused-target list because it is the supported control, and no
   Anthropic or Azure route is accepted.
1. **Deadlines (`openai-deadline`).** With `exchangeDeadlineMs := 150`, `maxInFlight := 1` and a
   local observer: (a) a finite request against stub `openai-deadline` (5s delayed head) returns
   status `504`, code `upstream_deadline_exceeded`, type `server_error`, param `null`, secret
   absent, exactly one OpenAI lookup `+1`, DeepSeek `+0`, upstream `+1`, one upstream
   `POST /v1/chat/completions` with OpenAI credential and request fixture bytes; exactly one new
   local record with provider `openai`, `observedModel == none`, outcome `.deadline`,
   `upstreamCompleted == false`, delivery `.responseUnconfirmed`; `inFlightCount == 0`;
   (b) a streaming request against stub `openai-stream-slow-head` returns the same
   finite-envelope `504`/`upstream_deadline_exceeded`/`server_error` with no
   `Transfer-Encoding`, secret and payload sanitised with provider marker controls, one upstream
   streaming POST, and one new local record with provider `openai`, `observedModel == none`,
   outcome `.deadline`, `upstreamCompleted == false`, delivery `.deadline`, `inFlightCount == 0`;
   (c) a streaming request against stub `openai-stream-hold` (head plus
   `openai_stream_hold.sse` frame then held) returns status `200`, chunked, decoded bytes equal
   to `openai_stream_hold.sse` byte-for-byte, no terminal chunk, incomplete termination, secret
   absent, one upstream streaming POST, and one new local record with provider `openai`,
   `observedModel == some "gpt-synthetic-gateway"`, outcome `.deadline`,
   `upstreamCompleted == false`, delivery `.deadline`, usage `availability == partial`,
   input `.known 5`, output `.known 4`, `inFlightCount == 0`; (d) under a 5000 ms deadline
   control server with a local observer, finite success against `openai-success` returns `200`
   body `openai_success.json` with one record (`openai`, outcome `.success`,
   `upstreamCompleted == true`, delivery `.responseUnconfirmed`), and streaming success against
   `openai-stream-success` returns `200` bytes `openai_stream_success.sse` with forwarded
   `X-Request-Id: synthetic-openai-request-id-stream` and one record (`openai`, outcome
   `.success`, `upstreamCompleted == true`, delivery `.delivered`); scenario totals DeepSeek
   lookup `+0`, OpenAI lookup `+5`, upstream requests `+5`.
1. **Capacity refusal and stopped runner (`openai-capacity`).** With `maxInFlight := 1` and a
   local observer, a first slow finite request against stub `openai-slow-success` dispatches
   (upstream request count reaches snapshot `+1`); while it is in flight, a second valid finite
   request returns status `502`, code `upstream_failed`, type `server_error`, param `null`, with
   DeepSeek lookup `+0`, OpenAI lookup `+1` total (no second lookup), upstream request count
   `+1` total (no second POST), local record count delta `0`, `inFlightCount == 1`; after writing
   the stub release file, the first request returns `200` body `openai_success.json`, one local
   record (`provider openai`, outcome `.success`, `upstreamCompleted == true`, delivery
   `.responseUnconfirmed`), one upstream `POST /v1/chat/completions` with OpenAI credential and
   request bytes, and permit released (`inFlightCount == 0`); the control success request
   returns `200` body `openai_success.json`, record provider `openai`, outcome `.success`,
   `upstreamCompleted == true`; a stopped `Exchange.Runner.new` with `maxInFlight := 1` and a
   local observer reports `shutdown.complete == true`, refuses `admitFinite` and `admitStreaming`
   (`none`), refuses `tryReserve`, makes DeepSeek lookup `+0`, OpenAI lookup `+0`, upstream `+0`,
   adds `0` records and has `inFlightCount == 0`.
1. **Late claim under expired handoff (`openai-stream-late-claim`).** With
   `exchangeDeadlineMs := 600000`, `maxInFlight := 1`, `maxPendingHandoffs := 1`,
   `handoffDeadlineMs := 100`, a jumping clock (advancing 1s per read) and a local observer: a
   streaming request against stub `openai-stream-late-claim` (head then held) returns status
   `200`, head present, chunked, decoded bytes empty, no terminal chunk, incomplete termination;
   exactly one new local record with provider `openai`, `observedModel == none`, outcome
   `.cancelled`, `upstreamCompleted == false`, delivery `.notRun`, usage `availability ==
   unknown`; one OpenAI lookup `+1`, DeepSeek `+0`, upstream `+1`, one upstream streaming POST
   with OpenAI credential and request bytes, stub `peer_closed == "true"`, permit released
   (`inFlightCount == 0`), exactly one upstream request for that exchange; with the clock step
   reset to `0`, a subsequent streaming request against `openai-stream-success` returns `200`
   bytes `openai_stream_success.sse` with `X-Request-Id:
   synthetic-openai-request-id-stream` and one new local record (`openai`, outcome `.success`,
   `upstreamCompleted == true`, delivery `.delivered`), giving final record count `2` with two
   distinct exchange ids, final upstream request count snapshot `+2`, OpenAI lookup snapshot
   `+2`, DeepSeek lookup unchanged `+0`.
1. **Downstream early close (`openai-stream-early-close`).** With a local observer, a streaming
   request against `openai-stream-hold` whose downstream client closes after receiving the
   `openai_stream_hold.sse` frame returns status `200`, head present, chunked, decoded bytes
   equal to `openai_stream_hold.sse`, no terminal chunk, incomplete, secret absent; exactly one
   new local record with provider `openai`, `observedModel == some "gpt-synthetic-gateway"`,
   outcome `.cancelled`, `upstreamCompleted == false`, delivery `.closedEarly`, usage
   `availability == partial`, input `.known 5`, output `.known 4`, totalReported `.known 9`,
   `sseEvents == 1`; one OpenAI lookup `+1`, DeepSeek `+0`, upstream `+1`, one upstream
   streaming POST with OpenAI credential and request bytes, stub `peer_closed == "true"` and
   `stub_ended == "false"` (upstream cancelled once, never ended), permit released
   (`inFlightCount == 0`), one record and one upstream request after a settle wait; a subsequent
   streaming control against stub `openai-stream-success` returns `200` bytes
   `openai_stream_success.sse` with `X-Request-Id: synthetic-openai-request-id-stream` and one
   new record (`openai`, outcome `.success`, `upstreamCompleted == true`, delivery
   `.delivered`), permit released.
1. **Sibling isolation (`openai-stream-sibling`).** With `maxInFlight := 2`,
   `handoffDeadlineMs := 150`, `maxPendingHandoffs := 4`, a local observer, and the
   `openai-sibling` peer targeting `/openai/v1/chat/completions`: connection B's first chunk is
   observed while connection A (sibling request body `openai_stream_chat_sibling.json`) resets
   before its upstream head is released; no record exists before A's reset; A is reaped/expired
   to exactly one record with delivery `.notRun`, `upstreamCompleted == false`, outcome
   `.cancelled`, provider `openai`, `observedModel == none`; after A there are exactly `2`
   upstream requests (B body first = `openai_stream_chat.json`, A body second =
   `openai_stream_chat_sibling.json`), B is neither `stub_ended` nor `peer_closed` before its
   release; while B remains live, streaming request C against `openai-stream-success` returns
   `200` bytes `openai_stream_success.sse` with `X-Request-Id:
   synthetic-openai-request-id-stream`, one new record (`openai`, outcome `.success`,
   `upstreamCompleted == true`, delivery `.delivered`), total records `2`, B still not
   `stub_ended`; after releasing B, B's captured raw wire response is a complete success with
   decoded bytes `openai_stream_success.sse` and forwarded `X-Request-Id:
   synthetic-openai-request-id-sibling`; record count becomes `3` with exactly one `.notRun`
   record and two `.delivered` success records whose provider is `openai`, model
   `gpt-synthetic-gateway`, `upstreamCompleted == true`, usage complete input `13` and output
   `5`, and three distinct exchange ids; streaming request D returns the same success fixture
   with one new delivered record; final record count `4` with three delivered records and four
   distinct exchange ids; DeepSeek lookup unchanged `+0`, OpenAI lookup snapshot `+4`, upstream
   requests snapshot `+4`; upstream request numbers 1..4 carry bodies B
   (`openai_stream_chat.json`), A (`openai_stream_chat_sibling.json`), C
   (`openai_stream_chat.json`), D (`openai_stream_chat.json`) with streaming path
   `/v1/chat/completions` and OpenAI Authorization.
1. **Bounded OpenAI shutdown (`openai-shutdown`).** With `maxInFlight := 2`,
   `shutdownDeadlineMs := 3000`, `exchangeDeadlineMs := 30000`, `handoffDeadlineMs := 5000` and
   a local observer: before dispatch there are `0` in-flight exchanges, `2` fixed carriers and
   stable carrier tids and lane ownership; a loopback finite request against
   `openai-shutdown-phases` role `finite` is dispatched (upstream request `+1`, finite-request
   file observed) and a loopback streaming request role `claimed` is dispatched (upstream
   request `+2`, claimed-request file and first-chunk-sent/observed files observed, stream body
   head plus hold frame); during them there are `2` in-flight exchanges, `2` carriers and
   unchanged carrier tids; `server.stop` returns within the bounded watchdog with `.ok ()`;
   after stop `inFlightCount == 0`, `activeExchangeCount == 0`, `shutdownRemainingIds == []`,
   `shutdownIncomplete == false`; two local records settle: the finite record has provider
   `openai`, `observedModel == none`, outcome `.cancelled`, `upstreamCompleted == false`,
   delivery `.responseUnconfirmed`; the claimed streaming record has provider `openai`,
   `observedModel == some "gpt-synthetic-gateway"`, outcome `.cancelled`,
   `upstreamCompleted == false`, delivery `.closedEarly`; exchange ids distinct; both upstream
   requests eventually have `peer_closed == "true"` or `stub_ended == "true"`; total upstream
   requests snapshot `+2` (one finite `POST /v1/chat/completions` with OpenAI credential and
   request bytes, one streaming request with OpenAI credential and request bytes), DeepSeek
   lookup `+0`, OpenAI lookup `+2`; a second `Exchange.Runner.shutdown` succeeds, keeps record
   count `2`, `inFlightCount == 0` and upstream request count snapshot `+2`.
1. **Finite terminal records (`openai-finite-records`).** With a local observer and no
   shared-observer writes: a success finite request to `openai-success` returns `200` body
   `openai_success.json`, secret absent, one OpenAI lookup `+1`, DeepSeek `+0`, upstream `+1`,
   one record with provider `openai`, observedModel `gpt-synthetic-gateway`, outcome `.success`,
   `upstreamCompleted == true`, delivery `.responseUnconfirmed`, payload-free marker, secret and
   bearer assertions with same-run detector controls (model fact `gpt-synthetic-gateway`
   present); a finite 400 provider error against `openai-status-400` returns status `400`, code
   `synthetic_openai_code`, type `invalid_request_error`, param `null`, one upstream request,
   one record with provider `openai`, outcome `.providerError (some 400) none`,
   `upstreamCompleted == false`, delivery `.responseUnconfirmed`, exchange id distinct from the
   success record, payload-free; refusals emit no record and make no provider call (auth missing
   `401 unauthorized`; invalid JSON `400 invalid_json`; unknown model `404 deployment_not_found`;
   credential modes `missing`, `refused` and `throw` each `500 provider_credential_failed` with
   DeepSeek lookup `+0`, OpenAI lookup `+1`, upstream `+0`, record delta `0`); the default
   process-wide observer is untouched (`delta == 0`); under `exchangeDeadlineMs := 150`, a
   finite request against stub `openai-deadline` returns
   `504 upstream_deadline_exceeded`/`server_error`, one record with provider `openai`, outcome
   `.deadline`, `upstreamCompleted == false`, delivery `.responseUnconfirmed`, payload-free.
1. **Streaming terminal records (`openai-stream-records`).** With a local observer and no
   shared-observer writes: streaming success returns `200` bytes
   `openai_stream_success.sse` with `X-Request-Id: synthetic-openai-request-id-stream`, one
   record provider `openai`, observedModel `gpt-synthetic-gateway`, outcome `.success`,
   `upstreamCompleted == true`, delivery `.delivered`, payload-free; clean EOF without `[DONE]`
   against `openai-stream-no-completion` returns status `200`, chunked, decoded bytes equal to
   `openai_stream_no_completion.sse`, no terminal chunk, incomplete, one record provider
   `openai`, outcome `.truncated`, `upstreamCompleted == false`, delivery `.failed`,
   payload-free; a streaming 400 pre-commit error against `openai-status-400` returns status
   `400`, code `synthetic_openai_code`, type `invalid_request_error`, param `null`, one record
   provider `openai`, outcome `.providerError (some 400) none`, `upstreamCompleted == false`,
   delivery `.preCommitError`, exchange id distinct from the success record, payload-free; under
   `streamLimits := { maxPendingEventBytes := 64, maxResponseBytes := some 1024 }`,
   `openai-stream-limit-single` returns status `200`, chunked, decoded bytes equal to the
   124-byte prefix (`openai_stream_limit_pending.sse` minus its final byte), no terminal chunk,
   incomplete, secret absent, one record provider `openai`, observedModel `none`, outcome
   `.limitBreach (pendingEventBytes 65 64)`, `upstreamCompleted == false`, delivery
   `.limitBreach (pendingEventBytes 65 64)`, payload-free; each dispatched row has one upstream
   streaming `POST /v1/chat/completions` with OpenAI credential and request bytes and the
   expected lookup deltas; the default process-wide observer is untouched (`delta == 0`).
1. The closure check exits `0` and prints
   `gateway-leanin import closure check: all assertions passed`; the selected scenario run exits
   `0` and prints `PASS gateway`, with `failed_assertions=0` and `check_passed=true`.

**Why.** The loopback service accepts only the three supported DeepSeek, OpenAI Chat and
OpenAI Responses targets, admits OpenAI exchanges under capacity and deadline limits, owns
handoff tickets and expiry,
cancels upstream work cleanly on downstream early close, keeps siblings isolated when one
requests resets, bounds shutdown while settling every admitted exchange, emits exactly one
payload-free terminal record per dispatched exchange with the correct outcome, completion and
delivery, and leaves refusal paths free of lookups, upstream calls and records.

**Reachability and Base observation.** At base revision
`0142b047405d63f80f97b94ac69ff15bba2c2495`, `Reachability` for the revised
`openai-unimplemented-targets` row is `new surface`: the changed assertion accepting
`POST /openai/v1/responses` drives an ingress boundary genuinely absent at base under any
name. Base `LlmGatewayLeanin/Config.lean` defines only
`chatCompletionsPath := "/deepseek/v1/chat/completions"` and
`openAIChatCompletionsPath := "/openai/v1/chat/completions"` (no `openAIResponsesPath`); base
`Policy.checkHead` accepts only those two exact targets and throws `.routeNotFound` for every
other target before any body read; base `admitAndPlan` hardcodes `operation :=
.chatCompletions`; base `tests/core/scenarios/openai_chat_check.lean` guards gateway sources
against `openai_responses`, `openai-responses`, `openairesponses` and `/v1/responses`.
Absence evidence observed on an isolated `git archive` copy of the base revision outside the
repository (the base archive's own `openai-unimplemented-targets`, `openai-finite-success` and
`openai-route` scenarios exited `0`): base `openai-unimplemented-targets` drives
`POST /openai/v1/responses` with the base's available valid synthetic JSON body and observes
status `404` with `error.code == "route_not_found"`, `error.type == "invalid_request_error"`,
`error.param == null`, zero lookups, zero upstream requests and zero records, and the prior
base scenario pinned that refusal as `openai-unimplemented-targets`. The base archive has no
Responses fixture; because base `Policy.checkHead` refuses the target before any body read,
the base's available valid JSON body suffices to observe absence. Detector-validity control (a
separate role, same raw loopback response/header/body and counter detector): on the same
isolated base archive, the base revision's own `openai-finite-success` and `openai-route`
scenarios exited `0` and observe the byte-pinned existing supported operation
`POST /openai/v1/chat/completions` with `requests/openai_success_chat.json` returning status
`200` with response body bytes byte-equal to `responses/openai_success.json`, OpenAI lookup
`+1`, DeepSeek lookup `+0`, stub request `+1` and one upstream `POST /v1/chat/completions`
with the request fixture bytes; the same detector observes the existing operation green, so
the base `404` on `/openai/v1/responses` is absence of the Responses boundary rather than a
broken detector. Equivalent-exposure check: base routes no operation to `Operation.responses`
under any name (only DeepSeek and OpenAI Chat targets; gateway error mapping has no Responses
arm; the core guard rejects Responses route tokens), so no equivalent Responses gateway
exposure exists. Because this is a `new surface`, no pre-fix assertion red is reconstructed or
manufactured, no staged cut and no waiver substitute; the retained Chat and refusal assertions
already hold at base, and the approved revised bytes are pinned and green on the final bytes.
Deviation note: the base archive lacks a Responses fixture, so the base absence observation
used the base's own `openai-unimplemented-targets`, `openai-finite-success` and
`openai-route` scenarios and base source evidence rather than a raw Responses-body probe; the
shared evidence roles are unchanged.

**Scenarios and group.** `openai-unimplemented-targets`, `openai-deadline`,
`openai-capacity`, `openai-stream-late-claim`, `openai-stream-early-close`,
`openai-stream-sibling`, `openai-shutdown`, `openai-finite-records`,
`openai-stream-records`; group `openai-runtime`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-runtime closure`
