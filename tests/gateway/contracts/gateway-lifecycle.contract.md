# Loopback DeepSeek gateway lifecycle instrumentation

The `packages/gateway-leanin` package exposes the public `LlmGatewayLeanin` loopback route and
the `GatewayConfig.lifecycleHooks` configuration boundary. `tests/gateway/run.sh` builds the
gateway library and its `gateway-check` and `gateway-import-closure-check` executables through
Lake, generates runtime TLS certificates outside the repository, starts the scripted loopback
HTTPS upstream stub `tests/gateway/upstream-stub.bun.js` on `127.0.0.1:0`, and drives raw
loopback HTTP/1.1 requests from `gateway-check`. The stub records each received request's
method, path, headers, body size and body bytes in a temporary sync directory. No request leaves
loopback, no real provider or model is called, and TLS certificates, stub state and the check's
hook event log live outside the repository.

The `gateway-check` scenarios below construct routes through the public `LlmGatewayLeanin.Route.start`
and `GatewayConfig`/`GatewayConfig.create` API with recording or throwing
`Llm.Instrumentation.Hooks` implementations, and assert on callback invocations, the loopback
response and error envelope, the credential lookup counter, and the stub's recorded request wire.

Commands from the repository root inside the pinned dev shell:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh record-refusals record-finite record-finite-failures record-containment record-noop-parity record-concurrent record-payload-free
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh lifecycle
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh
```

Heavy build series are serialized with `flock /tmp/maren-heavy-build.lock`.

**Reachability.** At base revision `9c7e796bd5b659963f87e6d3d4dec90dacdcbd2b` the intended
external boundary — `GatewayConfig.lifecycleHooks`, `GatewayConfig.create`'s trailing
`lifecycleHooks` parameter, gateway ingress start/end callback invocation, the gateway ingress
handle passed as the internal client attempt parent, and `Handoff.Entry`/`deposit` carrying the
gateway ingress handle — is absent under any name in `packages/gateway-leanin/**` and
`tests/gateway/**`. In an isolated extraction of that revision, a search over both areas for
`lifecycleHooks`, `ingressStart`, `ingressEnd`, `attemptStart`, `attemptEnd`, `IngressHandle`,
`AttemptHandle`, `IngressFacts`, `AttemptFacts`, `IngressOutcome`, `parentIngress` and
`Llm.Instrumentation` returned no matches (exit status 1), while the same detector with the same
flags matched every existing gateway token in those areas (`GatewayConfig`, `GatewayConfig.create`,
`onExchange`, `hooks`, `Handoff.Entry`, `deposit`, `Runner.exchange`, `openStreaming`,
`handleRequest`, `handleStreaming`, `chatCompletionsPath`, `StaticBearer`, `credentialStore`,
`maxInFlight`, `ExchangeObserver`). Base source inspection confirmed `GatewayConfig` had only the
scheduler runtime `hooks : LeanIn.Runtime.Hooks` and the streaming terminal observer
`onExchange : Delivery.ExchangeObserver`, neither of which is an equivalent lifecycle boundary:
`onExchange` renders one terminal streaming-only record and returns no handle, and the scheduler
`hooks` build the runtime clock, executor and transport with no ingress/attempt start or end
callback and no handle. Base `GatewayConfig.create` had no `lifecycleHooks` parameter, base
`Handoff.Entry`/`deposit` carried no ingress handle, base `Runner.new`/`Runner.exchange` took no
lifecycle hooks or parent ingress handle, and base `handleRequest`/`handleStreaming` invoked no
lifecycle callbacks. Compiler probes against the base gateway sources failed elaboration with
`Invalid field \`lifecycleHooks\`` and `Invalid argument name \`lifecycleHooks\` for function
\`GatewayConfig.create\``, while same-shape positive control probes projecting
`GatewayConfig.onExchange` and `GatewayConfig.hooks` and calling `GatewayConfig.create` with
`maxInFlight := 1` compiled with exit status 0. The boundary is therefore a genuinely absent new
surface at the base revision; the scenarios below are pinned green on the implementation bytes.

### GC9 — Gateway handler refusal paths fire one gateway ingress start/end pair with a refused/none end and zero attempt hooks, while a transport body-limit refusal fires none

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` in the pinned dev
shell, sending raw loopback HTTP/1.1 requests to a route started with recording
`Llm.Instrumentation.Hooks`.

**Boundary.** `GatewayConfig.lifecycleHooks` and the gateway's invocation of the ingress start and
end callbacks at handler entry and refusal return, observed through the recording hook event log;
the loopback response status and provider-shaped error envelope; the check's credential lookup
counter and the stub's recorded request count.

**Given.** A route configured with recording hooks that allocate ingress tokens from `3001` and
attempt tokens from `4001`, synthetic deployments binding `deepseek-chat-main` to
`deepseek-chat`, static bearer `synthetic-gateway-caller-bearer`, counting credential store
returning `sk-synthetic-gateway-provider-key`, `maxBodyBytes := 512`, and stub scenario
`success`. The request fixtures are `requests/success_chat.json`,
`requests/invalid_json.json` and `requests/privileged_mode.json`. The chunked body with the
non-empty trailer `X-Synthetic-Trailer: inert` uses the same request construction as the existing
`body-trailers` scenario, and the transport control body is the `513`-byte padded construction.

**When.** `gateway-check` sends six handler-level refusal requests: `GET` on
`/deepseek/v1/chat/completions` with valid headers and body; `POST` on
`/deepseek/v1/chat/completions?api-version=1`; `POST` on the valid path without the
`Authorization` header; `POST` with the valid chunked body carrying `X-Synthetic-Trailer: inert`;
`POST` with `requests/invalid_json.json`; and `POST` with `requests/privileged_mode.json`. It
also sends one transport-level control request: `POST` with the fixed-length `513`-byte body.

**Then.** The six handler-level rows and the transport control establish these relations:

1. Each handler-level row returns its existing refusal envelope and changes neither the credential
   lookup count nor the stub request count: `GET` -> `405` `method_not_allowed`
   `invalid_request_error` `param == null`; query target -> `404` `route_not_found`
   `invalid_request_error` `param == null`; missing authorization -> `401` `unauthorized`
   `authentication_error` `param == null`; chunked non-empty trailer -> `400` `invalid_request`
   `invalid_request_error` `param == "trailer"`; `invalid_json.json` -> `400` `invalid_json`
   `invalid_request_error` `param == null`; `privileged_mode.json` -> `400` `unsupported_mode`
   `invalid_request_error` `param == "web_search"`.
1. Each handler-level row appends exactly two hook events in order: one `ingressStart` carrying
   facts with `surface == .gateway` and a non-`none` handle token, then one `ingressEnd` receiving
   that exact start handle (equality and token) with end facts `{ outcome := .refused, mode := none }`.
1. Each handler-level row appends zero `attemptStart` and zero `attemptEnd` events.
1. The transport-level control returns status `413` (no provider-shaped envelope or content-type
   assertion; the pinned server emits none), changes neither the credential lookup count nor the
   stub request count, and appends zero hook events — no `ingressStart`, `ingressEnd`,
   `attemptStart` or `attemptEnd` — because the transport refuses before `Route.handleRequest`.
   The handler-row hook counts remain unchanged.
1. Across the six handler-level rows there are exactly six gateway ingress starts and six ingress
   ends, zero attempt starts and zero attempt ends, all six ingress start tokens are distinct,
   every start handle is ended exactly once and no end handle lacks its start, and a short settle
   leaves the counts unchanged.
1. The same substring detector finds the benign rendered values `gateway`, `refused` and `none`
   in the recorded hook events.

**Why.** Every gateway handler refusal is bracketed by exactly one correlated gateway ingress
pair with a payload-free refused/none end fact and never opens an attempt boundary, while a
refusal performed by the HTTP server transport before handler entry fires no gateway hook.

**Scenarios and group.** `record-refusals`; group `lifecycle`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh record-refusals`

### GC10 — A finite success fires one gateway ingress pair and one attempt pair with the gateway ingress handle as the attempt parent

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, sending one raw loopback finite request to a route configured with
recording `Llm.Instrumentation.Hooks`.

**Boundary.** `GatewayConfig.lifecycleHooks`, the gateway ingress start/end callbacks, the
internal direct client's attempt start/end callbacks with `parentIngress := some gatewayIngress`,
the loopback response, the credential lookup counter, and the stub's recorded request wire.

**Given.** A fresh recording-hook route with the synthetic deployments, bearer, counting
credential store and `maxBodyBytes := 512`; `requests/success_chat.json` and
`responses/success.json` (`289` bytes); stub scenario `success`.

**When.** `gateway-check` sends one valid `POST /deepseek/v1/chat/completions` with the
`requests/success_chat.json` body and default valid headers, then inspects the response and the
recorded hook log without further gateway requests.

**Then.** The request establishes these relations:

1. The response is unchanged: status `200`, body bytes equal `responses/success.json`, one
   `Content-Type: application/json`, one `Content-Length` equal to the body size, only allowlisted
   headers, no forbidden header, no caller or provider secret in the body under the affirmative
   controls, credential lookups `+1`, stub requests `+1`, and one captured upstream `POST
   /chat/completions` with the five-header wire list and body bytes equal to
   `requests/success_chat.json`.
1. The hook log contains exactly four events in order: `ingressStart`, `attemptStart`,
   `attemptEnd`, `ingressEnd`, with exactly one entry in each hook array.
1. The single `ingressStart` carries `surface == .gateway` and a non-`none` token (`3001` in the
   fresh recorder); no ingress event has `surface == .client`.
1. The single `attemptStart` binds `provider == .deepSeek`, `operation == .chatCompletions`,
   `mode == .finite`, `usageRole == .owner`, `deploymentId == some "deepseek-chat-main"`, and
   `parent == some` the exact gateway ingress start handle; its returned attempt handle is
   non-`none` with a distinct token (`4001`), matched exactly by the single `attemptEnd`.
1. The `attemptEnd` observation binds `outcome == .success`, `provider == .deepSeek`,
   `operation == .chatCompletions`, `requestedModel == "deepseek-chat"`, `deploymentId == some
   "deepseek-chat-main"`, `observedModel == some "deepseek-chat"`, `usageRole == .owner`, usage
   `availability == .complete`, `input == .known 13`, `output == .known 6`, `totalReported ==
   .known 19`, `sseEvents == 0`, and `responseBytes` equal to the `responses/success.json` byte
   size.
1. The single `ingressEnd` receives the exact gateway ingress start handle (equality and token)
   with end facts `{ outcome := .completed, mode := some .finite }`, and a short settle leaves
   every hook count at one.

**Why.** A finite gateway exchange brackets one gateway ingress pair around exactly one client
attempt pair, threading the gateway handle as the attempt parent and delivering the payload-free
success observation.

**Scenarios and group.** `record-finite`; group `lifecycle`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh record-finite`

### GC11 — Finite pre-dispatch refusals and dispatched failures map the single gateway ingress end to the closed outcome and finite mode, firing attempts only on dispatch

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, sending raw loopback finite requests to fresh recording-hook routes.

**Boundary.** `GatewayConfig.lifecycleHooks` with per-request hook event logs; `maxInFlight`,
`exchangeDeadlineMs` and the stub's `slow-success`, `status-500` and `deadline` branches; the
loopback response envelopes, credential lookup counter, stub request count and captured upstream
wire.

**Given.** Four independent rows, each on its own fresh recording-hook route: a
`maxInFlight := 1` capacity row with `slow-success` held until the `capacity-release` gate; a
`maxInFlight := 1`, `storeMode := "missing"` credential row; a `status-500` row; and an
`exchangeDeadlineMs := 250` `deadline` row. `requests/success_chat.json` and
`responses/success.json` are the fixtures; `capacity-release` is removed before and after the
capacity row.

**When.** `gateway-check` exercises, in separate fresh routes: (1) a dispatched held finite
request plus a concurrent second finite request on a full permit pool, then releases the gate;
(2) one finite request under a missing credential; (3) one finite request under stub scenario
`status-500`; and (4) one finite request under stub scenario `deadline` bounded by a generous
`3000` ms cap.

**Then.** Each row establishes these relations without double ends:

1. **Capacity refusal.** The second request returns `502` `upstream_failed` `server_error`
   `param == null` with zero credential lookups and zero stub requests beyond the held request's
   snapshot. Its appended events are exactly one `ingressStart` (`surface == .gateway`, new
   non-`none` handle and event order) and one `ingressEnd` with that exact handle and
   `{ outcome := .failed, mode := some .finite }`, with zero attempt events; the held request has
   no end event while held. After `capacity-release`, the first request returns `200` with body
   equal `responses/success.json`; the final log has two ingress starts, two ingress ends, one
   attempt start and one attempt end, the first attempt end carries the success observation and
   matches the first attempt handle, the first ingress end matches the first gateway ingress
   handle with `{ outcome := .completed, mode := some .finite }`, the two ingress start tokens are
   distinct, the first attempt start parent is the first gateway ingress handle, final credential
   lookups are `+1` and final stub requests `+1`.
1. **Credential refusal.** The response is `500` `provider_credential_failed` `server_error`
   `param == null`; credential lookups are `+1` and stub requests are unchanged; events are exactly
   one `ingressStart` (`surface == .gateway`, non-`none` handle) and one `ingressEnd` with that
   exact handle and `{ outcome := .failed, mode := some .finite }`, with zero attempt events and
   no double end after a short settle.
1. **Dispatched upstream failure.** The response is `500` `synthetic_provider_code`
   `server_error` `param == null`; credential lookups `+1`, stub requests `+1`, and the captured
   upstream wire matches the request fixture. Events are exactly four in order
   `ingressStart`/`attemptStart`/`attemptEnd`/`ingressEnd`: the attempt start binds
   `provider == .deepSeek`, `operation == .chatCompletions`, `mode == .finite`, `usageRole ==
   .owner`, `deploymentId == some "deepseek-chat-main"` and `parent == some` the exact gateway
   ingress handle; the non-`none` attempt handle is matched by the single attempt end whose
   observation outcome matches `.providerError (some 500) _` with `provider == .deepSeek`,
   `operation == .chatCompletions`, `requestedModel == "deepseek-chat"`, `deploymentId == some
   "deepseek-chat-main"`; the ingress end matches the gateway ingress handle with `{ outcome :=
   .failed, mode := some .finite }`; a short settle adds no events.
1. **Dispatched deadline.** The response settles within the cap with `504`
   `upstream_deadline_exceeded` `server_error` `param == null`; credential lookups `+1`, stub
   requests `+1`; events are exactly four in order with the same attempt facts and exact gateway
   parent, the single attempt end matching the attempt handle and carrying outcome `.deadline`,
   and the ingress end matching the gateway ingress handle with `{ outcome := .deadline, mode :=
   some .finite }`; a short settle adds no events.

**Why.** Finite pre-dispatch refusals still close their gateway ingress exactly once with the
closed failed/deadline outcome and finite mode, and attempt hooks appear only for dispatched
exchanges, paired exactly with the gateway parent handle.

**Scenarios and group.** `record-finite-failures`; group `lifecycle`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh record-finite-failures`

### GC12 — Throwing gateway hooks are contained, responses and permits match the no-op control, and end pairing holds

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh`, comparing routes
with throwing `Llm.Instrumentation.Hooks`, recording starts that return tokens, and an explicit
`Llm.Instrumentation.Hooks.noop` control route on the same fixture and stub scenario `success`.

**Boundary.** `GatewayConfig.lifecycleHooks` callbacks that record then throw distinct synthetic
exception markers, the loopback response status/headers/body, the route's permit behavior across
sibling requests, and the recorded callback pairing.

**Given.** A no-op control route; a T1 route whose four callbacks each record then throw
`SECRET_GATEWAY_INGRESS_START_EXCEPTION`, `SECRET_GATEWAY_INGRESS_END_EXCEPTION`,
`SECRET_GATEWAY_ATTEMPT_START_EXCEPTION`, `SECRET_GATEWAY_ATTEMPT_END_EXCEPTION`; and a T2 route
whose ingress/attempt starts allocate distinct non-`none` tokens and whose ingress/attempt ends
record then throw the corresponding end marker. All routes use `maxInFlight := 1`,
`storeMode := "ok"`, `requests/success_chat.json` and `responses/success.json`.

**When.** `gateway-check` first invokes each throwing callback directly under a catching wrapper,
then on the T1 route sends two valid finite requests and one missing-authorization refusal, and
on the T2 route sends two valid finite requests, comparing responses to the no-op control.

**Then.** The routes establish these relations:

1. Each raw throwing callback raises its distinct marker (detector control finds each marker in
   an explicit control string); the T2 start callbacks return non-`none` handles.
1. On T1, each valid finite response has the same status `200`, parsed header list and body bytes
   as the no-op control response, equal to `responses/success.json`, and no error envelope. Each
   request records four events in order `ingressStart`/`attemptStart`/`attemptEnd`/`ingressEnd`:
   ingress start facts carry `surface == .gateway`; the contained throwing ingress start supplies
   `IngressHandle.none`, so the attempt start facts carry `parent == some IngressHandle.none` with
   `mode == .finite`, `provider == .deepSeek`, `operation == .chatCompletions`, `usageRole ==
   .owner` and `deploymentId == some "deepseek-chat-main"`; the attempt end handle is
   `AttemptHandle.none` with the success observation fields; the ingress end handle is
   `IngressHandle.none` with `{ outcome := .completed, mode := some .finite }`. After two valid
   requests the counts are two for each event, proving permits were released.
1. On T1 the missing-authorization refusal has the same status `401`, parsed header list and body
   bytes as the no-op control refusal; events increase by one `ingressStart` and one `ingressEnd`
   only (attempt counts stay two), with `IngressHandle.none` and `{ outcome := .refused, mode :=
   none }`.
1. On T2 each valid finite response matches the no-op control response and exposes no exception
   marker; each request records four events in order with non-`none` start handles of distinct
   tokens, the attempt end receiving the exact attempt start handle and the ingress end receiving
   the exact ingress start handle with `{ outcome := .completed, mode := some .finite }`; after two
   valid requests the counts are two for each event.
1. No rendered hook record, response body or response header on either route contains any of the
   four exception markers, under the detector that finds each marker in its explicit control
   string.

**Why.** A throwing lifecycle hook never changes a gateway response, error, permit, or end pairing,
and the framework substitutes the default no-op handle for a failing start.

**Scenarios and group.** `record-containment`; group `lifecycle`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh record-containment`

### GC13 — Explicit `lifecycleHooks := Hooks.noop` matches the default gateway configuration

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, constructing one route with `GatewayConfig.create`'s default
`lifecycleHooks` and one with explicit `Llm.Instrumentation.Hooks.noop`.

**Boundary.** `GatewayConfig.create`'s defaulted `lifecycleHooks` parameter versus an explicit
`Hooks.noop` value; the loopback finite success and refusal responses; the credential lookup
counter and the stub's recorded request wire.

**Given.** Two routes in one scenario with identical synthetic deployments, bearer, credentials,
limits and stub scenario `success`: a default-config route built without a `lifecycleHooks`
argument and an explicit-noop route configured with `lifecycleHooks :=
Llm.Instrumentation.Hooks.noop`. Fixtures are `requests/success_chat.json` and
`responses/success.json`.

**When.** `gateway-check` sends the same valid finite success request and the same
missing-authorization refusal request to each route.

**Then.** Both routes establish these relations:

1. The finite success responses have identical status `200`, identical parsed header lists and
   byte-identical bodies equal to `responses/success.json`; each satisfies the finite success
   header, framing, allowlist and secret-absence expectations, adds `+1` credential lookup and
   `+1` stub request, and captures its own upstream `POST /chat/completions` with the five-header
   wire list and body equal to `requests/success_chat.json`.
1. The refusal responses both return `401` `unauthorized` `authentication_error` `param == null`
   with identical parsed header lists and byte-identical bodies, and change neither lookups nor
   stub requests on either route.
1. Across both routes the credential lookup count increases by exactly `2` and the stub request
   count by exactly `2`.
1. The report emits only a lifecycle scenario marker and summary counts, with no raw payload or
   secret markers.

**Why.** The defaulted lifecycle hook configuration and an explicit no-op behave identically at
the public route boundary for both finite success and refusal paths.

**Scenarios and group.** `record-noop-parity`; group `lifecycle`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh record-noop-parity`

### GC14 — Concurrent gateway requests keep lifecycle handles isolated and never cross-correlate

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub's `slow-success` gate, driving concurrent raw loopback requests to
fresh recording-hook routes with `maxInFlight := 2`.

**Boundary.** `GatewayConfig.lifecycleHooks` under concurrent gateway requests; the recorded
ordered event log, handles and observations; the loopback responses; the credential lookup counter
and stub request count.

**Given.** Two rows, each on its own fresh recording-hook route with `maxInFlight := 2` and the
`slow-success` stub branch held until the `capacity-release` gate; `requests/success_chat.json`
and `responses/success.json`; `capacity-release` removed before and after each row.

**When.** Row 1 starts two valid finite requests concurrently as tasks, waits until both are
dispatched and their starts are recorded, checks no end events exist while held, then writes
`capacity-release` and awaits both responses. Row 2 starts one held valid finite request, waits
for its starts, sends a missing-authorization refusal and awaits its response, then writes
`capacity-release` and awaits the held response.

**Then.** The rows establish these relations:

1. Row 1 returns two `200` responses with bodies equal to `responses/success.json`, credential
   lookups `+2` and stub requests `+2`. The final log has exactly two `ingressStart` (both
   `surface == .gateway` with distinct non-`none` tokens), two `attemptStart` (both non-`none`,
   distinct tokens, `mode == .finite` and provider/operation/usageRole/deploymentId bound), two
   `attemptEnd` and two `ingressEnd`. All four start tokens are pairwise distinct; the two attempt
   start parents are the two gateway ingress start handles used once each; attempt end handles
   biject with attempt start handles and ingress end handles biject with ingress start handles
   (each outcome completed/finite, each attempt observation the success observation fields). For
   each gateway ingress token, its `ingressStart` precedes the `attemptStart` whose parent is that
   token, that `attemptStart` precedes its matching `attemptEnd`, and that `attemptEnd` precedes the
   `ingressEnd` whose handle is that token; no end precedes its own start, and a short settle
   leaves counts at two each.
1. Row 2's refusal returns `401` `unauthorized` `authentication_error` `param == null` with zero
   attempt events and exactly one new `ingressStart` (`surface == .gateway`, token distinct from
   the held request's ingress and attempt tokens) plus one `ingressEnd` with that exact refusal
   handle and `{ outcome := .refused, mode := none }`; the held request has not ended yet. After
   `capacity-release` the held response is `200` with body equal `responses/success.json`, its
   completion events are exactly its `attemptEnd` (matching its attempt handle with the success
   observation) and its `ingressEnd` (matching its original gateway ingress handle with
   `{ outcome := .completed, mode := some .finite }`), the final totals are two ingress starts,
   two ingress ends, one attempt start and one attempt end, the refusal handle never appears as an
   attempt parent or held end, and credential lookups `+1` with stub requests `+1`.

**Why.** Concurrent gateway requests keep each ingress and attempt handle bound to its own request
and never cross-correlate or double-end a boundary.

**Scenarios and group.** `record-concurrent`; group `lifecycle`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh record-concurrent`

### GC15 — Recorded gateway facts, handles, observations and end facts carry no request, response, URL, credential or exception markers

**Actor.** The LeanIn `gateway-check` program run by `tests/gateway/run.sh` against the scripted
loopback HTTPS upstream stub, sending one finite success request and one missing-authorization
refusal to a recording-hook route.

**Boundary.** Every string rendered from the recorded `IngressFacts`, `AttemptFacts`,
`IngressHandle`, `AttemptHandle`, `IngressEndFacts` and `Observation` delivered to the recording
callbacks; the loopback responses; the credential lookup counter and stub request count.

**Given.** A recording-hook route with `storeMode := "ok"`, stub scenario `success`,
`requests/success_chat.json` (`Synthetic gateway request.`, `temperature`, `messages`) and
`responses/success.json` (`Synthetic gateway answer.`, `chatcmpl-syn-gateway-1`, `choices`),
bearer `synthetic-gateway-caller-bearer` and provider secret `sk-synthetic-gateway-provider-key`.

**When.** `gateway-check` sends one valid finite request and one missing-authorization refusal,
then renders the `reprStr` of every recorded event, fact, handle, end fact and observation into a
list of strings for marker scanning.

**Then.** The scenario establishes these relations:

1. The recorded list contains at least one happy-path gateway `ingressStart`, `attemptStart`,
   `attemptEnd` and `ingressEnd` plus a `refused` gateway ingress pair, so the marker scan runs
   over populated records.
1. The same substring detector finds none of these markers in any rendered string: request payload
   markers `Synthetic gateway request.`, `temperature`, `messages`; response payload markers
   `Synthetic gateway answer.`, `chatcmpl-syn-gateway-1`, `choices`; URL/origin/path tokens
   `https://`, `127.0.0.1`, `/chat/completions`, `/deepseek/v1/chat/completions`;
   header/credential tokens `Authorization`, `Bearer `,
   `synthetic-gateway-caller-bearer`, `sk-synthetic-gateway-provider-key`; and the four exception
   markers `SECRET_GATEWAY_INGRESS_START_EXCEPTION`,
   `SECRET_GATEWAY_INGRESS_END_EXCEPTION`, `SECRET_GATEWAY_ATTEMPT_START_EXCEPTION`,
   `SECRET_GATEWAY_ATTEMPT_END_EXCEPTION`.
1. The same detector finds every marker in an explicit control string: the read text of
   `requests/success_chat.json` for the request markers, the read text of `responses/success.json`
   for the response markers, `s!"https://127.0.0.1:{stubPort}"` for `https://` and `127.0.0.1`,
   literal path strings for `/chat/completions` and `/deepseek/v1/chat/completions`,
   `Authorization: Bearer synthetic-gateway-caller-bearer` for `Authorization`, `Bearer ` and the
   caller bearer, the provider secret for the provider secret, and each exception marker literal.
1. The same detector finds benign present configured values in the recorded/rendered strings:
   `deepseek-chat-main` (deployment id), the configured provider wire value `deepseek`
   (`ProviderId.value .deepSeek`), `chatCompletions`, `finite`, `owner`, `gateway`, `completed`,
   `refused` and `deepseek-chat`.
1. The success response is `200` with body equal to `responses/success.json`, the refusal is `401`
   `unauthorized` `authentication_error` `param == null`, and the scenario totals one credential
   lookup and one stub request.

**Why.** Lifecycle facts and observations stay payload-free: no request or response content, URL,
header, credential or exception text enters a recorded hook boundary.

**Scenarios and group.** `record-payload-free`; group `lifecycle`.

**Command.** `flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/gateway/run.sh record-payload-free`
