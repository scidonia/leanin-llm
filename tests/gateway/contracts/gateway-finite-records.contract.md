# Loopback DeepSeek gateway finite exchange records

The `packages/gateway-leanin` package exposes the public `LlmGatewayLeanin` route over a
loopback HTTP/1.1 server on `127.0.0.1` with the exact request target
`POST /deepseek/v1/chat/completions`. `tests/gateway/run.sh` builds the gateway library and its
`gateway-check` executable through Lake, generates runtime TLS certificates in a temporary
directory outside the repository, starts the scripted loopback HTTPS upstream stub
`tests/gateway/upstream-stub.bun.js` on `127.0.0.1:0`, and drives raw loopback HTTP/1.1
requests from `gateway-check`. The stub records each received request's method, path, headers,
body size and body bytes in a temporary sync directory, and `gateway-check` records every
`Delivery.GatewayExchangeRecord` delivered to the route's `onExchange` observer into an
in-memory list while counting synthetic credential-store lookups. No request leaves loopback,
no real provider or model is called, and TLS certificates and stub state live outside the
repository.

Commands from the repository root inside the pinned dev shell:

```bash
nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-success
nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-provider-error
nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-timeout
nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-no-dispatch
nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-mixed
nix develop "path:$PWD" -c bash tests/gateway/run.sh finite
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

### GF1 — A dispatched finite success emits exactly one terminal record with one exchange id, one lifecycle observation, upstream completion true and unconfirmed delivery while its permit is released

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, the scripted loopback HTTPS
upstream stub, the synthetic credential-store lookup counter, and the route's `onExchange`
observer recorder, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback `POST /deepseek/v1/chat/completions` request/response bytes and parsed
status/headers/body, the stub's recorded request count, method, path, headers and body bytes,
the credential lookup counter, and the observer's recorded `GatewayExchangeRecord` list.

**Given.** The route is configured with synthetic deployments binding `deepseek-chat` and
`deepseek-reasoner` to the stub origin `https://127.0.0.1:<stubPort>`, static bearer
`synthetic-gateway-caller-bearer`, a counting credential store returning the synthetic provider
key `sk-synthetic-gateway-provider-key`, `maxInFlight := 1`, `exchangeDeadlineMs := 1500`, and
an exchange observer recording each terminal record. The request fixture is
`tests/gateway/fixtures/requests/success_chat.json` and the success response fixture is
`tests/gateway/fixtures/responses/success.json`. Stub scenario `success` returns
`responses/success.json` with the forbidden response headers.

**When.** `gateway-check` sends the `requests/success_chat.json` finite request under stub
scenario `success` and then sends the same valid request a second time on the same route.

**Then.** The two exchanges establish these relations:

1. The first request returns status `200` with response body bytes equal
   `responses/success.json`, exactly one `Content-Type: application/json`, exactly one
   `Content-Length` equal to the decimal body byte count, only the response header names
   `{content-type, content-length, connection, x-request-id}`, no forbidden header, and no
   caller bearer or provider secret in the response bytes under substring detectors that fire
   on their affirmative `Authorization: Bearer` control strings; credential lookup count
   increases by exactly `1` and stub request count increases by exactly `1`, and the captured
   upstream request is a single `POST /chat/completions` with host `127.0.0.1:<stubPort>`,
   `Authorization: Bearer sk-synthetic-gateway-provider-key` with one authorization header,
   `Accept: application/json`, exactly the five headers
   `Host`, `Authorization`, `Content-Type`, `Content-Length`, `Accept`, `Content-Length` equal
   to the decimal fixture byte size, no caller bearer in its authorization, and body bytes
   equal `requests/success_chat.json` byte-for-byte.
1. Exactly one record is added to the observer list (record count delta `1` after a bounded
   wait and a `120` ms settle): its observation outcome is `.success`,
   `upstreamCompleted == true`, and `delivery == .responseUnconfirmed`, and the record is the
   payload-free `GatewayExchangeRecord` with `exchangeId`, `observation`, `upstreamCompleted`
   and `delivery` only.
1. The second request on the same `maxInFlight := 1` route returns status `200` with body
   bytes equal `responses/success.json`, credential lookup count `+1` and stub request count
   `+1` relative to the second request's snapshot, and exactly one additional record with
   observation outcome `.success`, `upstreamCompleted == true` and
   `delivery == .responseUnconfirmed`.
