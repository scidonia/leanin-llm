# Loopback DeepSeek gateway bounded shutdown and shutdown observations

The `packages/gateway-leanin` package exposes the public `LlmGatewayLeanin` route over a
loopback HTTP/1.1 server on `127.0.0.1` with the exact request target
`POST /deepseek/v1/chat/completions`. `tests/gateway/run.sh` builds the gateway library and its
`gateway-check` executable through Lake, generates runtime TLS certificates in a temporary
directory outside the repository, starts the scripted loopback HTTPS upstream stub
`tests/gateway/upstream-stub.bun.js` on `127.0.0.1:0`, and drives raw loopback HTTP/1.1
clients and the loopback streaming peer helper `tests/gateway/stream-peer.bun.js` from
`gateway-check`. The stub records each received request's method, path, headers, body size,
body bytes, `peer_closed` and `stub_ended` fields in a temporary sync directory and selects
per-request behavior from per-request gate files there and the `stream-shutdown-phases` role
file; no request leaves loopback, no real provider or model is called, and TLS certificates and
stub state live outside the repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh bounded-shutdown
nix develop "path:$PWD" -c bash tests/gateway/run.sh bounded-shutdown-report
nix develop "path:$PWD" -c bash tests/gateway/run.sh bounded-shutdown-incomplete
nix develop "path:$PWD" -c bash tests/gateway/run.sh shutdown-data-capacity
nix develop "path:$PWD" -c bash tests/gateway/run.sh runtime
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GL4 — Bounded shutdown settles every admitted exchange once, releases every permit, closes every upstream peer and is a no-op on repeat while the pre-deposit awaiting-head exchange is held

**Actor.** The `gateway-check` program driving raw loopback HTTP/1.1 finite and streaming
clients and the loopback peer helper against a running `Route.start` server, the scripted
loopback HTTPS upstream stub recording every request with `peer_closed` and `stub_ended`, and
the route-local `onExchange` observer list.

**Boundary.** Loopback request/response bytes and connection close; the stub's recorded request
fields (`peer_closed`, `stub_ended`) and captured request bodies; the observer terminal
`GatewayExchangeRecord` list; `GatewayServer.stop` return value; and the read-only
`Exchange.Runner.inFlightCount`, using only APIs present at the base revision.

**Given.** The route is configured with `maxInFlight := 4`, `exchangeDeadlineMs := 30000`,
`handoffDeadlineMs := 5000`, `maxPendingHandoffs := 4`, no `shutdownDeadlineMs` argument,
`carriers := 2`, synthetic deployments binding `deepseek-chat` and `deepseek-reasoner` to the
stub origin, static bearer `synthetic-gateway-caller-bearer`, a counting credential store
returning the synthetic provider key, and a route-local observer recording each terminal
record. Stub scenario `stream-shutdown-phases` reads the `shutdown-role` sync file and holds
four admitted exchanges in distinct phases, opened serially after each prior stub request is
recorded and the phase ready signal exists:
1. **finite in-flight** — `requests/success_chat.json` dispatched as a finite exchange, with
   the stub recording `shutdown-finite-request` and withholding its response head until
   upstream close or `shutdown-release-finite`;
2. **streaming pre-deposit awaiting headers** — `requests/stream_true_reasoner.json` opened as
   a streaming exchange, with the stub recording `shutdown-await-request` and withholding its
   response head until upstream close or `shutdown-release-await`;
3. **streaming pending handoff** — `requests/stream_true.json` opened by peer mode
   `shutdown-pending`, which signals `shutdown-pending-sent`, waits for
   `shutdown-pending-reset`, resets the downstream connection with RST and signals
   `shutdown-pending-reset-done`; the stub then records `shutdown-pending-request`, waits for
   `shutdown-pending-head-release`, writes only its streaming head and signals
   `shutdown-pending-head-sent`, leaving the deposited entry pending because the downstream
   head write cannot be claimed;
4. **streaming claimed stalled after a chunk** — `requests/stream_true.json` opened by the raw
   incremental loopback client, with the stub writing its streaming head and first SSE chunk,
   signalling `shutdown-claimed-first-chunk-sent`, and then holding the upstream body open;
   the downstream client reads through that first chunk and signals
   `shutdown-phase4-first-chunk`.

**When.** After all four phase ready signals are observed and `runner.inFlightCount` is `4`,
`gateway-check` calls `server.stop` once on a dedicated task bounded by a `8000` ms watchdog
(the watchdog turns a setup hang into a failure only and is not a `Then`), then waits bounded
for observer records and stub close fields to settle, reads `runner.inFlightCount`, calls
`Exchange.Runner.shutdown server.runner` a second time, and re-reads the observer record count
and `inFlightCount`.

