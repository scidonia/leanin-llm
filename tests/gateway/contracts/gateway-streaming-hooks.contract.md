# Loopback DeepSeek gateway streaming lifecycle hooks

The `packages/gateway-leanin` package exposes the public `LlmGatewayLeanin` loopback route and
the `GatewayConfig.lifecycleHooks` configuration boundary for streaming exchanges. A streaming
request that reaches depositing its opened exchange in the handoff owner carries its gateway
ingress handle through the handoff entry and the internal direct client's attempt boundary, and
ends that gateway ingress boundary exactly once on the single terminal entry-removal path:
delivered, downstream early close, a hard pending-event limit breach, a post-deposit deadline,
a pending-handoff expiry reap, a late-claim expiry reap, or a shutdown reap. `tests/gateway/run.sh`
builds the gateway library and its `gateway-check` and `gateway-import-closure-check` executables
through Lake, generates runtime TLS certificates in a temporary directory outside the repository,
starts the scripted loopback HTTPS upstream stub `tests/gateway/upstream-stub.bun.js` on
`127.0.0.1:0`, and drives raw loopback HTTP/1.1 requests from `gateway-check`. The concurrent and
shutdown rows also use `tests/gateway/stream-peer.bun.js` for two concurrent loopback
connections. The stub records each received request's method, path, headers, body size and body
bytes in a temporary sync directory. No request leaves loopback, no real provider or model is
called, and TLS certificates, stub state and the check's hook event log live outside the
repository.

The `gateway-check` scenarios below construct routes through the public `LlmGatewayLeanin.Route.start`
and `GatewayConfig`/`GatewayConfig.create` API with recording or throwing
`Llm.Instrumentation.Hooks` implementations, and assert on callback invocations, the loopback
streaming response bytes and framing, the terminal observer record, the credential lookup
counter, and the stub's recorded request wire. Each scenario emits a `stream-hooks` marker and a
scenario marker through the check's report lines.

Commands from the repository root inside the pinned dev shell:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-delivered stream-record-early-close stream-record-limit-breach stream-record-deadline stream-record-concurrent stream-record-late-claim stream-record-shutdown stream-record-noop-parity stream-record-containment stream-record-payload-free
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-hooks
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

**Reachability.** At base revision `e241a4266ae6b51f27847d28fc39c62f6acb9768` the gateway ingress
start at `Route.handleRequest` entry, the refusal, finite and pre-commit streaming ingress ends,
the `Handoff.Entry`/`deposit` ingress-handle carry, `ExchangeOptions.parentIngress` on
`Runner.openStreaming`, and the internal direct client's attempt-parent wiring already exist and
fire. What is absent at that base is the post-deposit streaming ingress end: `Exchange.finalizeRemoved`
takes no ingress handle and never calls `Hooks.runIngressEnd`, `finalizeClaimed`/`reapEntryAsync`/
`reapExpiredClaim` pass no handle, and `Runner` carries no lifecycle-hooks field. Consequently a
streaming exchange that reaches deposit — delivered, early-closed, limit-breached, deadline-failed,
or reaped as pending expiry, late-claim expiry or shutdown — leaves its gateway ingress handle
without any ingress-end callback, while the gateway ingress start and the internal client attempt
pair fire.

