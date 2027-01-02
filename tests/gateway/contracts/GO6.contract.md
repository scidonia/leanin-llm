# Loopback OpenAI Responses gateway ownership, lifecycle, records and preservation behavior

The `packages/gateway-leanin` package serves loopback HTTP/1.1 requests for the DeepSeek,
OpenAI Chat and OpenAI Responses deployments over `127.0.0.1` with the exact ingress targets
`POST /deepseek/v1/chat/completions`, `POST /openai/v1/chat/completions` and
`POST /openai/v1/responses`. `tests/gateway/run.sh` builds the gateway library and its
`gateway-check` and `gateway-import-closure-check` executables through Lake, generates runtime
TLS certificates in a temporary directory outside the repository, starts the scripted loopback
HTTPS upstream stub `tests/gateway/upstream-stub.bun.js` on `127.0.0.1:0`, optionally starts
the concurrent raw loopback peer `tests/gateway/stream-peer.bun.js`, drives raw loopback
HTTP/1.1 requests from `gateway-check`, and runs the compiler-resolved import closure check.
The stub records each received request's method, path, headers, body size and body bytes in a
temporary sync directory, together with `peer_closed` and `stub_ended` fields. No request
leaves loopback, no real provider or model is called, and TLS certificates and stub state live
outside the repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh
nix develop "path:$PWD" -c bash tests/gateway/run.sh <scenario-or-group> [...]
nix develop "path:$PWD" -c bash tests/gateway/run.sh closure
nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-responses-runtime closure
nix develop "path:$PWD" -c bash tests/gateway/run.sh openai closure
nix develop "path:$PWD" -c bash tests/core/run.sh tests/core/scenarios/openai_chat_check.lean
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GO6 — OpenAI Responses requests are owned through deadline, capacity, handoff, expiry and bounded shutdown, cancel cleanly on early close, isolate siblings, emit one payload-free terminal record per dispatched exchange, and preserve DeepSeek/OpenAI Chat behavior and bounded import closure

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, invoked by
`tests/gateway/run.sh`, for the eight selected route-reaching Responses runtime scenarios; for
the sibling row, the raw concurrent loopback peer `tests/gateway/stream-peer.bun.js` in mode
`openai-responses-sibling` with target path `/openai/v1/responses`; the scripted loopback HTTPS
upstream stub `tests/gateway/upstream-stub.bun.js`; the DeepSeek-typed and OpenAI-typed
credential-store lookup counters inside `gateway-check`; local per-scenario `onExchange`
observer records and the process-wide default observer checked untouched; read-only
runner/server observations (`inFlightCount`, `activeExchangeCount`, `shutdownRemainingIds`,
`shutdownIncomplete`, `shutdownIncompleteCount`, `lastShutdownReport`, carrier and lane
observations); and the `gateway-import-closure-check` executable.

**Boundary.** Loopback TCP requests to `POST /openai/v1/responses` and parsed responses
(status, headers, chunked decoding, terminal-chunk presence, complete or incomplete
termination) plus finite sanitized error envelopes; the stub's recorded requests (method,
path, host, Authorization value and count, Content-Type, Content-Length, Accept, header names
and count, body bytes), request count, `peer_closed` and `stub_ended` fields, and sync gate and
release files; the peer's captured raw wire bytes (`<syncDir>/orsib-b-capture`); the lookup
counters; payload-free `GatewayExchangeRecord` fields (`exchangeId`, `observation.provider`,
`observation.operation`, `observation.requestedModel`, `observedModel`, `outcome`,
`observationTruncated`, usage availability and counts, `sseEvents`, `responseBytes`,
`upstreamCompleted`, `delivery`) with payload-free markers and positive controls; runner and
server observations; existing DeepSeek and OpenAI Chat scenarios; existing contract bytes
`GO1.contract.md` and `GO2.contract.md` and unchanged `GO3.contract.md` rows; and the
compiler-resolved import-closure output.