1. The two records carry distinct `exchangeId` values (`first.exchangeId != second.exchangeId`),
   showing the first exchange released its permit and each dispatched attempt allocated one
   local exchange id.

**Why.** One dispatched finite success returns its existing `200` response unchanged and emits
exactly one payload-free terminal record carrying the single client lifecycle observation,
upstream completion true, unconfirmed downstream delivery, one exchange id and no duplicate
after settle, while returning the route's single permit for a later request.

**Reachability.** `red` at base `65f08435b933023ddd591932a81d4ce354d23d1e`.

**Base observation.** At the base revision `Delivery.DeliveryOutcome` has seven constructors
and no `responseUnconfirmed`; `Exchange.Runner.exchange` reserves a permit, runs
`Client.runFinite` in a spawned job, releases the permit in its `finally` and returns the
mapped result without allocating an exchange id and without calling `runner.observer`, so a
finite success returns its `200` response while the observer list gains zero records. The
`onExchange` observer boundary itself exists at base and delivers streaming records, so the
`finite-record-success.record_observed` / `.record_count_delta` assertions (observed delta `0`
against expected `1`) fail at the scenario's own assertion on that base-present boundary; the
base `200` response assertions pass. The new-constructor delivery assertion is omitted from
the base copy as compile scaffolding only.

**Scenarios and group.** `finite-record-success`; group `finite`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-success`

### GF2 — A dispatched finite provider error or transport failure emits exactly one terminal record with the matching observation, upstream completion false and unconfirmed delivery

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, the scripted loopback HTTPS
upstream stub, the synthetic credential-store lookup counter, and the route's `onExchange`
observer recorder, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback `POST /deepseek/v1/chat/completions` response status, headers, body
bytes and parsed provider-shaped error envelope, the stub's recorded request count, method,
path, headers and body bytes, the credential lookup counter, and the observer's recorded
`GatewayExchangeRecord` list; the synthetic `deepseek-closed` deployment.

**Given.** The route is configured as in GF1 with `maxInFlight := 1`,
`exchangeDeadlineMs := 1500`, and an exchange observer recording each terminal record, with
synthetic deployments including `deepseek-closed-main` for model `deepseek-closed`. The request
fixture is `requests/success_chat.json`. Stub scenario `status-400` returns the synthetic
provider error response at status `400`; stub scenario `provider-error` returns the same error
object at status `200`; stub scenario `success` is used for the `deepseek-closed` request.

**When.** `gateway-check` sends on the same route: the `requests/success_chat.json` request
under stub scenario `status-400`; the same request under stub scenario `provider-error`; and a
request body naming model `deepseek-closed` under stub scenario `success`.

**Then.** The three dispatched rows establish these relations:

1. The `status-400` row returns status `400` with a provider-shaped error envelope whose
   `error.code == "synthetic_provider_code"`, `error.type == "invalid_request_error"`,
   `error.param == null`, non-empty `error.message`, exactly one `Content-Type:
   application/json` and one `Content-Length` equal to the decimal body byte count, and no
   caller bearer or provider secret in the body; credential lookup count `+1`, stub request
   count `+1`, the captured upstream request is one `POST /chat/completions` with body bytes
   equal `requests/success_chat.json`, and exactly one record with observation outcome
   `.providerError (some 400) none`, `upstreamCompleted == false` and
   `delivery == .responseUnconfirmed`, with no extra record after the `120` ms settle.
1. The `provider-error` row returns status `502` with `error.code == "upstream_failed"`,
   `error.type == "server_error"`, `error.param == null`, non-empty `error.message`, exact
   finite framing and no leaked secret; credential lookup count `+1`, stub request count `+1`,
   the same upstream request relation, and exactly one record with observation outcome
   `.providerError none (some "synthetic_provider_code")`, `upstreamCompleted == false` and
   `delivery == .responseUnconfirmed`, with no extra record after settle.
1. The `deepseek-closed` row returns status `502` with `error.code == "upstream_failed"`,
   `error.type == "server_error"`, `error.param == null`, non-empty `error.message`, exact
   finite framing and no leaked secret; credential lookup count `+1`, stub request count
   unchanged (no upstream `POST`), and exactly one record with observation outcome
   `.transportFailure`, `upstreamCompleted == false` and
   `delivery == .responseUnconfirmed`, with no extra record after settle.

**Why.** Dispatched finite provider errors and a dispatched transport failure return their
existing sanitised error envelopes unchanged and emit exactly one payload-free terminal record
each, matching the client lifecycle observation and marking `upstreamCompleted == false` while
reporting unconfirmed delivery and emitting no duplicate.

**Reachability.** `red` at base `65f08435b933023ddd591932a81d4ce354d23d1e`.

**Base observation.** At the base revision `Exchange.Runner.exchange` never calls
`runner.observer`, so the three finite rows return their existing sanitised envelopes and make
the same provider-call counts while the observer list gains zero records. The first
`finite-record-provider-error.status-400.record_observed` / `.record_count_delta` assertion
(observed delta `0` against expected `1`) therefore fails at the scenario's own assertion on
the base-present observer-record boundary; the base sanitised envelopes and the transport
row's no-request behavior pass. The new-constructor delivery assertion is omitted from the
base copy as compile scaffolding only.

**Scenarios and group.** `finite-record-provider-error`; group `finite`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-provider-error`