In an isolated extraction of that revision (`git archive e241a4266ae6b51f27847d28fc39c62f6acb9768 | tar -x -C <tmp>`
with the identical scenario and script bytes and the extraction's committed C3 gateway sources),
`lake build gateway-check` completes (`Build completed successfully (581 jobs)`) and
`nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-delivered stream-record-early-close stream-record-limit-breach stream-record-deadline stream-record-concurrent stream-record-late-claim stream-record-shutdown stream-record-noop-parity stream-record-containment stream-record-payload-free`
exits `1` with `failed_assertions=129` and `check_passed=false`. Every scenario reaches its own
gateway ingress-end assertions and fails there, with no compile, skip, fixture or collection
error: `failure=stream-record-delivered.ingress_end_count: expected 1 got 0`,
`failure=stream-record-early-close.ingress_end_count: expected 1 got 0`,
`failure=stream-record-limit-breach.ingress_end_count: expected 1 got 0`,
`failure=stream-record-deadline.postdeposit.ingress_end_count: expected 1 got 0`,
`failure=stream-record-concurrent.ingress_end_count: expected 2 got 0`,
`failure=stream-record-late-claim.ingress_end_count: expected 1 got 0`,
`failure=stream-record-shutdown.ingress_end_count: expected 2 got 0`,
`failure=stream-record-noop-parity.observer-disabled.ingress_end_count: expected 1 got 0`,
`failure=stream-record-containment.t1.delivered.ingress_end_count: expected 1 got 0`,
`failure=stream-record-containment.t2.delivered.ingress_end_count: expected 1 got 0`, and
`failure=stream-record-payload-free.ingress_end_count: expected 2 got 0`, together with the
missing ingress-end handle equality, token equality and closed `IngressEndFacts` assertions on
the same rows (the pre-commit deadline row in `stream-record-deadline` already passes at base).
On the implementation revision the post-deposit streaming ingress end fires once on each of
these paths with the matching gateway handle and closed outcome in stream mode. The base
observation is therefore `red` at `e241a4266ae6b51f27847d28fc39c62f6acb9768` for the C4 rows.

### GC16 — A delivered streaming exchange fires one gateway ingress pair and one client attempt pair with the gateway parent and response parity against the no-op control

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, sending one raw loopback streaming request to a route started with
recording `Llm.Instrumentation.Hooks` and the same request to a route started with
`Llm.Instrumentation.Hooks.noop`.

**Boundary.** `GatewayConfig.lifecycleHooks` and the gateway ingress start/end callbacks plus the
internal direct client's attempt start/end callbacks with `mode == .stream` and
`parentIngress := some gatewayIngress`; the loopback response status, headers, chunked framing,
decoded body and terminal chunk; the credential lookup counter and the stub's recorded request
wire.

**Given.** A fresh recording-hook route and a fresh explicit-noop control route with the synthetic
deployments binding `deepseek-chat-main` to `deepseek-chat`, static bearer
`synthetic-gateway-caller-bearer`, counting credential store returning
`sk-synthetic-gateway-provider-key`, `storeMode := "ok"` and stub scenario `stream-success`. The
request fixture is `requests/stream_true.json` and the response fixture is
`responses/stream_success.sse` (`602` bytes, two chunk events plus `data: [DONE]`, usage
`prompt_tokens 11`, `completion_tokens 7`, `total_tokens 18`, cache `3`, reasoning `2`,
`chatcmpl-syn-stream-1`, `X-Request-Id: synthetic-request-id-stream`).

**When.** `gateway-check` sends the `requests/stream_true.json` streaming request to the recording
route, then sends the same request to the explicit-noop control route, and inspects both responses
and the recording event log without further requests.

**Then.** The routes establish these relations:

1. The recording route response is status `200` with head present, exactly one `Content-Type:
   text/event-stream`, one `Transfer-Encoding` containing `chunked`, a terminal chunk, decoded
   bytes equal to `responses/stream_success.sse` byte-for-byte, exactly one `X-Request-Id:
   synthetic-request-id-stream`, no forbidden streaming header, credential lookups `+1`, stub
   requests `+1`, and one captured upstream `POST /chat/completions` with `Accept:
   text/event-stream` and body equal to `requests/stream_true.json`.
1. The control route response matches the recording response: equal status, equal parsed header
   list, byte-identical decoded body equal to `responses/stream_success.sse`, equal terminal chunk
   presence, and the control route adds `+1` credential lookup and `+1` stub request.
1. The recording hook log contains exactly four events in order `ingressStart`, `attemptStart`,
   `attemptEnd`, `ingressEnd`, with one entry in each hook array, a gateway surface on the
   ingress start, a non-`none` ingress handle, zero ingress events with surface `.client`, a
   stream-mode attempt start binding `provider == .deepSeek`, `operation == .chatCompletions`,
   `usageRole == .owner`, `deploymentId == some "deepseek-chat-main"` and `parent == some` the
   exact gateway ingress start handle, a non-`none` attempt handle with a token distinct from the
   ingress token matched exactly by the attempt end, and an ingress end receiving the exact
   gateway ingress start handle with `{ outcome := .completed, mode := some .stream }`.
1. The attempt end observation binds outcome `.success`, provider `.deepSeek`, operation
   `.chatCompletions`, requested model `"deepseek-chat"`, deployment id `some
   "deepseek-chat-main"`, observed model `some "deepseek-chat"`, usage role `.owner`, usage
   availability `.complete`, input `.known 11`, output `.known 7`, total reported `.known 18`,
   `sseEvents == 3` and `responseBytes == 602`; the event indices satisfy ingress start,
   attempt start, attempt end and ingress end in that order, and a short settle leaves every hook
   count at one.
1. The rendered hook records contain the benign configured deployment id `deepseek-chat-main`
   while the same substring detector finds none of the request marker `stream marker`, response
   marker `chatcmpl-syn-stream-1`, URL scheme `https://`, header name `Authorization`, caller
   bearer `synthetic-gateway-caller-bearer` or provider secret `sk-synthetic-gateway-provider-key`
   in them, with each marker found in its explicit control string.

**Why.** A delivered streaming exchange brackets one gateway ingress pair around exactly one
stream-mode client attempt pair whose parent is the gateway ingress handle and whose end carries
the payload-free success observation, leaving response framing identical to the no-op control.

**Scenarios and group.** `stream-record-delivered`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-delivered`

### GC17 — Downstream early close ends the streaming gateway ingress once with closedEarly/stream and preserves the no-terminal-chunk rule and permit return

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, driving a raw loopback streaming request to a recording-hook route
and closing the downstream connection once the held first SSE chunk arrives.

**Boundary.** `GatewayConfig.lifecycleHooks` ingress and attempt callbacks observed through the
recording event log, the loopback streaming response framing and decoded bytes, the terminal
observer record, the credential lookup counter and the stub's recorded request wire.

**Given.** A fresh recording-hook route with `exchangeDeadlineMs := 5000`, `maxInFlight := 1`,
default `handoffDeadlineMs`, `storeMode := "ok"` and stub scenario `stream-hold`, which writes the
chunked head and `responses/stream_hold.sse` (`273` bytes, usage `5/4/9`, `chatcmpl-syn-hold-1`)
then holds. The request fixture is `requests/stream_true.json`. A control request under stub
scenario `stream-success` uses `responses/stream_success.sse`.

**When.** `gateway-check` sends `requests/stream_true.json`, reads incrementally until the
decoded bytes equal `responses/stream_hold.sse`, closes the connection on reach (`closeOnReach`)
under a bounded `4000` ms cap, waits for the terminal record, then sends one control streaming
request under stub scenario `stream-success` on the same route.

**Then.** The responses and hook log establish these relations:

1. The early-close response has head present, status `200`, `Transfer-Encoding` containing
   `chunked`, decoded bytes equal to `responses/stream_hold.sse` byte-for-byte, no terminal chunk
   and an incomplete chunked stream; credential lookups `+1`, stub requests `+1`, and one
   captured upstream `POST /chat/completions` with `Accept: text/event-stream` and body equal to
   `requests/stream_true.json`.
1. The observer adds exactly one record with observation outcome `.cancelled`,
   `upstreamCompleted == false`, delivery `.closedEarly`, usage availability `.partial` with
   input `.known 5`, output `.known 4` and total reported `.known 9`, and `sseEvents == 1`.
1. The hook log holds exactly one each of `ingressStart`, `attemptStart`, `attemptEnd`,
   `ingressEnd` in that order: the ingress start carries surface `.gateway` and a non-`none`
   handle; the attempt start binds `mode == .stream`, provider `.deepSeek`, operation
   `.chatCompletions`, usage role `.owner`, deployment id `some "deepseek-chat-main"` and
   `parent == some` the exact gateway ingress start handle; the attempt end receives the exact
   attempt handle and an observation with outcome `.cancelled`, usage partial `5/4/9`,
   `sseEvents == 1`; the ingress end receives the exact gateway ingress start handle with
   `{ outcome := .closedEarly, mode := some .stream }`; ordering holds and a settle leaves every
   hook count and the record count unchanged (no double end).
1. The control streaming request returns status `200` with chunked framing, a terminal chunk,
   decoded bytes equal to `responses/stream_success.sse` and one `X-Request-Id:
   synthetic-request-id-stream`; it appends a second four-event pair in order with a distinct
   non-`none` ingress start handle, an attempt start parented by that handle, an attempt end
   observation outcome `.success` with usage complete `11/7/18`, `sseEvents == 3` and
   `responseBytes == 602`, and an ingress end `{ outcome := .completed, mode := some .stream }`,
   proving the permit returned and handle correlation holds for a later exchange.

**Why.** A downstream close after the streaming head ends the gateway ingress exactly once with
closedEarly in stream mode, matches the cancelled attempt pair and handle, and leaves the
bounded permit and handle correlation available for the next streaming exchange.

**Scenarios and group.** `stream-record-early-close`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-early-close`

### GC18 — A hard pending-event limit breach ends the streaming gateway ingress once with limitBreach/stream and preserves prefix delivery

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, sending one raw loopback streaming request to a recording-hook
route configured with a hard pending-event limit.

**Boundary.** `GatewayConfig.lifecycleHooks` ingress and attempt callbacks observed through the
recording event log, `GatewayConfig.streamLimits`, the loopback streaming response framing and
decoded bytes, the terminal observer record, the credential lookup counter and the stub's
recorded request wire.

**Given.** A fresh recording-hook route with `exchangeDeadlineMs := 5000`, `maxInFlight := 1` and
`streamLimits := { maxPendingEventBytes := 64, maxResponseBytes := some 1024 }`; `storeMode :=
"ok"`, stub scenario `stream-limit-single`. The request fixture is `requests/stream_true.json`;
`responses/stream_limit_pending.sse` is `125` bytes and its valid prefix is `124` bytes (the last
byte is the first offending pending-event byte).

**When.** `gateway-check` sends `requests/stream_true.json` under a bounded `4000` ms read and
inspects the response, the single terminal record and the hook log.

**Then.** The exchange establishes these relations:

1. The response has head present, status `200`, chunked framing, decoded bytes equal to the
   `124`-byte valid prefix, no terminal chunk and an incomplete chunked stream; credential lookups
   `+1`, stub requests `+1`, and one captured upstream `POST /chat/completions` with `Accept:
   text/event-stream` and body equal to `requests/stream_true.json`.
1. The observer adds exactly one record with observation outcome `.limitBreach (.pendingEventBytes
   65 64)`, delivery `.limitBreach (.pendingEventBytes 65 64)`, `upstreamCompleted == false`,
   observation `responseBytes == 124`, `sseEvents == 1`, usage availability `.partial` with input
   `.known 11`, output `.known 7` and total reported `.missing`.
1. The hook log holds exactly one each of `ingressStart`, `attemptStart`, `attemptEnd`,
   `ingressEnd` in that order: the ingress start carries surface `.gateway` and a non-`none`
   handle; the attempt start binds `mode == .stream`, provider `.deepSeek`, operation
   `.chatCompletions`, usage role `.owner`, deployment id `some "deepseek-chat-main"` and
   `parent == some` the exact gateway ingress start handle; the attempt end receives the exact
   attempt handle and an observation outcome `.limitBreach (.pendingEventBytes 65 64)` with
   `responseBytes == 124`, `sseEvents == 1`, usage input `.known 11`, output `.known 7` and total
   `.missing`; the ingress end receives the exact gateway ingress start handle with `{ outcome :=
   .limitBreach, mode := some .stream }`; ordering holds and a settle leaves the counts unchanged.

**Why.** A hard pending-event limit breach delivers only the valid leading prefix, ends the
gateway ingress once with limitBreach in stream mode, and matches the attempt pair and handle.

**Scenarios and group.** `stream-record-limit-breach`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-limit-breach`

### GC19 — Streaming pre-commit and post-deposit deadline outcomes end the gateway ingress once with deadline/stream and matching attempt pairs

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, sending raw loopback streaming requests to fresh recording-hook
routes: one whose upstream head stalls beyond the deadline and one whose upstream head succeeds
and whose body then stalls beyond the deadline.

**Boundary.** `GatewayConfig.lifecycleHooks` ingress and attempt callbacks observed through the
recording event log, `GatewayConfig.exchangeDeadlineMs`, the loopback response (finite error
envelope or chunked streaming prefix), the terminal observer record, the credential lookup
counter and the stub's recorded request wire.

**Given.** Two rows on fresh recording-hook routes with `storeMode := "ok"`,
`requests/stream_true.json` and `responses/stream_hold.sse` (`273` bytes, usage `5/4/9`):
row 1 with `exchangeDeadlineMs := 250` and stub scenario `stream-slow-head` withholding headers
for `5000` ms; row 2 with `exchangeDeadlineMs := 150`, `maxInFlight := 1` and stub scenario
`stream-stall-body` writing the streaming head and `responses/stream_hold.sse` then holding. A
sibling request after row 2 uses stub scenario `stream-success` and `responses/stream_success.sse`.

**When.** `gateway-check` sends `requests/stream_true.json` bounded by a `3000` ms read in each
row, inspects the response, the single record and the hook log, then sends one sibling streaming
request under `stream-success` on row 2's route.

**Then.** The rows establish these relations:

1. **Pre-commit deadline.** Row 1 returns the finite sanitised error envelope `504`
   `upstream_deadline_exceeded` `server_error` with `param == null` and no `Transfer-Encoding`,
   `X-Request-Id` or `Retry-After`; credential lookups `+1` and stub requests `+1` with `Accept:
   text/event-stream`; the hook log holds exactly four events in order `ingressStart`,
   `attemptStart`, `attemptEnd`, `ingressEnd` with a gateway ingress start, an exact gateway
   parent on the stream attempt start, an attempt end outcome `.deadline`, and an ingress end
   `{ outcome := .deadline, mode := some .stream }`, with no extra events after a settle.
1. **Post-deposit deadline.** Row 2 returns head present, status `200`, chunked framing, decoded
   bytes equal to `responses/stream_hold.sse`, no terminal chunk and an incomplete chunked stream;
   credential lookups `+1`, stub requests `+1` and one captured upstream `POST /chat/completions`
   with `Accept: text/event-stream` and unchanged body. The observer adds exactly one record with
   observation outcome `.deadline`, delivery `.deadline`, `upstreamCompleted == false`, usage
   availability `.partial` with input `.known 5` and output `.known 4`, `sseEvents == 1` and
   `responseBytes == 273`, and a settle leaves the record count unchanged.
1. **Post-deposit hook pair.** Row 2's hook log holds exactly one each of `ingressStart`,
   `attemptStart`, `attemptEnd`, `ingressEnd` in order with a gateway surface and non-`none`
   ingress handle, a stream-mode attempt start binding provider `.deepSeek`, operation
   `.chatCompletions`, usage role `.owner`, deployment id `some "deepseek-chat-main"` and
   `parent == some` the exact gateway ingress handle, an attempt end receiving the exact attempt
   handle with observation outcome `.deadline`, and an ingress end receiving the exact gateway
   ingress handle with `{ outcome := .deadline, mode := some .stream }`; a settle adds no event.
1. **Sibling after post-deposit deadline.** The sibling streaming request returns status `200`,
   chunked framing, a terminal chunk, decoded bytes equal to `responses/stream_success.sse` and
   one `X-Request-Id: synthetic-request-id-stream`, appends its own stream-mode attempt pair
   parented by a second distinct gateway ingress handle with an end outcome `.completed` in
   stream mode and a success observation (`11/7/18`, `sseEvents == 3`, `responseBytes == 602`),
   and raises the hook counts to two for each event type.

**Why.** Both streaming deadline shapes end the gateway ingress once with deadline in stream mode
and a matching attempt pair, preserve the streaming prefix and no-terminal-chunk rule, and release
the permit for a sibling exchange.

**Scenarios and group.** `stream-record-deadline`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-deadline`

### GC20 — Concurrent streaming exchanges keep handles, parents and observations isolated and a post-deposit pending-expiry reap ends the ingress once with cancelled/stream

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub's `stream-sibling` branch and the two-connection loopback peer
`tests/gateway/stream-peer.bun.js`, driving one recorded chat streaming connection and one
recorded reasoner streaming connection whose downstream connection is reset before its head.

**Boundary.** `GatewayConfig.lifecycleHooks` under concurrent streaming exchanges; the ordered
hook event log, handles, parents and observations; the terminal observer records; the peer-captured
downstream response for the chat connection; the credential lookup counter and the stub's recorded
request wire.

**Given.** A fresh recording-hook route with `exchangeDeadlineMs := 5000`, `maxInFlight := 2`,
`handoffDeadlineMs := 150`, `maxPendingHandoffs := 4`, default observer recording to the check's
record list, `storeMode := "ok"` and stub scenario `stream-sibling`. The sync gate files
`sibling-a-request`, `sibling-a-head-release`, `sibling-b-release`, `sibling-b-first-chunk-sent`,
`peer-b-first-chunk`, `peer-a-reset` and `peer-b-capture` are removed before and after the row.
Requests are `requests/stream_true.json` (chat) and `requests/stream_true_reasoner.json`
(reasoner).

**When.** `gateway-check` spawns `bun <fixturesDir>/../stream-peer.bun.js sibling <port>
<fixturesDir> <syncDir>`, waits boundedly for `peer-b-first-chunk` and `peer-a-reset` and for the
reasoner pending-entry reap record, snapshots the record count, writes `sibling-b-release`, awaits
the peer exit, reads `peer-b-capture`, waits for the second record, and inspects the final hook log.

**Then.** The row establishes these relations:

1. Before `sibling-b-release` there is exactly one new record: the reasoner request with
   observation outcome `.cancelled`, delivery `.notRun`, `upstreamCompleted == false`, usage
   availability `.unknown`, and no chat record yet; credential lookups increase by `2` and stub
   requests by `2`, with upstream requests recording chat (`requests/stream_true.json`) first and
   reasoner (`requests/stream_true_reasoner.json`) second, both with `Accept: text/event-stream`.
1. The peer's captured chat response is complete: status `200`, chunked framing, terminal chunk,
   decoded bytes equal to `responses/stream_success.sse`, exactly one `X-Request-Id:
   synthetic-request-id-sibling`; the chat record has delivery `.delivered`,
   `upstreamCompleted == true`, observation outcome `.success`, usage availability `.complete`
   with input `.known 11`, output `.known 7`, total reported `.known 18`, and `sseEvents == 3`.
1. The final hook log has exactly two `ingressStart` (both surface `.gateway`), two
   `attemptStart`, two `attemptEnd` and two `ingressEnd`; all four start tokens are non-`none`
   and pairwise distinct; the two attempt-start parents are exactly the two gateway ingress start
   handles used once each; attempt-end handles biject with attempt-start handles and ingress-end
   handles biject with ingress-start handles with no end before its own start.
1. Binding by parent handle rather than array index: the chat pair's ingress end carries `{
   outcome := .completed, mode := some .stream }` and its attempt end carries the success
   observation with `11/7/18`, `sseEvents == 3` and `responseBytes == 602`; the reasoner pair's
   ingress end carries `{ outcome := .cancelled, mode := some .stream }` and its attempt end
   carries an observation outcome `.cancelled` with requested model `"deepseek-reasoner"`,
   deployment id `some "deepseek-reasoner-main"` and usage availability `.unknown`; per-pair
   ordering holds ingress start, attempt start, attempt end, ingress end and a settle leaves the
   counts at two each.

**Why.** Concurrent streaming exchanges keep each ingress and attempt handle bound to its own
request, never cross-correlate observations, and a pending handoff reaped before its producer runs
ends its gateway ingress exactly once with cancelled in stream mode.

**Scenarios and group.** `stream-record-concurrent`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-concurrent`