**Given.** The route is configured with the synthetic deployments built by `buildDeployments`:
the DeepSeek deployments, the OpenAI Chat deployments (including `openai-chat-main` model
`gpt-synthetic-gateway` and `openai-rewrite-main`), and the OpenAI Responses deployments
`openai-responses-main` (provider `openai`, operation `.responses`, requested and upstream
model `gpt-synthetic-responses`, stub loopback origin, credential ref `synthetic-gateway`) and
`openai-responses-rewrite-main` (requested `gpt-synthetic-responses-rewrite`, upstream
`gpt-synthetic-responses-other`). The synthetic static caller bearer is
`synthetic-gateway-caller-bearer`; the synthetic OpenAI provider secret is
`sk-synthetic-gateway-openai-key`; the synthetic DeepSeek provider secret is
`sk-synthetic-gateway-provider-key`; credential stores count DeepSeek- and OpenAI-typed lookups
and support modes `ok`, `missing`, `refused` and `throw`. Deterministic and jumping
`LeanIn.Runtime.Clock` values serve handoff expiry and deadline rows; fixed `maxInFlight`,
`maxPendingHandoffs`, `handoffDeadlineMs`, `shutdownDeadlineMs`, `exchangeDeadlineMs` and
`streamLimits` are chosen per scenario. The request fixtures are
`requests/openai_responses_finite.json`, `requests/openai_responses_stream.json`,
`requests/openai_responses_stream_sibling.json`, `requests/openai_responses_unknown.json` and
`requests/openai_responses_stream_unknown.json`, with existing controls including
`requests/invalid_json.json`, `requests/openai_success_chat.json` and
`requests/openai_stream_chat.json`. The response fixtures are
`responses/openai_responses_finite.json` (usage `9/4/13`, cached detail `2`, reasoning detail
`1`), `responses/openai_responses_stream_success.sse` (named `response.completed`, usage
`12/6/18`), `responses/openai_responses_stream_hold.sse` (one `response.in_progress` frame,
usage `5/4/9`), `responses/openai_responses_stream_no_terminal.sse` (two named events, clean
EOF without terminal event), `responses/openai_responses_stream_limit_pending.sse` (`120`
bytes, accepted prefix `119` under limit `64`),
`responses/openai_responses_finite_tool_call.json`,
`responses/openai_responses_finite_no_usage.json`,
`responses/openai_responses_provider_error*.json` and
`responses/openai_responses_malformed.json`; existing OpenAI Chat and DeepSeek fixtures are
used only by preservation controls. The stub branches `openai-responses-deadline`,
`openai-responses-slow-success`, `openai-responses-stream-slow-head`,
`openai-responses-stream-hold`, `openai-responses-stream-late-claim`,
`openai-responses-stream-sibling` and `openai-responses-shutdown-phases` use sync files under
`<syncDir>` (`openai-responses-capacity-release`, `openai-responses-shutdown-*`,
`openai-responses-release-finite`, `orsib-*`). All fixtures and credentials are synthetic.
`run.sh` first builds the gateway library and both executables.

**When.** The focused contract command from the repository root inside the pinned dev shell,
under the heavy-build flock wrapper, is:

```bash
flock /tmp/maren-heavy-build.lock bash -c 'nix develop "path:$PWD" -c bash tests/gateway/run.sh openai-responses-deadline openai-responses-capacity openai-responses-stream-late-claim openai-responses-stream-early-close openai-responses-stream-sibling openai-responses-shutdown openai-responses-finite-records openai-responses-stream-records closure'
```

Preservation controls, run after the Responses scenarios:

```bash
flock /tmp/maren-heavy-build.lock bash -c 'nix develop "path:$PWD" -c bash tests/gateway/run.sh openai closure'
```

and the narrowed core guard:

```bash
flock /tmp/maren-heavy-build.lock bash -c 'nix develop "path:$PWD" -c bash tests/core/run.sh tests/core/scenarios/openai_chat_check.lean'
```

**Then.** The focused command exits `0`, prints `PASS gateway` with `failed_assertions=0`,
`check_passed=true`, and closure prints
`gateway-leanin import closure check: all assertions passed`. An accepted request makes one
upstream `POST /v1/responses` with five allowlisted headers (`Host`, `Authorization`,
`Content-Type`, `Content-Length`, `Accept`), the OpenAI Authorization, `Accept` matching the
finite or streaming mode, and body bytes byte-identical to the request fixture; OpenAI lookup
`+1`, DeepSeek lookup `+0`. Refusal, authentication, admission, deployment and credential
pre-dispatch paths make no lookup, upstream request or record call beyond the row's expected
OpenAI lookup where a dispatched exchange fails credential resolution; refusal rows leave the
DeepSeek lookup, OpenAI lookup, upstream request and record counts unchanged relative to their
own snapshots. All absence assertions carry same-run affirmative detector controls on the same
detector; record payload-free assertions bind each forbidden marker, secret or bearer to
positive controls and to the record's `reprStr`; response bytes are bound to exact fixture
bytes, not tokens. Each relation binds both operands to their intended sources:

1. **Deadlines (`openai-responses-deadline`).** With `exchangeDeadlineMs := 150`,
   `maxInFlight := 1` and a local observer: (a) a finite request against stub branch
   `openai-responses-deadline` (5s delayed head) returns status `504`,
   `error.code == "upstream_deadline_exceeded"`, `error.type == "server_error"`,
   `error.param == null`, provider secret absent with control, OpenAI lookup `+1`, DeepSeek
   lookup `+0`, upstream request `+1` with `POST /v1/responses`, OpenAI credential and
   `requests/openai_responses_finite.json` body bytes; exactly one new local record with
   provider `openai`, operation `responses`, observed model `none`, outcome `.deadline`,
   `upstreamCompleted == false`, delivery `.responseUnconfirmed`; `inFlightCount == 0`;
   (b) a streaming request against stub branch `openai-responses-stream-slow-head` returns the
   same finite `504`/`upstream_deadline_exceeded`/`server_error` envelope with no
   `Transfer-Encoding`, one upstream streaming `POST /v1/responses`, and one new local record
   with provider `openai`, operation `responses`, observed model `none`, outcome `.deadline`,
   `upstreamCompleted == false`, delivery `.deadline`, permit released
   (`inFlightCount == 0`); (c) a streaming request against stub branch
   `openai-responses-stream-hold` returns status `200`, chunked, decoded bytes equal to
   `responses/openai_responses_stream_hold.sse` byte-for-byte, no terminal chunk, incomplete
   termination, provider secret absent with control, one upstream streaming `POST /v1/responses`,
   and one new local record with provider `openai`, operation `responses`, observed model
   `gpt-synthetic-responses`, outcome `.deadline`, `upstreamCompleted == false`, delivery
   `.deadline`, usage `availability == partial`, input `.known 5`, output `.known 4`, total
   `.known 9`, permit released (`inFlightCount == 0`); (d) under a 5000 ms deadline control
   server with a local observer, finite success against stub branch
   `openai-responses-success` returns status `200` with body bytes equal to
   `responses/openai_responses_finite.json` and one record with provider `openai`, operation
   `responses`, outcome `.success`, `upstreamCompleted == true`, delivery
   `.responseUnconfirmed`, and streaming success against `openai-responses-stream-success`
   returns status `200` with bytes equal to `responses/openai_responses_stream_success.sse`
   and forwarded `X-Request-Id: synthetic-responses-request-id-stream` and one record with
   provider `openai`, operation `responses`, outcome `.success`, `upstreamCompleted == true`,
   delivery `.delivered`; scenario totals DeepSeek lookup `+0`, OpenAI lookup `+5`, upstream
   requests `+5`.
1. **Capacity refusal and stopped runner (`openai-responses-capacity`).** With
   `maxInFlight := 1` and a local observer, a first slow finite request against stub branch
   `openai-responses-slow-success` dispatches (upstream request snapshot `+1`); while it is in
   flight, a second valid finite request returns status `502`, `error.code ==
   "upstream_failed"`, `error.type == "server_error"`, `error.param == null`, with DeepSeek
   lookup `+0`, OpenAI lookup `+1` total (no second lookup), upstream request count `+1` total
   (no second POST), local record count delta `0`, and `inFlightCount == 1`; after writing the
   stub release file, the first request returns status `200` with body bytes equal to
   `responses/openai_responses_finite.json`, one local record with provider `openai`,
   operation `responses`, observed model `gpt-synthetic-responses`, outcome `.success`,
   `upstreamCompleted == true`, delivery `.responseUnconfirmed`, one upstream
   `POST /v1/responses` with OpenAI credential and `requests/openai_responses_finite.json`
   body bytes, and permit released (`inFlightCount == 0`); a control success request returns
   status `200` with body bytes equal to `responses/openai_responses_finite.json` and one
   success record; a stopped `Exchange.Runner.new` with `maxInFlight := 1` and a local observer
   reports `shutdown.complete == true`, refuses `admitFinite`, `admitStreaming` and
   `tryReserve`, makes DeepSeek lookup `+0`, OpenAI lookup `+0`, upstream `+0`, adds `0`
   records and has `inFlightCount == 0`.