**Then.** The shutdown establishes these relations:

1. `server.stop` returns `.ok ()` within the bounded observation (no unbounded wait), and
   `runner.inFlightCount` is `0` after shutdown: every admitted exchange released exactly one
   permit and none leaked.
1. After a bounded settle wait and a `150` ms settle, the observer list has exactly `4`
   terminal records, one for each admitted exchange with distinct exchange ids: the finite
   record has delivery `.responseUnconfirmed` and model `deepseek-chat`; the pre-deposit record
   has delivery `.preCommitError` and model `deepseek-reasoner`; the pending-handoff record has
   delivery `.notRun` and model `deepseek-chat`; the claimed record has delivery `.closedEarly`
   and model `deepseek-chat`; every record has observation outcome `.cancelled` and
   `upstreamCompleted == false`.
1. Each of the four recorded upstream requests has `peer_closed == "true"` or
   `stub_ended == "true"` after shutdown (no held request remains with both false); the stub
   request count increased by exactly `4`, and the four captured requests match the finite
   chat fixture and the streaming reasoner/chat fixtures with `Accept: text/event-stream` for
   the streaming requests.
1. The second `Exchange.Runner.shutdown` call completes without error, adds no observer record
   (record count remains `4` after a `150` ms settle), releases no additional permit
   (`inFlightCount` remains `0`), and adds no upstream request.

**Why.** Shutdown stops admission and settles every admitted exchange — finite, awaiting-head
streaming, deposited pending handoff and claimed stalled streaming — exactly once with the
stage-derived first-wins delivery outcome, releases each permit, closes every upstream peer,
emits one payload-free terminal record per exchange and becomes a no-op on repeat.

**Reachability.** `red` at base `f1d32f78f128bcb936f4a46b807b73cdb886f3dc`.

**Base observation.** An isolated copy was materialized from `f1d32f78f128bcb936f4a46b807b73cdb886f3dc`
with `git archive` into a temporary directory outside the repository; only the
base-compatible scenario bytes (`bounded-shutdown` in `GatewayCheck.lean`, stub scenario
`stream-shutdown-phases`, peer mode `shutdown-pending`, and the `run.sh` selector/group
wiring for `bounded-shutdown`) were copied over that base, leaving its production library
unmodified. Running
`flock /tmp/maren-heavy-build.lock bash -c 'cd <base copy> && nix develop "path:$PWD" -c bash tests/gateway/run.sh bounded-shutdown'`
exited `1` with the scenario's own assertion failures:

```text
scenario=bounded-shutdown
failure=bounded-shutdown.in_flight_after_stop: expected 0 got 2
failure=bounded-shutdown.records_settled
failure=bounded-shutdown.record_count: expected 4 got 2
failure=bounded-shutdown.record_shape
failure=bounded-shutdown.records_after_second_shutdown: expected 4 got 2
failure=bounded-shutdown.in_flight_after_second_shutdown: expected 0 got 2
failed_assertions=6
check_passed=false
```

At that base `server.stop` returned without an unbounded hang (the `8000` ms watchdog did not
fire and the `.ok ()` return assertion passed); base `Runner.shutdown` reaped only the two
handoff entries (pending and claimed, yielding `2` records) while the finite in-flight and
pre-deposit awaiting-head exchanges had no terminal record and their two permits remained
reserved (`inFlightCount` `2`). The failure is therefore an assertion-level red at the
scenario's own record and permit assertions, not a boundary-hang and not a setup failure.