### GC21 — Late producer claim expiry ends the streaming gateway ingress once with cancelled/stream and returns the permit

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub's `stream-late-claim` branch, driving a raw loopback streaming request
whose deposit expiry passes on a jumping clock before the producer claims the handoff.

**Boundary.** `GatewayConfig.lifecycleHooks` ingress and attempt callbacks observed through the
recording event log, the configured clock, the loopback streaming response (committed head, empty
body), the terminal observer record, the credential lookup counter and the stub's recorded request
wire.

**Given.** A fresh recording-hook route with a jumping clock adding `1000000000` ns on each `now`
observation, `exchangeDeadlineMs := 600000`, `maxInFlight := 1`, `maxPendingHandoffs := 1`,
`handoffDeadlineMs := 100`, `storeMode := "ok"` and stub scenario `stream-late-claim` (writes a
`200` streaming head then waits without a chunk). The request fixture is `requests/stream_true.json`;
the subsequent request uses stub scenario `stream-success` and `responses/stream_success.sse`.

**When.** `gateway-check` sends one `requests/stream_true.json` request under a `4000` ms bounded
read, inspects the response, the single record and the hook log, freezes the jumping clock (`step
:= 0`), switches stub scenario to `stream-success`, sends a subsequent streaming request on the
same route and inspects its response, second record and final hook counts.