1. **Late claim under expired handoff (`openai-responses-stream-late-claim`).** With
   `exchangeDeadlineMs := 600000`, `maxInFlight := 1`, `maxPendingHandoffs := 1`,
   `handoffDeadlineMs := 100`, a jumping clock advancing 1s per read and a local observer: a
   streaming request against stub branch `openai-responses-stream-late-claim` returns status
   `200`, head present, chunked, decoded bytes empty, no terminal chunk, incomplete
   termination; exactly one new local record with provider `openai`, operation `responses`,
   observed model `none`, outcome `.cancelled`, `upstreamCompleted == false`, delivery
   `.notRun`, usage `availability == unknown`; OpenAI lookup `+1`, DeepSeek lookup `+0`,
   upstream request `+1` with streaming `POST /v1/responses`, OpenAI credential and
   `requests/openai_responses_stream.json` body bytes, stub `peer_closed == "true"`, permit
   released (`inFlightCount == 0`), one upstream request for that exchange. With the clock step
   reset to `0`, a subsequent streaming request against stub branch
   `openai-responses-stream-success` returns status `200` with bytes equal to
   `responses/openai_responses_stream_success.sse` and forwarded `X-Request-Id:
   synthetic-responses-request-id-stream`, and one new record with provider `openai`,
   operation `responses`, outcome `.success`, `upstreamCompleted == true`, delivery
   `.delivered`; final local record count `2` with two distinct exchange ids, final upstream
   request snapshot `+2`, OpenAI lookup snapshot `+2`, DeepSeek lookup unchanged `+0`.
1. **Downstream early close (`openai-responses-stream-early-close`).** With a local observer,
   a streaming request against stub branch `openai-responses-stream-hold` whose downstream
   client closes after receiving the hold fixture frame returns status `200`, head present,
   chunked, decoded bytes equal to `responses/openai_responses_stream_hold.sse` byte-for-byte,
   no terminal chunk, incomplete termination, provider secret absent with control; exactly one
   new local record with provider `openai`, operation `responses`, observed model
   `gpt-synthetic-responses`, outcome `.cancelled`, `upstreamCompleted == false`, delivery
   `.closedEarly`, usage `availability == partial`, input `.known 5`, output `.known 4`, total
   `.known 9`, `sseEvents == 1`; OpenAI lookup `+1`, DeepSeek lookup `+0`, upstream request
   `+1` with streaming `POST /v1/responses`, OpenAI credential and
   `requests/openai_responses_stream.json` body bytes, stub `peer_closed == "true"` and
   `stub_ended == "false"` (one upstream cancel/close attempt, never ended), permit released
   (`inFlightCount == 0`), one record and one upstream request after a settle wait; a
   subsequent streaming success control against stub branch `openai-responses-stream-success`
   returns status `200` with bytes equal to `responses/openai_responses_stream_success.sse`
   and forwarded `X-Request-Id: synthetic-responses-request-id-stream`, one new record with
   provider `openai`, operation `responses`, outcome `.success`, `upstreamCompleted == true`,
   delivery `.delivered`, permit released.