**Scenarios and group.** `bounded-shutdown`; group `runtime`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh bounded-shutdown`

### GL4b — Bounded shutdown configuration, explicit complete and incomplete reports, bounded incomplete diagnostics and read-only shutdown/admission observations

**Actor.** The `gateway-check` program calling the public package API: `GatewayConfig.create`
with the new `shutdownDeadlineMs` parameter, `Route.start`/`GatewayServer.stop`,
`Exchange.Runner.shutdown`, `Exchange.ShutdownReport`, and the public read-only observation
accessors (`Runner`/`GatewayServer` `lastShutdownReport`, `shutdownIncomplete`,
`shutdownIncompleteCount`, `shutdownRemainingIds`, `Runner.admissionActive`), plus the raw
loopback HTTP/1.1 client and the scripted loopback HTTPS upstream stub for the complete route
row.

**Boundary.** The public `GatewayConfig.shutdownDeadlineMs` value and its zero refusal, the
`Exchange.ShutdownReport` value and its `complete`/`remaining`/`remainingCount`/`diagnostic`
observations, the read-only runner/server accessors, and `GatewayServer.stop`'s
`Except IO.Error Unit` return (`.ok ()` for a complete external stop; `.error (.userError
message)` for an incomplete bounded drain), plus loopback/stub/observer outcomes for the
complete route row.

**Given.** (Config rows) `GatewayConfig.create` with all defaults and with
`shutdownDeadlineMs := 0`. (Complete row) a route configured with `shutdownDeadlineMs := 300`,
`maxInFlight := 2`, `exchangeDeadlineMs := 30000`, `handoffDeadlineMs := 5000`,
`maxPendingHandoffs := 4`, an exchange observer recording terminal records, and one admitted
held streaming exchange opened with `requests/stream_true.json` under stub scenario
`stream-shutdown-phases` role `claimed` (streaming head and first SSE chunk delivered,
upstream then held). (Incomplete rows) a standalone `Exchange.Runner.new` and a
`Route.start` route, each configured with `shutdownDeadlineMs := 50` and an exchange observer,
with one public handle-less admission created by `Exchange.Runner.admitFinite` on the
standalone runner and `Exchange.Runner.admitStreaming` on the route's runner; no handle is
registered so the admission has no settleable handle at the deadline.

**When.** `gateway-check` checks the default config's `shutdownDeadlineMs == 5000` and
unchanged default config fields, checks `GatewayConfig.create ... (shutdownDeadlineMs := 0)`
is refused with `.invalidRequest (some "shutdownDeadlineMs")` and makes no credential lookup
or upstream request, then in the complete row waits for the held streaming exchange to reach
one admitted exchange with its first chunk observed, calls `GatewayServer.stop` once bounded,
reads the returned result and all runner/server report and observation accessors, waits for
the terminal record, calls `Exchange.Runner.shutdown` a second time, and re-reads the report,
record count and `inFlightCount`. In the incomplete row it calls `Exchange.Runner.shutdown`
on the standalone runner and `GatewayServer.stop` on the route, each bounded by a watchdog,
reads every report/accessor/record/permit observation, and after all observations drains the
handle-less admission through the public runner settlement path and completes shutdown so the
carrier threads stop and the check process exits.

**Then.** The config, complete and incomplete rows establish these relations:

1. Default `GatewayConfig.create` accepts and exposes `shutdownDeadlineMs == 5000` with
   unchanged defaults (`maxInFlight == 4`, `exchangeDeadlineMs == 30000`,
   `readDeadlineMs == 30000`, `handoffDeadlineMs == 5000`, `maxPendingHandoffs == 4`,
   `maxResponseBytes == 1048576`); `shutdownDeadlineMs := 0` is refused with the closed
   `.invalidRequest (some "shutdownDeadlineMs")` refusal before any route start, and the
   config construction adds no credential lookup and no upstream request.
1. Complete row: `GatewayServer.stop` returns `.ok ()` within the bounded observation;
   `GatewayServer.lastShutdownReport` is `some report` with `report.complete == true`,
   `report.remaining == []`, `report.remainingCount == 0` and
   `Exchange.ShutdownReport.diagnostic report == "gateway shutdown complete"`;
   `Runner` and `GatewayServer` `shutdownIncomplete` are `false`, `shutdownIncompleteCount`
   is `0` and `shutdownRemainingIds` is `[]`; the admitted streaming exchange emits exactly
   one terminal record after settle with observation outcome `.cancelled`,
   `upstreamCompleted == false` and delivery `.closedEarly`; `runner.inFlightCount` is `0`;
   a second `Exchange.Runner.shutdown` returns the same complete report (same `complete` and
   `remaining`) and adds no record and no permit release (`record_count` remains `1`,
   `inFlightCount` remains `0`).
1. Incomplete standalone-runner row: `Exchange.Runner.shutdown` returns within the `2000` ms
   observation bound a report with `complete == false`, `remaining == [admittedExchangeId]`
   and `remainingCount == 1`; `Exchange.ShutdownReport.diagnostic report` names incomplete
   gateway shutdown, the remaining count `1` and the admitted exchange id in a non-empty
   string bounded below `512` characters; `Runner.lastShutdownReport` is a report with the
   same `complete` and `remaining`; `Runner.shutdownIncomplete == true`,
   `shutdownIncompleteCount == 1`, `shutdownRemainingIds == [admittedExchangeId]`,
   `admissionActive admittedExchangeId == true`, `inFlightCount == 1`, and no terminal record
   is fabricated (observer record count `0`).
1. Incomplete route row: `GatewayServer.stop` returns within the `3000` ms observation bound
   `.error (.userError message)` whose message names incomplete gateway shutdown, the
   remaining count `1` and the admitted exchange id; `GatewayServer.lastShutdownReport` is a
   report with `complete == false`, `remaining == [admittedExchangeId]` and
   `remainingCount == 1`; `GatewayServer.shutdownIncomplete == true`,
   `shutdownIncompleteCount == 1`, `shutdownRemainingIds == [admittedExchangeId]`,
   `admissionActive admittedExchangeId == true`, `inFlightCount == 1`, and observer record
   count `0` (no fabricated record or premature permit release).

**Why.** Shutdown configuration is validated up front with a nonzero wall-clock deadline, a
complete bounded shutdown exposes a complete report and clean observation accessors while
remaining a no-op on repeat, and an admission without a settleable handle makes shutdown
return within its configured bound with an explicit incomplete report/diagnostic and matching
read-only observations without fabricating a terminal record or releasing a live permit.

**Reachability.** `new surface` at base `f1d32f78f128bcb936f4a46b807b73cdb886f3dc`,
restricted to the genuinely new bounded-shutdown configuration/report/observation boundary.

**Absence evidence.** Running

```bash
git grep -n -E 'shutdownDeadlineMs|ShutdownReport|shutdownRemainingIds|shutdownIncomplete|lastShutdownReport|admissionActive' \
  f1d32f78f128bcb936f4a46b807b73cdb886f3dc -- packages/gateway-leanin