**Then.** The two requests establish these relations:

1. The first response has a committed status `200` head, `Transfer-Encoding` containing `chunked`,
   decoded bytes empty, no terminal chunk and an incomplete chunked stream; credential lookups
   `+1` and stub requests `+1`; the observer adds exactly one record with delivery `.notRun`,
   observation outcome `.cancelled`, `upstreamCompleted == false` and usage availability `.unknown`.
1. The first request's hook log holds exactly one each of `ingressStart`, `attemptStart`,
   `attemptEnd` and `ingressEnd` in order: gateway surface and non-`none` handle at the ingress
   start; a stream-mode attempt start with `parent == some` that exact gateway ingress handle;
   an attempt end at the exact attempt handle with observation outcome `.cancelled`; an ingress
   end at the exact gateway ingress handle with `{ outcome := .cancelled, mode := some .stream }`;
   ordering holds and a settle adds no event (no double end from the later refused producer claim).
1. The subsequent frozen-clock request returns a complete delivered response: chunked framing, a
   terminal chunk, decoded bytes equal to `responses/stream_success.sse` and one `X-Request-Id:
   synthetic-request-id-stream`; it adds one record with delivery `.delivered`, observation
   outcome `.success`, `upstreamCompleted == true`, usage complete `11/7/18` and `sseEvents == 3`,
   and a second completed/stream ingress pair with its own distinct gateway ingress handle and a
   distinct attempt parented by it whose observation is the success observation (`sseEvents == 3`,
   `responseBytes == 602`).