1. **Sibling isolation (`openai-responses-stream-sibling`).** With `maxInFlight := 2`,
   `handoffDeadlineMs := 150`, `maxPendingHandoffs := 4`, a local observer and the
   `openai-responses-sibling` peer targeting `/openai/v1/responses`: connection B's first
   chunk is observed while `0` records exist; connection A (body
   `requests/openai_responses_stream_sibling.json`) resets before its upstream head is
   released; A is reaped to exactly one record with delivery `.notRun`, `upstreamCompleted ==
   false`, outcome `.cancelled`, provider `openai`, operation `responses`, observed model
   `none`; after A the upstream request snapshot is `+2`, with request 1 body
   `requests/openai_responses_stream.json` (B) and request 2 body
   `requests/openai_responses_stream_sibling.json` (A); B is neither `stub_ended` nor
   `peer_closed` before its release; while B remains live, streaming request C against stub
   branch `openai-responses-stream-success` returns status `200` with bytes equal to
   `responses/openai_responses_stream_success.sse` and forwarded `X-Request-Id:
   synthetic-responses-request-id-stream`, one new delivered success record, total records
   `2`, B still not ended; after release the peer exits `0` and B's captured raw wire response
   parses as complete success with decoded bytes equal to
   `responses/openai_responses_stream_success.sse` and forwarded `X-Request-Id:
   synthetic-responses-request-id-sibling`; record count `3` with exactly one `.notRun` record
   and two `.delivered` success records whose provider is `openai`, operation `responses`,
   model `gpt-synthetic-responses`, `upstreamCompleted == true`, usage `availability ==
   complete` with input `12` and output `6`, and three distinct exchange ids; streaming request
   D returns the same success fixture with one new delivered record; final record count `4`
   with three delivered records and four distinct exchange ids; DeepSeek lookup unchanged
   `+0`, OpenAI lookup snapshot `+4`, upstream requests snapshot `+4`; upstream request
   numbers 1..4 carry bodies B, A, C, D with streaming path `/v1/responses` and OpenAI
   Authorization.
1. **Bounded OpenAI Responses shutdown (`openai-responses-shutdown`).** With
   `maxInFlight := 2`, `shutdownDeadlineMs := 3000`, `exchangeDeadlineMs := 30000`,
   `handoffDeadlineMs := 5000` and a local observer: before dispatch there are `0` in-flight
   exchanges, `2` fixed carriers with stable carrier tids and lane ownership; a loopback finite
   request against `openai-responses-shutdown-phases` role `finite` and a loopback streaming
   request role `claimed` are dispatched (upstream request snapshot `+2`, claimed first chunk
   sent and observed, stream head plus hold frame); during them there are `2` in-flight
   exchanges, `2` carriers and unchanged carrier tids; `server.stop` returns within the bounded
   watchdog with `.ok ()`; after stop `inFlightCount == 0`, `activeExchangeCount == 0`,
   `shutdownRemainingIds == []`, `shutdownIncomplete == false`; two local records settle: the
   finite record has provider `openai`, operation `responses`, observed model `none`, outcome
   `.cancelled`, `upstreamCompleted == false`, delivery `.responseUnconfirmed`; the claimed
   streaming record has provider `openai`, operation `responses`, observed model
   `gpt-synthetic-responses`, outcome `.cancelled`, `upstreamCompleted == false`, delivery
   `.closedEarly`; exchange ids distinct; both upstream requests eventually have
   `peer_closed == "true"` or `stub_ended == "true"`; total upstream requests snapshot `+2`
   (one finite `POST /v1/responses` with OpenAI credential and
   `requests/openai_responses_finite.json` body bytes, one streaming request with OpenAI
   credential and `requests/openai_responses_stream.json` body bytes), DeepSeek lookup `+0`,
   OpenAI lookup `+2`; a second `Exchange.Runner.shutdown` succeeds and keeps record count `2`,
   `inFlightCount == 0` and upstream request count snapshot `+2`.