### GF3 — A finite timeout returns the existing 504 envelope and emits exactly one terminal record with the deadline observation and unconfirmed delivery

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, the scripted loopback HTTPS
upstream stub, the synthetic credential-store lookup counter, and the route's `onExchange`
observer recorder, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback `POST /deepseek/v1/chat/completions` response status, headers, body
bytes and parsed provider-shaped error envelope, the stub's recorded request count, method,
path, headers and body bytes, the credential lookup counter, and the observer's recorded
`GatewayExchangeRecord` list.

**Given.** The route is configured as in GF1 with `exchangeDeadlineMs := 1500`,
`maxInFlight := 1`, and an exchange observer recording each terminal record. The request
fixture is `requests/success_chat.json`. Stub scenario `deadline` withholds the response for
`5000` ms, beyond the `1500` ms exchange deadline.

**When.** `gateway-check` sends the `requests/success_chat.json` request under stub scenario
`deadline`.

**Then.** The exchange establishes these relations:

1. The request returns status `504` with `error.code == "upstream_deadline_exceeded"`,
   `error.type == "server_error"`, `error.param == null`, non-empty `error.message`, exact
   finite framing and no caller bearer or provider secret in the body; credential lookup count
   increases by exactly `1`, stub request count increases by exactly `1`, and the captured
   upstream request is one `POST /chat/completions` with body bytes equal
   `requests/success_chat.json`.
1. Exactly one record is added to the observer list (record count delta `1` after a bounded
   wait and `120` ms settle) with observation outcome `.deadline`, `upstreamCompleted == false`
   and `delivery == .responseUnconfirmed`, and no second record appears after settle.

**Why.** A dispatched finite attempt that settles at the exchange deadline returns its existing
sanitised `504` envelope unchanged and emits exactly one payload-free terminal record carrying
the deadline observation, `upstreamCompleted == false` and unconfirmed delivery.

**Reachability.** `red` at base `65f08435b933023ddd591932a81d4ce354d23d1e`.

**Base observation.** At the base revision `Exchange.Runner.exchange` never calls
`runner.observer`, so the finite timeout returns its existing `504 upstream_deadline_exceeded`
envelope with the same lookup and stub request counts while the observer list gains zero
records. The `finite-record-timeout.record_observed` / `.record_count_delta` assertion
(observed delta `0` against expected `1`) therefore fails at the scenario's own assertion on
the base-present observer-record boundary; the base `504` envelope assertions pass. The
new-constructor delivery assertion is omitted from the base copy as compile scaffolding only.