1. Final totals are two ingress starts, two ingress ends, two attempt starts, two attempt ends,
   two new records, credential lookups `+2` and stub requests `+2`.

**Why.** A late claim whose pending handoff expired ends the gateway ingress exactly once with
cancelled in stream mode, and freezing the clock returns the permit and fresh handle correlation
for the next streaming exchange.

**Scenarios and group.** `stream-record-late-claim`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-late-claim`

### GC22 — Shutdown reaps a pending and a claimed streaming entry once with cancelled/stream and closedEarly/stream, matching handles and single records

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub's `stream-sibling` branch and the two-connection loopback peer
`tests/gateway/stream-peer.bun.js`, calling the running route's public runner shutdown while one
streaming handoff entry is claimed and one is pending.

**Boundary.** `GatewayConfig.lifecycleHooks` ingress and attempt callbacks observed through the
recording event log, `Exchange.Runner.shutdown` on the running `GatewayServer.runner`, the
loopback peer process exit, the terminal observer records, and the stub's recorded request wire.

**Given.** A fresh recording-hook route with `exchangeDeadlineMs := 5000`, `maxInFlight := 2`,
`handoffDeadlineMs := 10000` (large enough that the independent reaper does not reap the pending
entry before shutdown), `maxPendingHandoffs := 4`, `storeMode := "ok"` and stub scenario
`stream-sibling`; the seven sync gate/capture files are removed before and after the row. The peer
opens the chat streaming connection and parks it after its first chunk (claimed entry) and opens
the reasoner streaming connection, resets it and releases its upstream head so its handler
deposits a pending entry and fails its downstream head write (pending entry).

**When.** `gateway-check` keeps the started server object, spawns the peer, waits boundedly for
`peer-b-first-chunk`, `peer-a-reset` and `sibling-a-head-release`, settles `400` ms so the
reasoner entry is deposited, calls `server.runner.shutdown` directly, releases
`sibling-b-release`, awaits the peer exit, stops the server with `server.stop`, and inspects the
two records and the hook log.

**Then.** The row establishes these relations:

1. Shutdown produces exactly two new records, each once: the chat/claimed entry with delivery
   `.closedEarly`, observation outcome `.cancelled`, `upstreamCompleted == false`, usage
   availability `.unknown` with input `.missing`, output `.missing` and total reported `.missing`,
   `sseEvents == 1` and `responseBytes == 301` (the first half of `responses/stream_success.sse` —
   the SSE comment, the complete first chunk event with no usage object and a partial second
   event — received before shutdown cancels the parked exchange); the reasoner/pending entry with
   delivery `.notRun`, observation outcome `.cancelled`, `upstreamCompleted == false` and usage
   availability `.unknown`; a settle leaves the record count at two.
1. The final hook log has exactly two `ingressStart` (both surface `.gateway`), two
   `attemptStart`, two `attemptEnd` and two `ingressEnd`; all four start tokens are non-`none`
   and pairwise distinct; the two attempt-start parents are exactly the two gateway ingress start
   handles used once each; attempt-end handles biject with attempt-start handles and ingress-end
   handles biject with ingress-start handles with no end before its own start.
1. Binding by parent handle: the chat pair's attempt start binds deployment id `some
   "deepseek-chat-main"`, its attempt end observation has requested model `"deepseek-chat"` and
   outcome `.cancelled`, its ingress end carries `{ outcome := .closedEarly, mode := some
   .stream }` and its record has delivery `.closedEarly`; the reasoner pair's attempt start binds
   deployment id `some "deepseek-reasoner-main"`, its attempt end observation has requested model
   `"deepseek-reasoner"` and outcome `.cancelled`, its ingress end carries `{ outcome :=
   .cancelled, mode := some .stream }` and its record has delivery `.notRun`; a settle leaves the
   counts at two each.
1. Credential lookups increase by `2` and stub requests by `2`; a marker detector control fires
   on each synthetic exception marker literal while the rendered hook records contain none of the
   four exception markers.

**Why.** Shutdown reaps a claimed and a pending streaming handoff entry exactly once each with
the mapped closed outcomes in stream mode, bijects every handle to its own exchange and emits one
payload-free terminal record per exchange.

**Scenarios and group.** `stream-record-shutdown`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-shutdown`