```

at the base revision exited `1` with no output: none of `shutdownDeadlineMs`,
`ShutdownReport`, `shutdownRemainingIds`, `shutdownIncomplete`, `lastShutdownReport` or
`admissionActive` exists at the base under any name. Source inspection of the base revision
confirms `Exchange.Runner.shutdown : IO Unit`, no shutdown deadline field in `GatewayConfig`,
and `GatewayServer.stop` awaiting `IO.wait server.serverTask` without a deadline before
calling `Runner.shutdown`.

**Detector-validity control.** On the same search detector and repository path, running

```bash
git grep -n -E 'def shutdown|def stop |exchangeDeadlineMs|inFlightCount|structure GatewayServer' \
  f1d32f78f128bcb936f4a46b807b73cdb886f3dc -- packages/gateway-leanin
```

exited `0` and matched existing declarations at the base: `exchangeDeadlineMs` and its zero
validation in `Config.lean`, `Exchange.Runner.inFlightCount` and `Exchange.Runner.shutdown`
in `Exchange.lean`, `structure GatewayServer` and `Route.GatewayServer.stop` in `Route.lean`,
and existing check uses of `exchangeDeadlineMs` and `inFlightCount` in `GatewayCheck.lean`.
The detector therefore finds existing declarations on the same paths.

**Equivalent-exposure check.** The base already exposes `Exchange.Runner.shutdown : IO Unit`,
`GatewayServer.stop : IO (Except IO.Error Unit)` and the per-exchange `exchangeDeadlineMs`,
so "shutdown exists" and "an exchange deadline exists" are not claimed new (the existing
shutdown behavior is covered by GL4's red). No equivalent exposure exists at base for a
shutdown wall-clock deadline configuration/validation, a shutdown report with remaining ids
and diagnostic, incomplete-shutdown observation accessors, or `admissionActive`; the new
surface claim rests only on those absent surfaces. No pre-fix red run or reconstructed cut was
made for this new surface.

**Scenarios and group.** `bounded-shutdown-report`, `bounded-shutdown-incomplete`; group
`runtime`.

**Commands.**
`nix develop "path:$PWD" -c bash tests/gateway/run.sh bounded-shutdown-report` and
`nix develop "path:$PWD" -c bash tests/gateway/run.sh bounded-shutdown-incomplete`

### GL4c — Bounded shutdown cancels a backpressured queued-data exchange without draining while its sibling completes and both settle once

**Actor.** `gateway-check` and the loopback peer helper mode `shutdown-data-capacity` driving
two concurrent streaming exchanges against a running `Route.start` route, the scripted
loopback HTTPS upstream stub, the route-local `onExchange` observer, and the new read-only
shutdown report/observation accessors.

**Boundary.** Loopback response and close wire bytes captured by the peer helper, stub
`peer_closed`/`stub_ended` fields and recorded request bodies, observer terminal records,
`GatewayServer.stop` return value and report, the `GatewayServer`/`Runner` shutdown
observation accessors (`lastShutdownReport`, `shutdownIncomplete`, `shutdownIncompleteCount`,
`shutdownRemainingIds`), and `Runner.inFlightCount`.

**Given.** The route is configured with `shutdownDeadlineMs := 500`, `maxInFlight := 2`,
`exchangeDeadlineMs := 30000`, `maxResponseBytes := 65536 * 1024`, `handoffDeadlineMs := 5000`,
`maxPendingHandoffs := 4`, `streamLimits := { maxPendingEventBytes := 1024 * 1024,
maxResponseBytes := none }`, and an exchange observer recording terminal records. Stub
scenario `stream-cross-lane-capacity` and peer mode `shutdown-data-capacity` open connection
A with `requests/stream_true_reasoner.json`, reads only through its first decoded SSE chunk,
pauses downstream reads so queued body data stays unconsumed, and the stub's upstream burst
fills the socket to `reached=true` with a configured backlog; peer mode then signals A paused.
Sibling connection B with `requests/stream_true.json` is opened and released by the child's
gate, and completes with `responses/stream_success.sse` and
`X-Request-Id: synthetic-request-id-cl-b` while A remains paused and backpressured.

**When.** After A is paused with `reached=true` and B's first chunk is observed,
`gateway-check` releases B's response gate, waits bounded for B's terminal record with
delivery `.delivered` and for the peer's B completion signal while A remains backpressured
(`inFlightCount == 1`), then calls `server.stop` once bounded by a `3000` ms watchdog, reads
the returned result, report and observation accessors, waits for A's record, releases the
peer to reset A and exit, reads the captured A and B wire bytes, checks the stub close
fields, calls `Exchange.Runner.shutdown server.runner` a second time, and re-reads the record
count and `inFlightCount`.

**Then.** The shutdown establishes these relations:

1. `server.stop` returns `.ok ()` within the bounded observation;
   `GatewayServer.lastShutdownReport` is `some report` with `complete == true`,
   `remaining == []`, `remainingCount == 0` and diagnostic `"gateway shutdown complete"`;
   `shutdownIncomplete == false`, `shutdownIncompleteCount == 0` and
   `shutdownRemainingIds == []`; `runner.inFlightCount == 0`.
1. A settles exactly once with one terminal record: observation outcome `.cancelled`,
   delivery `.closedEarly`, `upstreamCompleted == false`, model `deepseek-reasoner`; its
   upstream stub request has `peer_closed == "true"` and `stub_ended == "false"`; A's captured
   downstream wire bytes contain the streaming head and non-empty decoded prefix with no
   terminal chunk and incomplete framing, showing the queued body data was not drained.
1. B completes and delivers with one terminal record: observation outcome `.success`,
   delivery `.delivered`, `upstreamCompleted == true`, model `deepseek-chat`; its captured
   response has status `200`, chunked framing, a terminal chunk and decoded bytes equal
   `responses/stream_success.sse` with exactly one `X-Request-Id:
   synthetic-request-id-cl-b`; its upstream stub request has `peer_closed == "false"` and
   `stub_ended == "true"`.
1. The final observer list has exactly `2` records with distinct exchange ids, one per
   admitted exchange, the stub received exactly `2` upstream requests (the A reasoner fixture
   and B chat fixture, both `Accept: text/event-stream`), and credential lookup count
   increased by exactly `2`; no record or permit is lost or duplicated.
1. A second `Exchange.Runner.shutdown` returns a complete report with empty remaining list,
   adds no observer record (record count remains `2` after a `150` ms settle) and releases no
   additional permit (`inFlightCount` remains `0`).

**Why.** A bounded shutdown while downstream data capacity is exhausted cancels the stalled
exchange without resuming or draining its queued body data, closes its upstream peer, lets
the completing sibling exchange settle normally, returns a complete report with zero
remaining exchanges and observation accessors that agree, and is a no-op on repeat.

**Reachability.** `new surface` at base `f1d32f78f128bcb936f4a46b807b73cdb886f3dc`, narrowly
for the configured bounded-shutdown report/deadline/observation boundary under exhausted data
capacity/queued body data.

**Absence evidence.** The same base absence command and detector-validity control as GL4b
apply to this base and the same `packages/gateway-leanin` path: the absence command for
`shutdownDeadlineMs|ShutdownReport|shutdownRemainingIds|shutdownIncomplete|lastShutdownReport|admissionActive`
exited `1` with no output, and the detector-validity control for
`def shutdown|def stop |exchangeDeadlineMs|inFlightCount|structure GatewayServer` exited `0`
with existing base declarations, showing the detector finds existing shutdown/stop/config/
observation declarations on the same path. Existing shutdown/close/queued-data behavior is
not claimed new; it is covered by GL4's red and the existing focused checks
(`cross-lane-capacity`, `cancel-queued-data`). No pre-fix red run or reconstructed cut was
made for this new surface.

**Scenarios and group.** `shutdown-data-capacity`; group `runtime`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh shutdown-data-capacity`