**Scenarios and group.** `finite-record-timeout`; group `finite`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-timeout`

### GF4 — Capacity refusal and pre-dispatch refusals emit no record and make no provider call, while dispatched finite attempts emit one record, release one permit and carry distinct exchange ids

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, including an in-flight
request driven from a dedicated task and a concurrent refusal probe, the scripted loopback
HTTPS upstream stub with the `capacity-release` sync file, the synthetic credential-store
lookup counter with modes `ok`, `missing`, `refused` and `throw`, and the route's `onExchange`
observer recorder, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback `POST /deepseek/v1/chat/completions` responses and parsed status/body
for the in-flight request, the concurrent capacity-refusal probe and the pre-dispatch refusal
rows; the stub's recorded request count and captured upstream requests; the credential lookup
counter; and the observer's recorded `GatewayExchangeRecord` list.

**Given.** The route is configured as in GF1 with `maxInFlight := 1`,
`exchangeDeadlineMs := 1500`, and an exchange observer recording each terminal record. Stub
scenario `slow-success` holds its response until the `capacity-release` sync file exists, then
returns `responses/success.json`. Fixtures are `requests/success_chat.json`,
`responses/success.json` and `requests/invalid_json.json`. The credential store supports modes
`ok`, `missing`, `refused` and `throw`.

**When.** `gateway-check` starts one valid finite request under `slow-success` and waits until
the stub records it; while it is in flight sends a second valid request on the same route;
writes `capacity-release` and awaits the first request; then sends the pre-dispatch refusal
rows (missing `Authorization`, invalid JSON body, unknown deployment model `deepseek-unknown`,
and credential-store modes `missing`, `refused` and `throw`); then sends a later valid finite
request on the same route.

**Then.** The exchanges establish these relations:

1. The first request is dispatched (the stub records its `POST`), and while it is in flight the
   second valid request returns status `502` with `error.code == "upstream_failed"`,
   `error.type == "server_error"`, `error.param == null`, non-empty `error.message` and exact
   finite framing; the refusal adds zero records (record count delta `0` from the before
   snapshot), adds zero additional credential lookups (total `before + 1`, the in-flight
   attempt's single lookup) and zero additional upstream `POST`s (total `before + 1`).
1. After `capacity-release` is written, the first request returns status `200` with body bytes
   equal `responses/success.json`; total credential lookups remain `before + 1`, total stub
   requests remain `before + 1`, and the captured upstream request is one
   `POST /chat/completions` with body bytes equal `requests/success_chat.json`; exactly one
   record is added with observation outcome `.success`, `upstreamCompleted == true` and
   `delivery == .responseUnconfirmed`, with no extra record after the `120` ms settle.
1. Each pre-dispatch row adds zero records and makes no upstream `POST`, with the named
   envelope and counters: missing `Authorization` returns status `401` `unauthorized` /
   `authentication_error`; the `invalid_json.json` body returns status `400` `invalid_json` /
   `invalid_request_error`; model `deepseek-unknown` returns status `404`
   `deployment_not_found` / `invalid_request_error`; credential-store modes `missing`,
   `refused` and `throw` each return status `500` `provider_credential_failed` /
   `server_error` with credential lookup count `+1` and stub request count unchanged; every
   refusal row's error envelope has `error.param == null` and a non-empty message.
1. The later accepted request on the same route returns status `200` with body bytes equal
   `responses/success.json`, credential lookup count `+1` and stub request count `+1` relative
   to its own snapshot, its upstream request matching the fixture body, and adds exactly one
   record with observation outcome `.success`, `upstreamCompleted == true` and
   `delivery == .responseUnconfirmed`.
1. The in-flight first record and the later record carry distinct `exchangeId` values
   (`first.exchangeId != later.exchangeId`), and the affirmative in-flight and later record
   assertions serve as the same-run dispatch control beside the zero-record refusal assertions,
   showing one permit release per dispatched exchange.

**Why.** A full finite runner refuses capacity before any credential lookup or provider call
and emits no record, pre-dispatch authentication, admission, deployment and credential
failures likewise emit no record and make no provider call, and each dispatched finite
exchange releases exactly one permit, emits exactly one record and carries a distinct local
exchange id.

**Reachability.** `red` at base `65f08435b933023ddd591932a81d4ce354d23d1e`.

**Base observation.** At the base revision `Exchange.Runner.exchange` never calls
`runner.observer` and a full or stopped runner refuses before credential lookup or provider
call, so the capacity/refusal and pre-dispatch absence rows pass at base. The dispatched
in-flight attempt and the later accepted request emit zero records at base, so the affirmative
control assertion `finite-record-no-dispatch.capacity.first_request.record_observed` /
`.record_count_delta` (observed delta `0` against expected `1`) fails at the scenario's own
assertion on the base-present observer-record boundary. The new-constructor delivery assertion
is omitted from the base copy as compile scaffolding only.

**Scenarios and group.** `finite-record-no-dispatch`; group `finite`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-no-dispatch`