### GC23 — A disabled observer with recording hooks still fires one ingress/attempt pair, and explicit no-op hooks match the default streaming behavior

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, sending raw loopback streaming requests to three pairs of
recording/observer configurations: an observer-disabled recording-hook route, an explicit
`Llm.Instrumentation.Hooks.noop` route with an enabled observer, and a default-config route
against an explicit-noop route.

**Boundary.** `GatewayConfig.lifecycleHooks` (recording, explicit `Hooks.noop` and defaulted) and
`GatewayConfig.onExchange`; the loopback streaming response status, headers, decoded bytes and
terminal chunk; the observer record lists; the hook event log; the credential lookup counter and
the stub's recorded request wire.

**Given.** Three rows, each with the same synthetic config, `storeMode := "ok"`, stub scenario
`stream-success`, request `requests/stream_true.json` and response `responses/stream_success.sse`:
row 1 a recording-hook route whose observer is `some (fun _ => pure ())`; row 2 an explicit-noop
lifecycle-hooks route recording to a fresh observer list; row 3 a default-config route built
without a `lifecycleHooks` argument and an explicit-noop route, both with default observer
recorders.

**When.** `gateway-check` sends the streaming request once to each route in rows 1 and 2 and once
to each route in row 3, and compares responses, records and the hook log.

**Then.** The rows establish these relations:

1. Row 1 returns status `200`, chunked framing, a terminal chunk, decoded bytes equal to
   `responses/stream_success.sse` and one `X-Request-Id: synthetic-request-id-stream`, while the
   shared observer record list is unchanged (delta `0`); its hook log holds exactly four events in
   order `ingressStart`, `attemptStart`, `attemptEnd`, `ingressEnd` with a gateway surface and
   non-`none` ingress handle, a stream-mode attempt start parented by that exact handle, an
   attempt handle whose token differs from the ingress token, an attempt end at the exact attempt
   handle with the delivered success observation (`11/7/18`, `sseEvents == 3`, `responseBytes ==
   602`), and an ingress end at the exact gateway ingress handle with `{ outcome := .completed,
   mode := some .stream }`; a settle adds no event.
1. Row 2's response has the same status, parsed header list, decoded bytes and terminal chunk as
   row 1; its observer adds exactly one record with observation outcome `.success`,
   `upstreamCompleted == true`, delivery `.delivered`, usage complete `11/7/18`, `sseEvents == 3`
   and `responseBytes == 602`; credential lookups `+1`, stub requests `+1`, and one captured
   upstream `POST /chat/completions` with `Accept: text/event-stream`.
1. Row 3's default-config and explicit-noop responses both have status `200`, identical parsed
   header lists, byte-identical decoded bytes equal to `responses/stream_success.sse` and equal
   terminal chunk presence; each route adds one delivered record with observation outcome
   `.success`, `upstreamCompleted == true`, delivery `.delivered`, usage complete `11/7/18` and
   `sseEvents == 3`; across the two routes credential lookups increase by `2` and stub requests
   by `2`.

**Why.** Disabling the streaming observer never disables lifecycle hooks, and the defaulted
lifecycle hook configuration behaves identically to explicit no-op hooks at the streaming route
boundary.

**Scenarios and group.** `stream-record-noop-parity`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-noop-parity`

### GC24 — Throwing streaming hooks are contained and end pairing holds for delivered and early-close exchanges

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, comparing streaming routes with throwing `Llm.Instrumentation.Hooks`,
starts that return tokens with throwing ends, and an explicit no-op control route.

**Boundary.** `GatewayConfig.lifecycleHooks` callbacks that record then throw distinct synthetic
exception markers; the loopback streaming response status, headers, decoded bytes, terminal chunk
and framing; the observer records; the recorded callback pairing; the bounded permits.

**Given.** A no-op control route; a T1 route whose four callbacks each record then throw
`SECRET_GATEWAY_INGRESS_START_EXCEPTION`, `SECRET_GATEWAY_INGRESS_END_EXCEPTION`,
`SECRET_GATEWAY_ATTEMPT_START_EXCEPTION` and `SECRET_GATEWAY_ATTEMPT_END_EXCEPTION`; and a T2
route whose ingress/attempt starts allocate distinct non-`none` tokens and whose ingress/attempt
ends record then throw the corresponding end marker. All routes use `maxInFlight := 1`,
`exchangeDeadlineMs := 5000`, `storeMode := "ok"`, request `requests/stream_true.json`, response
fixtures `responses/stream_success.sse` and `responses/stream_hold.sse`, and stub scenarios
`stream-success` and `stream-hold`.

**When.** `gateway-check` first invokes each throwing callback directly under a catching wrapper,
then on the no-op control route sends one delivered and one early-close streaming request, on the
T1 route sends one delivered and one early-close streaming request, and on the T2 route sends one
delivered, one early-close and one sibling delivered streaming request.

**Then.** The routes establish these relations:

1. Each raw throwing callback raises its distinct synthetic exception marker, found by the same
   detector in its explicit control string; the T2 start callbacks return non-`none` handles.
1. On T1 each delivered response matches the no-op control response in status `200`, parsed header
   list, byte-identical decoded bytes equal to `responses/stream_success.sse` and terminal chunk,
   is not an error envelope, adds `+1` credential lookup and `+1` stub request, and records
   exactly four events in order: ingress start surface `.gateway`; a stream-mode attempt start
   whose `parent == some IngressHandle.none` (the contained throwing ingress start supplies the
   default handle) with provider/operation/usageRole/deploymentId bound as in GC16; an attempt end
   handle `AttemptHandle.none` carrying the success observation (`11/7/18`, `sseEvents == 3`,
   `responseBytes == 602`); and an ingress end handle `IngressHandle.none` with `{ outcome :=
   .completed, mode := some .stream }`; one delivered record.
1. On T1 the early-close row returns head present, status `200`, chunked framing, decoded bytes
   equal to `responses/stream_hold.sse` and no terminal chunk, adds `+1` credential lookup and
   `+1` stub request, and appends exactly four events in order with an attempt start parented by
   `some IngressHandle.none`, an attempt end handle `AttemptHandle.none` whose observation outcome
   is `.cancelled` with usage partial `5/4/9` and `sseEvents == 1`, and an ingress end handle
   `IngressHandle.none` with `{ outcome := .closedEarly, mode := some .stream }`; one closedEarly
   record.
1. On T2 the delivered and early-close responses match the no-op control (delivered: full
   fixture, headers equal, terminal chunk; early-close: status and hold fixture, no terminal
   chunk); each exchange records four events in order with non-`none` distinct start handles, the
   attempt end receiving the exact attempt start handle (equality and token), and the ingress end
   receiving the exact ingress start handle (token equality and present, never `.none`) with
   `{ outcome := .completed, mode := some .stream }` for delivered and `{ outcome :=
   .closedEarly, mode := some .stream }` for early-close; one delivered and one closedEarly
   record.
1. A subsequent sibling delivered request on the T2 route succeeds with status `200`, chunked
   framing, a terminal chunk, decoded bytes equal to `responses/stream_success.sse` and one
   `X-Request-Id: synthetic-request-id-stream`, appends the third completed/stream pair with a
   success observation, and raises the counts to three for each event type.
1. No rendered hook record, streaming response body or response header on the T1 or T2 rows
   contains any of the four exception markers, under the detector that finds each marker in its
   explicit control string.

**Why.** A throwing streaming lifecycle hook never changes a streaming response, framing, permit
or end pairing, and the framework substitutes the default no-op handle for a failing start.

**Scenarios and group.** `stream-record-containment`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-containment`