1. **Finite terminal records (`openai-responses-finite-records`).** With a 5000 ms deadline,
   `maxInFlight := 2` and a local observer (default process-wide observer untouched delta `0`):
   a success finite request against stub branch `openai-responses-success` returns status
   `200` with body bytes equal to `responses/openai_responses_finite.json`, provider secret
   absent with control, OpenAI lookup `+1`, DeepSeek lookup `+0`, upstream request `+1` with
   `POST /v1/responses`, OpenAI credential and `requests/openai_responses_finite.json` body
   bytes; one record with provider `openai`, operation `responses`, model
   `gpt-synthetic-responses`, outcome `.success`, usage `availability == complete`, input
   `.known 9`, output `.known 4`, total `.known 13`, cacheRead `.known 2`, reasoning
   `.known 1`, `upstreamCompleted == true`, delivery `.responseUnconfirmed`, payload-free
   markers absent with positive controls; a finite provider error against stub branch
   `openai-responses-status-400` returns status `400`, `error.code ==
   "synthetic_openai_responses_code"`, `error.type == "invalid_request_error"`,
   `error.param == null`, one upstream request, one record with provider `openai`, operation
   `responses`, outcome `.providerError (some 400) none`, `upstreamCompleted == false`,
   delivery `.responseUnconfirmed`, exchange id distinct from the success record, payload-free;
   refusals emit no record and make no provider call (missing authorization `401 unauthorized`;
   invalid JSON `400 invalid_json`; unknown model `404 deployment_not_found`; credential modes
   `missing`, `refused` and `throw` each `500 provider_credential_failed` with DeepSeek lookup
   `+0`, OpenAI lookup `+1`, upstream `+0` and record delta `0`); under
   `exchangeDeadlineMs := 150`, a finite request against stub branch `openai-responses-deadline`
   returns `504 upstream_deadline_exceeded`/`server_error` with one record with provider
   `openai`, operation `responses`, outcome `.deadline`, `upstreamCompleted == false`,
   delivery `.responseUnconfirmed`, payload-free.
1. **Streaming terminal records (`openai-responses-stream-records`).** With a 5000 ms
   deadline, `maxInFlight := 1` and a local observer (default process-wide observer untouched
   delta `0`): streaming success against stub branch `openai-responses-stream-success` returns
   status `200` with bytes equal to `responses/openai_responses_stream_success.sse` and
   forwarded `X-Request-Id: synthetic-responses-request-id-stream`, one record with provider
   `openai`, operation `responses`, model `gpt-synthetic-responses`, outcome `.success`,
   `upstreamCompleted == true`, delivery `.delivered`, payload-free; clean EOF without a
   terminal event against stub branch `openai-responses-stream-no-completion` returns status
   `200`, chunked, decoded bytes equal to
   `responses/openai_responses_stream_no_terminal.sse` byte-for-byte, no terminal chunk,
   incomplete termination, one record with provider `openai`, operation `responses`, outcome
   `.truncated`, `upstreamCompleted == false`, delivery `.failed`, payload-free; a streaming
   `400` pre-commit error against stub branch `openai-responses-status-400` returns status
   `400`, `error.code == "synthetic_openai_responses_code"`, `error.type ==
   "invalid_request_error"`, `error.param == null`, one record with provider `openai`,
   operation `responses`, outcome `.providerError (some 400) none`, `upstreamCompleted ==
   false`, delivery `.preCommitError`, exchange id distinct from the success record,
   payload-free; under `streamLimits := { maxPendingEventBytes := 64, maxResponseBytes :=
   some 1024 }`, stub branch `openai-responses-stream-limit-single` returns status `200`,
   chunked, decoded bytes equal to the `119`-byte accepted prefix (`responses/
   openai_responses_stream_limit_pending.sse` minus its final byte) byte-for-byte, no terminal
   chunk, incomplete termination, provider secret absent with control, one record with
   provider `openai`, operation `responses`, observed model `none`, outcome `.limitBreach
   (pendingEventBytes 65 64)`, `upstreamCompleted == false`, delivery `.limitBreach
   (pendingEventBytes 65 64)`, payload-free; each dispatched row has one upstream streaming
   `POST /v1/responses` with OpenAI credential and request fixture body bytes and the expected
   lookup deltas.
1. **Preservation and closure.** Existing DeepSeek and OpenAI Chat scenarios pass unchanged
   (the `openai` group's 40 scenarios and `closure`; existing DeepSeek groups also remain
   green when the full gateway suite runs), `GO1.contract.md` and `GO2.contract.md` bytes and
   all unchanged `GO3.contract.md` rows are unchanged, the narrowed core guard check prints
   `openai_chat_check: PASS`, the `openai` group command exits `0` and prints `PASS gateway`
   with `failed_assertions=0` and `check_passed=true`, and `gateway-import-closure-check`
   prints `gateway-leanin import closure check: all assertions passed`.