### GF5 — A mixed finite and streaming route adds one record per dispatched exchange in order with distinct exchange ids, unchanged streaming delivery and unconfirmed finite delivery

**Actor.** The raw loopback HTTP/1.1 client inside `gateway-check`, the scripted loopback HTTPS
upstream stub, the synthetic credential-store lookup counter, and the route's `onExchange`
observer recorder, driven by `tests/gateway/run.sh`.

**Boundary.** Loopback `POST /deepseek/v1/chat/completions` finite response status/headers/body
bytes and streaming response bytes/framing (decoded chunked body, terminal chunk), the stub's
recorded request count and captured upstream requests, the credential lookup counter, and the
observer's recorded `GatewayExchangeRecord` list and order.

**Given.** The route is configured as in GF1 with `maxInFlight := 1`,
`exchangeDeadlineMs := 1500`, and an exchange observer recording each terminal record. Fixtures
are `requests/success_chat.json`, `responses/success.json`, `requests/stream_true.json` and
`responses/stream_success.sse`. Stub scenarios are `success`, `stream-success` (chunked SSE with
`X-Request-Id: synthetic-request-id-stream`) and `status-400`.

**When.** On the same route `gateway-check` sends in sequence a finite success
(`requests/success_chat.json` under `success`), a streaming success
(`requests/stream_true.json` under `stream-success`), and a finite provider error
(`requests/success_chat.json` under `status-400`).

**Then.** The three exchanges establish these relations:

1. The finite success returns status `200` with body bytes equal `responses/success.json`,
   credential lookup count `+1`, stub request count `+1`, and its captured upstream `POST`
   carrying body bytes equal `requests/success_chat.json`.
1. The streaming success returns its existing chunked SSE response with decoded body bytes
   equal `responses/stream_success.sse` byte-for-byte, exactly one `X-Request-Id:
   synthetic-request-id-stream`, credential lookup count `+1` and stub request count `+1`, and
   its captured upstream `POST` carrying `Accept: text/event-stream` and body bytes equal
   `requests/stream_true.json`.
1. The finite error returns status `400` with `error.code == "synthetic_provider_code"`,
   `error.type == "invalid_request_error"`, `error.param == null`, non-empty `error.message`
   and exact finite framing; credential lookup count `+1`, stub request count `+1`, and its
   captured upstream `POST` carrying body bytes equal `requests/success_chat.json`.
1. The observer total delta across the three exchanges is exactly `3` (a bounded wait and
   `120` ms settle, with no extra record after settle), in order: record 1 has observation
   outcome `.success`, `upstreamCompleted == true` and `delivery == .responseUnconfirmed`;
   record 2 has observation outcome `.success`, `upstreamCompleted == true` and
   `delivery == .delivered`; record 3 has observation outcome
   `.providerError (some 400) none`, `upstreamCompleted == false` and
   `delivery == .responseUnconfirmed`.
1. All three records carry distinct `exchangeId` values, and the streaming record keeps its
   `.delivered` delivery unchanged.

**Why.** A single route serving finite and streaming requests adds exactly one payload-free
terminal record per dispatched exchange in emission order, with distinct exchange ids, keeps
the streaming exchange's `.delivered` delivery and response framing unchanged, and reports
each finite exchange's upstream completion through the client observation while marking
downstream delivery unconfirmed.

**Reachability.** `red` at base `65f08435b933023ddd591932a81d4ce354d23d1e`.

**Base observation.** At the base revision the streaming exchange emits its one `.delivered`
record and both finite exchanges emit zero records, so the observer total delta across the
three is `1` against the expected `3`. The bounded wait for `3` records times out and
`finite-record-mixed.records_observed` / `.record_count_delta` fails at the scenario's own
assertion on the base-present observer-record boundary; the streaming response assertions
pass. The new-constructor delivery conjuncts on the two finite rows are omitted from the base
copy as compile scaffolding only.

**Scenarios and group.** `finite-record-mixed`; group `finite`.

**Command.** `nix develop "path:$PWD" -c bash tests/gateway/run.sh finite-record-mixed`