### GC25 — Recorded streaming facts, handles, observations and end facts carry no request, response, URL, credential or exception markers

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, sending one delivered streaming request and one early-close
streaming request to a recording-hook route.

**Boundary.** Every string rendered from the recorded `IngressFacts`, `AttemptFacts`,
`IngressHandle`, `AttemptHandle`, `IngressEndFacts` and `Observation` delivered to the recording
callbacks plus the recorded events; the loopback streaming responses; the observer records; the
credential lookup counter and the stub's recorded request wire.

**Given.** A fresh recording-hook route with `storeMode := "ok"`; request fixture
`requests/stream_true.json` (`stream marker`, `messages`); response fixtures
`responses/stream_success.sse` (`chatcmpl-syn-stream-1`, `Synthetic `, `stream answer.`, `[DONE]`,
`choices`, `synthetic stream comment`) and `responses/stream_hold.sse` (`chatcmpl-syn-hold-1`,
`held `); bearer `synthetic-gateway-caller-bearer` and provider secret
`sk-synthetic-gateway-provider-key`; stub scenarios `stream-success` and `stream-hold`.

**When.** `gateway-check` sends one delivered streaming request under stub scenario `stream-success`,
then one early-close streaming request under stub scenario `stream-hold` (incremental read until
`responses/stream_hold.sse`, close on reach under a bounded `4000` ms cap), and renders the
`reprStr` of every recorded event, fact, handle, end fact and observation into a list of strings.

**Then.** The scenario establishes these relations:

1. The hook log contains a complete delivered pair (`ingressStart`, `attemptStart`, `attemptEnd`,
   `ingressEnd` with `{ outcome := .completed, mode := some .stream }`) and a complete early-close
   pair (`ingressStart`, `attemptStart`, `attemptEnd`, `ingressEnd` with `{ outcome :=
   .closedEarly, mode := some .stream }`), with two ingress starts, two ingress ends, two attempt
   starts and two attempt ends, and two new records: the delivered record with observation outcome
   `.success`, `upstreamCompleted == true`, delivery `.delivered`, usage complete `11/7/18` and
   `sseEvents == 3`; and the early-close record with observation outcome `.cancelled`,
   `upstreamCompleted == false`, delivery `.closedEarly`, usage partial `5/4/9` and `sseEvents ==
   1`; credential lookups `+2` and stub requests `+2`.
1. The delivered response is complete with status `200`, chunked framing, a terminal chunk, decoded
   bytes equal to `responses/stream_success.sse` and one `X-Request-Id: synthetic-request-id-stream`;
   the early-close response has head present, status `200`, chunked framing, decoded bytes equal
   to `responses/stream_hold.sse` and no terminal chunk.
1. The same substring detector finds none of the following markers in any recorded/rendered
   string: request markers `stream marker` and `messages`; response markers
   `chatcmpl-syn-stream-1`, `Synthetic `, `stream answer.`, `[DONE]`, `choices`, `synthetic stream
   comment`, `chatcmpl-syn-hold-1` and `held `; URL/origin/path tokens `https://`, `127.0.0.1`,
   `/chat/completions` and `/deepseek/v1/chat/completions`; header/credential tokens
   `Authorization`, `Bearer `, `synthetic-gateway-caller-bearer` and
   `sk-synthetic-gateway-provider-key`; and the four exception markers
   `SECRET_GATEWAY_INGRESS_START_EXCEPTION`, `SECRET_GATEWAY_INGRESS_END_EXCEPTION`,
   `SECRET_GATEWAY_ATTEMPT_START_EXCEPTION` and `SECRET_GATEWAY_ATTEMPT_END_EXCEPTION`.
1. The same detector finds every marker in an explicit control string: the read text of
   `requests/stream_true.json`, `responses/stream_success.sse` and `responses/stream_hold.sse` for
   the request and response markers, `https://127.0.0.1:<stubPort>` for the URL and loopback
   host, literal path strings for `/chat/completions` and `/deepseek/v1/chat/completions`,
   `Authorization: Bearer synthetic-gateway-caller-bearer` for the header and caller-bearer
   tokens, the provider secret for itself, and each exception marker literal.
1. The same detector finds benign present configured values in the recorded/rendered strings:
   `deepseek-chat-main`, the configured provider wire value `deepseek`
   (`ProviderId.value .deepSeek`), `chatCompletions`, `stream`, `owner`, `gateway`, `completed`,
   `closedEarly`, `cancelled`, `success` and `deepseek-chat`.

**Why.** Streaming lifecycle facts and observations stay payload-free across both delivered and
early-close post-deposit ingress ends: no request or response content, URL, header, credential or
exception text enters a recorded hook boundary.

**Scenarios and group.** `stream-record-payload-free`; group `stream-hooks`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh stream-record-payload-free`