**Why.** Owned through the same per-exchange handoff owner, permit pool, bounded carrier
executor, deadline and cancellation paths, bounded shutdown and payload-free terminal record
observer, OpenAI Responses exchanges settle with first-wins cleanup, one permit release, one
upstream cancel or close attempt and one terminal record per dispatched exchange, distinguish
upstream completion from downstream delivery, isolate siblings, and keep DeepSeek and OpenAI
Chat plus the bounded import closure unchanged.

**Reachability and Base observation.** At base revision
`0142b047405d63f80f97b94ac69ff15bba2c2495`, `Reachability` for all eight selected GO6
scenarios is `new surface`, sharing the base observation for the intended external boundary
`POST /openai/v1/responses` absent under any name. Absence evidence observed on an isolated
`git archive` copy of the base revision outside the repository (the base archive's own
`openai-unimplemented-targets`, `openai-finite-success` and `openai-route` scenarios exited
`0`): base `LlmGatewayLeanin/Config.lean` defines only `chatCompletionsPath` and
`openAIChatCompletionsPath` (no `openAIResponsesPath`); base `Policy.checkHead` accepts only
those two targets and throws `.routeNotFound` otherwise before any body read; base
`admitAndPlan` hardcodes `operation := .chatCompletions`. The base archive has no Responses
fixture; its own `openai-unimplemented-targets` scenario drives `POST /openai/v1/responses`
with the base's available valid synthetic JSON body and observes status `404` with JSON
`error.code == "route_not_found"`, `error.type == "invalid_request_error"`,
`error.param == null`, zero lookups, zero upstream requests and zero records, so no
ownership, deadline, capacity or record outcome on a Responses route is observable
pre-change. Because base `Policy.checkHead` refuses the target before any body read, the
base's available valid JSON body suffices to observe absence. Detector-validity control (a
separate role, same raw loopback response/header/body parser and counters): on the same
isolated base archive, the base revision's own `openai-finite-success` and `openai-route`
scenarios exited `0` and observe existing `POST /openai/v1/chat/completions` and the DeepSeek
route control returning status `200` with fixture byte-equal bodies and expected lookup and
upstream counters through the same response and counter detectors; base existing
lifecycle/record scenarios are byte-pinned at base and exercise the same detectors.
Equivalent-exposure check: base has no other ingress target dispatching
`Operation.responses`; only DeepSeek Chat and OpenAI Chat targets are routed, base
`tests/core/scenarios/openai_chat_check.lean` guards gateway sources against Responses route
tokens, and the existing `openai-handoff` and `openai-shutdown-incomplete` checks exercise
provider-agnostic `Handoff`/`Exchange.Runner` APIs with OpenAI Chat rather than a Responses
ingress boundary; no equivalent OpenAI Responses gateway exposure exists under another name.
Because this is a `new surface`, no pre-fix assertion red is reconstructed or manufactured, no
staged cut and no watchdog timeout substitute; the approved contract is pinned and green on
the final bytes. Deviation note: the base archive lacks a Responses fixture, so the base
absence observation used the base's own `openai-unimplemented-targets`, `openai-finite-success`
and `openai-route` scenarios and base source evidence rather than a raw Responses-body probe;
the shared evidence roles are unchanged. The two provider-agnostic checks
`openai-responses-handoff` and `openai-responses-shutdown-incomplete` are excluded from this
contract: they exercise public `Handoff`/`Exchange.Runner` APIs existing at base without
driving the new `/openai/v1/responses` route, so they would pass unchanged at base and are
vacuous for the new gateway boundary; they remain additional gateway checks without a
contract claim here.

**Scenarios and group.** `openai-responses-deadline`, `openai-responses-capacity`,
`openai-responses-stream-late-claim`, `openai-responses-stream-early-close`,
`openai-responses-stream-sibling`, `openai-responses-shutdown`,
`openai-responses-finite-records`, `openai-responses-stream-records`; group
`openai-responses-runtime` (all 10, including the two excluded additional checks
`openai-responses-handoff` and `openai-responses-shutdown-incomplete`, which carry no
contract relation here).

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh
openai-responses-deadline openai-responses-capacity openai-responses-stream-late-claim
openai-responses-stream-early-close openai-responses-stream-sibling
openai-responses-shutdown openai-responses-finite-records openai-responses-stream-records
closure` (wrapped in `flock /tmp/maren-heavy-build.lock bash -c '...'` under the pinned dev
shell).
