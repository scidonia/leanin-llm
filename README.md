# leanin-llm

A LeanIn-native library for LLM provider inference exchanges, with an optional inference gateway.

The library preserves provider-native request JSON and response bytes rather than defining a
common chat schema. A caller chooses a provider, operation and model; an admitted exchange submits
one native request, exposes the response head and a scoped body reader, observes usage and
terminates with one bounded outcome. Provider credentials stay at dispatch; the optional gateway
accepts native HTTP, authenticates and authorises callers, resolves configured deployments and
relays the exchange.

## Build

The Lean toolchain is pinned by `lean-toolchain` to Lean 4.35.0 and supplied by the Nix dev shell.

```sh
nix develop "path:$PWD" -c lake build
```

## Layout

- `Llm.lean`, `Llm/`: the dependency-free core library: strict request admission and deployment
  planning for DeepSeek Chat Completions, OpenAI Chat Completions, OpenAI Responses and Anthropic
  Messages, provider-prepared upstream requests, bounded SSE observation, pure finite-response
  classification (`Llm.DeepSeek.Finite`, `Llm.OpenAI.Finite`, `Llm.OpenAI.Responses.Finite`,
  `Llm.Anthropic.Finite`), versioned pricing, first-wins exchange lifecycle and terminal
  observation. The accepted provider order is DeepSeek Chat Completions → OpenAI Chat
  Completions → OpenAI Responses → Anthropic Messages → Azure hosting variants.
  DeepSeek and OpenAI Chat Completions (request admission, deployment planning, provider-prepared
  upstream requests, finite-response classification and streaming observation) are implemented
  in the pure core. OpenAI Responses request admission, deployment planning, provider-prepared
  upstream request (`/v1/responses`), finite-response classification
  (`Llm.OpenAI.Responses.Finite`) and streaming observation with usage extraction
  (`Llm/OpenAI/Responses/Observe.lean`, namespace `Llm.OpenAI.Responses`) are also implemented
  in the pure core: named SSE `event:` names are authoritative, terminal and error events
  (`response.completed`, `response.failed`, `response.incomplete`, `error`) govern completion
  without `[DONE]` or clean-EOF completion, text and tool item deltas accumulate by output
  index, model, status and usage are extracted (input/output/total plus cached and reasoning
  detail tokens, with missing usage distinct from known zero), and the hard pending-event and
  observation-only response limits preserve the accepted prefix and previously observed facts.
  Anthropic Messages request admission (provider wire name `anthropic`, operation `messages`,
  strict bounded JSON with a non-empty string `model`, non-empty `messages`, required positive
  integer `max_tokens` and optional boolean `stream`, rejection of routing/authority override
  and privileged mode fields, preserved native bytes, and refusal of native headers,
  unsupported operations and unknown providers before parsing), deployment planning over the
  validated registry (the deployment-selected `apiVersion` is required as `anthropic-version`,
  and an optional `Deployment.betaVersion` is emitted as `anthropic-beta`), provider-prepared
  upstream requests (`POST /v1/messages` with the ordered allowlist `Host`, `x-api-key`
  carrying the raw credential without a `Bearer ` prefix, `anthropic-version`, optional
  `anthropic-beta`, `Content-Type`, `Content-Length` and mode-selected `Accept`, with sealed
  body bytes unchanged), and finite-response classification (`Llm.Anthropic.Finite`,
  namespace `Llm.Anthropic`) are implemented in the pure core: a non-200 status yields a
  status-only provider error; a 200 top-level `error` object yields a provider error carrying
  only the bounded code-or-type (code preferred, type fallback, up to 256 characters, message
  not retained) before any success-shape check; success requires a top-level `type` of
  `"message"` and a non-empty `content` array of objects with a recognized `text` or
  `tool_use` block; model and raw `stop_reason` are retained; usage maps `input_tokens`,
  `output_tokens`, `cache_read_input_tokens` and `cache_creation_input_tokens` with missing
  distinct from known zero; malformed, empty and non-object bodies classify as malformed.
  Anthropic Messages streaming observation, direct client dispatch and gateway routes remain
  unimplemented, and Azure remains counterexample-only. The direct client and the gateway
  support DeepSeek Chat Completions, OpenAI Chat Completions and OpenAI Responses finite and
  streaming exchanges through operation-aware provider dispatch. The gateway serves those three
  routes over the exact ingress targets `POST /deepseek/v1/chat/completions`,
  `POST /openai/v1/chat/completions` and `POST /openai/v1/responses`: the shared SSE framing
  preserves named `event:` names without applying DeepSeek `[DONE]` or final-usage assumptions
  to the counterexamples. Hand-written synthetic fixtures under
  `tests/fixtures/providers/` are exercised by the pure core check
  `tests/core/scenarios/provider_wire_check.lean` and pinned by contract `C15a`
  (`tests/core/contracts/C15a.lean`); the `openai_responses/` group holds `request.json`,
  `options.txt`, `stream_named_events.sse` and the six streaming observation fixtures
  `stream_text_tool_deltas.sse`, `stream_missing_usage.sse`, `stream_usage_zeros.sse`,
  `stream_failed_error.sse`, `stream_incomplete.sse` and `stream_no_terminal.sse`. It is used
  for pure-core Responses admission and planning, and its streams are exercised by
  `tests/core/scenarios/openai_responses_stream_check.lean` and pinned by contracts `C19a` and
  `C19b`; the `anthropic_messages/` group holds `request.json`, `options.txt`,
  `stream_named_events.sse` and the four finite response fixtures `response_text.json`,
  `response_tool_use.json`, `response_missing_usage.json` and `response_error.json`, is
  exercised by `tests/core/scenarios/anthropic_messages_check.lean` and pinned by contracts
  `C20a`, `C20b` and `C20c` (`tests/core/contracts/c20.contract.md`), while the shared scanner
  remains the counterexample framing for named events versus DeepSeek and OpenAI Chat `[DONE]`
  assumptions.
- `packages/client-leanin/`: the direct LeanIn client package (`LlmClientLeanin.Client`), pinned to
  LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0`. The direct client dispatches DeepSeek Chat
  Completions, OpenAI Chat Completions and OpenAI Responses finite and streaming exchanges
  through operation-aware provider dispatch on the core's admission, deployment planning,
  provider-prepared upstream request (`/v1/responses` for Responses), finite classification
  (`Llm.OpenAI.Responses.Finite`) and streaming observation (`Llm.OpenAI.Responses.Observe`),
  with each provider's credential looked up once at dispatch from its provider-selected store
  (`ClientConfig.credentialStore` for DeepSeek, defaulted `ClientConfig.openAICredentialStore`
  for both OpenAI Chat and OpenAI Responses); unknown providers are refused at admission before
  any credential lookup. OpenAI Responses exchanges share the loopback TLS verification,
  per-exchange cancellation and deadlines, single cleanup release, one-POST-per-attempt
  behavior and one cached terminal observation through the same shared exchange machinery. It
  exposes `Client.new`, `openExchange`,
  `runFinite` and `withExchange` over the core's opaque plan and prepared upstream request, with
  loopback TLS verification, per-exchange cancellation and deadlines, and no HTTP server, gateway
  or OpenTelemetry dependency. `StreamLimits.maxPendingEventBytes` is a hard stream-exchange limit
  checked before buffering that stays active after optional observation stops.
  `StreamLimits.maxResponseBytes` is observation-only and defaults to unbounded: exceeding it
  stops optional event dispatch and JSON/usage observation while native delivery, lightweight
  framing and the hard pending limit continue; previously observed usage is retained at partial
  availability and observation truncation is exposed separately as `observationTruncated` on
  the terminal observation, apart from the terminal exchange outcome. Clean-end classification
  uses a hard pending-event breach, an in-band provider error or malformed event, verified
  `[DONE]` completion through framing, or `truncated`, so the observation budget itself never
  becomes a limit breach. The transport body limits
  (`ClientConfig.maxResponseBytes` and
  `ClientConfig.finiteMaxResponseBytes`) stay distinct and enforced.
- `packages/gateway-leanin/`: the loopback HTTP/1.1 gateway package (`LlmGatewayLeanin`), pinned to
  LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0` (`http-server-leanin`), built outside the root
  default target. It exposes `POST /deepseek/v1/chat/completions`,
  `POST /openai/v1/chat/completions` and `POST /openai/v1/responses` on
  `http://127.0.0.1:<port>`: exact-target provider and operation dispatch selects the provider
  and operation (`deepseek` Chat Completions, `openai` Chat Completions or `openai` Responses),
  static bearer authentication runs before any body byte, an allowlisted ingress header set and
  media type are enforced, the native request body is preserved byte-for-byte within the
  configured bound, and strict provider-dispatched core admission plans one explicit deployment
  keyed by `(provider, operation, requestedModel)` whose requested and upstream models match.
  Each provider resolves its credential once at dispatch from its provider-selected store
  (`GatewayConfig.credentialStore` for DeepSeek, defaulted `openAICredentialStore` shared by
  OpenAI Chat and OpenAI Responses; a missing, refusing or throwing store maps to
  `provider_credential_failed`), with no cross-store lookup, and every admitted request performs
  one direct-client exchange. No Anthropic Messages or Azure route is accepted: every other
  target, including bare `/v1/responses`, query or trailing-slash variants, and Anthropic or
  Azure paths, is refused with `route_not_found` before any credential lookup or provider call.
  Finite and streaming behavior, limits, headers, error envelopes, handoff ownership, terminal
  records and instrumentation are shared by both providers and all three routes. A finite request
  relays the native finite response bytes with only positive-allowlisted headers (`Content-Type`
  and optional bounded `x-request-id`); provider error responses preserve a safe upstream status
  other than 401/403 and
  may also relay optional `x-request-id` and eligible-status (`429`/`503`) `Retry-After`. A
  non-200 provider error extracts a bounded safe code-or-type through operation-aware
  classification (`Llm.DeepSeek.parseFiniteSnapshot`, `Llm.OpenAI.parseFiniteSnapshot`, or
  `Llm.OpenAI.Responses.parseFiniteSnapshot` with `Llm.OpenAI.errorCodeOrType` for both OpenAI
  operations), and 401/403 map to the gateway-side `upstream_credential_failed` row. A
  request with `"stream": true` is served as a streaming HTTP/1.1 response: native provider SSE
  bytes from the upstream `200` head are forwarded unchanged through server-owned chunked
  framing, with only a validated `Content-Type` (`text/event-stream`, or an absent upstream
  content type defaulted to it) and optional bounded `x-request-id`; `Content-Length`,
  `Retry-After`, cookies, redirects, authentication challenges, routing and hop-by-hop headers
  are never copied. Clean downstream terminal framing requires the verified-completion outcome:
  the terminal chunk is written only when the client settles `success` on a clean upstream end
  with verified provider completion observed (the `[DONE]` marker for DeepSeek and OpenAI Chat
  Completions, or the named `response.completed` event for OpenAI Responses), no hard
  pending-event breach, no in-band provider error and no malformed event, while a clean upstream
  HTTP end without verified provider completion (including after the observation budget runs
  out) records unverified completion as
  outcome `truncated` and delivery `failed` with no terminal chunk; a hard pending-event limit
  breach writes only the accepted framed prefix and closes without a terminal chunk, and a
  producer failure or downstream early close also leaves the stream without a fabricated
  terminal chunk or synthetic protocol event. Every refusal and
  pre-commit streaming failure returns a bounded
  sanitised provider-shaped finite error envelope with no streaming commitment and no provider
  body, URL, account detail or credential. No provider call occurs on any refusal, and provider
  credentials are resolved and sent only on the upstream leg.
- Gateway configuration and exchange records live in `GatewayConfig` and `Delivery`.
  `streamLimits.maxPendingEventBytes` is a hard stream-exchange limit checked before buffering:
  the exchange settles promptly on the offending byte, delivers only the accepted framed prefix,
  retains earlier usage facts and releases upstream once; this limit stays active after optional
  observation stops. `streamLimits.maxResponseBytes` is observation-only, defaults to unbounded
  (`none`), and exceeding it stops optional event dispatch and JSON/usage observation while
  native delivery, lightweight framing and the hard pending limit continue; previously observed
  usage is retained at partial availability and observation truncation is exposed separately as
  `observation.observationTruncated` on the terminal record, apart from the observation outcome
  and delivery outcome. The gateway's own `maxResponseBytes` transport bound stays distinct and
  enforced. Clean downstream terminal framing requires verified provider completion (`[DONE]` for
  DeepSeek and OpenAI Chat Completions, or the named `response.completed` event for OpenAI
  Responses): a valid stream with that completion observed after the observation budget delivers
  all bytes with a terminal chunk and outcome `success` with `upstreamCompleted` true; a hard
  pending-event breach writes only the accepted framed prefix and closes with no terminal chunk;
  and a clean upstream HTTP end without verified provider completion after the observation budget
  runs out records outcome `truncated`, `observationTruncated` true, `upstreamCompleted` false
  and delivery `failed` with no terminal chunk. Each streaming exchange, including a pre-commit
  streaming failure, invokes `onExchange` exactly once with a payload-free terminal record
  carrying a local exchange id, the single `Llm.Lifecycle.Observation` from the direct client,
  `upstreamCompleted` (true only when the client settled success on verified provider completion)
  and a separate downstream delivery outcome (`preCommitError`, `notRun`, `delivered`,
  `closedEarly`, `limitBreach`, `failed`, `deadline`). Each dispatched finite attempt — success,
  provider/upstream error or timeout — likewise invokes `onExchange` exactly once with a
  payload-free terminal record carrying a local exchange id, the single
  `Llm.Lifecycle.Observation` from the direct client, `upstreamCompleted` (true only on a finite
  success classification) and delivery `responseUnconfirmed`, because the finite exchange
  returns its result or sanitised error to the route for downstream writing and the server cannot
  confirm that the downstream client received it. Capacity refusal, spawn failure and admission,
  credential or other pre-dispatch refusal emit no record and make no provider call. Every
  dispatched exchange releases its permit once and emits one terminal record; streaming delivery
  values and behavior are unchanged. Upstream completion and downstream delivery are
  distinguished, usage facts from that single observation are retained on early-close, limit and
  deadline paths, and no second provider observation or attempt is made.
- Handler-to-producer handoff is owned per exchange by `Handoff.HandoffOwner`. Before dispatch a
  handler reserves a bounded pending slot (`maxPendingHandoffs`, validated nonzero) and deposits
  the opened exchange under an independent expiry measured from deposit (`handoffDeadlineMs`,
  validated nonzero); the producer claims it atomically at most once. Each pending entry expires
  and is reaped independently with its own exchange, permit and record, so a failed head write
  for one connection never reaps an unrelated concurrent exchange, and a late claim fails visibly
  without a terminal chunk, a second read or a double release. No shared sweep is used, and the
  pinned `onBodyFailure` callback, which carries no exchange identity, is a no-op. Route stop
  stops admission and settles every admitted finite and streaming exchange through the runner's
  bounded shutdown path, returning an explicit incomplete-drain diagnostic when the configured
  `shutdownDeadlineMs` budget is insufficient.
- Exchange lanes are bounded and own fixed carrier sets. The gateway runner owns one dedicated
  upstream carrier executor (`LeanIn.Runtime.Executor 256` with one carrier) shared by every
  exchange on the route, distinct from the route's fixed server carrier group (`Route.start`
  creates a metered `Executor 256` over its configured `carriers` count, default one); no
  per-exchange OS thread is allocated, and carrier thread count and identities stay fixed across
  concurrent and sequential exchanges. Admission is bounded by `maxInFlight` permits (default 4)
  and `maxPendingHandoffs` pending handoff entries (default 4); a full or stopped runner refuses
  before any credential lookup or provider dispatch. Shutdown drains under `shutdownDeadlineMs`
  (default 5000), and the direct client's `drainDeadlineMs` (default 5000) is an upper bound: the
  runner's `effectiveClientDrainDeadlineMs` passes
  `min drainDeadlineMs (if shutdownDeadlineMs <= 1 then 0 else max 1 (shutdownDeadlineMs / 4))`,
  so cancellation cleanup settles within the shutdown window.
- The delivery pump performs at most one upstream pull per completed downstream write: it pulls
  one chunk, awaits the downstream sink `write` to complete, and only then pulls the next. The
  server's per-stream `ResponseSink` is a single-producer capacity-1 job queue whose `.full` and
  `.busy` results are reported as `.closed`; the gateway producer is its only submitter and
  awaits each sink operation before submitting the next, so no competing submitter can turn a
  full job into closure. Downstream closure is observed from the producer's sink results and the
  server's owner-lane peer-close cancellation. Cancellation and terminal observation recovery
  use their own one-shot `LeanIn.Task.Slot` submission and never share or await the body-data
  completion cell, so queued or pending body data cannot block cancellation. Cross-lane results
  are published through first-wins one-shot `LeanIn.Task.Slot`
  completion cells with no bounded capacity, so a result cannot be dropped or blocked when another
  delivery is in flight. Shutdown stops admission, cancels every admitted exchange through the
  control path, drains and settles them within `shutdownDeadlineMs`, then stops and joins the
  runner carriers; a settlement is first-wins (one cleanup, one permit release, one terminal
  record, one upstream cancel/close attempt), a repeat shutdown is a no-op, and an expired budget
  returns an explicit incomplete-drain report naming the remaining count and exchange ids rather
  than hanging. `Exchange.Runner.shutdown` returns that `Exchange.ShutdownReport` (`complete`,
  `remaining`, `diagnostic`), and read-only runner and server observations expose the remaining
  ids, incomplete count, last report and fixed carrier thread counts and ids.
- Observable settlement is not physical kernel I/O interruption. Settlement fixes the first-wins
  observation outcome, runs the single cleanup, releases the permit once, emits the single
  terminal record and attempts to cancel or close the upstream. It does not recall a native write
  already accepted by the loop, discard bytes already in kernel or socket buffers or already
  delivered to the peer, or prove that a downstream client vanished before the streaming head; a
  deadline outcome is not proof of downstream cancellation, and the pre-head downstream disconnect
  deferral is retained.
- For one admitted streaming exchange the accounted user-space retention is bounded by the pinned
  constants and configured limits. The maximum upstream chunk `C` is 65536 bytes: both
  `TransportLeanin.Client.Standalone.Config.recvChunkSize` and
  `TransportLeanin.Client.ConnectionConfig.recvChunkSize` default to 65536, and the plain TCP
  carrier also reads at most 65536 bytes per call. An in-flight downstream sink write carries the
  chunk bytes plus HTTP chunk framing: for 65536 bytes the lowercase hexadecimal size line is
  `10000` (5 bytes) followed by CRLF after the size line (2 bytes), then the 65536 data bytes,
  then the 2-byte data CRLF, so the framed write totals
  `65536 + 5 + 2 + 2 = 65545` bytes (65543 before the data CRLF). The hard pending-event
  accumulator is bounded by `streamLimits.maxPendingEventBytes`
  (default 1048576) and is checked before buffering. The sum of those three bounds for one
  admitted streaming exchange is 65536 + 1048576 + 65545 = 1179657 bytes, while the connection may
  separately retain a next-request head buffer of up to `Http.Wire.Limits.maxHeadBytes` (default
  1048576) during the open response. Distinct from these, the request-body bound is
  `requestLimits.maxBodyBytes` (default 1048576), finite response assembly and the transport body
  bound are `maxResponseBytes` (default 1048576), and `streamLimits.maxResponseBytes` is
  observation-only with default unbounded (`none`). This is not a byte-exact bound over the HTTP
  client's read-ahead, the transport's internal pending queues and buffers, TLS library (OpenSSL)
  input/output copies, the server's libuv write queues, or kernel socket buffers; those lie
  outside the application pump and are not bounded by one pull per completed downstream write.
- Pre-head downstream disconnect detection is an accepted deferral: there is no speculative
  `200`, no competing socket read and no server fork. The absolute exchange deadline starts
  before permit queueing and bounds connect, TLS, head wait and body; a timeout is a deadline
  outcome and is not proof that the downstream client cancelled. After a streaming head is
  committed, a downstream close cancels the upstream exchange promptly, and blocked writes stay
  bounded by the pinned response sink's backpressure and connection closure. The root `Llm` core
  and `packages/client-leanin` keep no HTTP-server or gateway dependency.
- `tests/client/`: the direct-client executed check area: `tests/client/run.sh` and
  `packages/client-leanin/check/ClientCheck.lean` drive the public client and exchange handle over
  loopback TLS against the scripted Bun stub `tests/client/stub.bun.js`, with runtime-generated
  certificates in a temporary directory outside the repository. Synthetic fixtures under
  `tests/client/fixtures/` cover DeepSeek requests and responses; under
  `tests/client/fixtures/openai/`, OpenAI Chat requests (`finite.json`, `stream.json`,
  `routing_override.json`, `unknown_model.json`) and finite/error/tool/usage/malformed JSON
  responses and synthetic SSE streams; and under
  `tests/client/fixtures/openai_responses/`, OpenAI Responses requests (`finite.json`,
  `stream.json`, `unknown_model.json`, `routing_override.json`) and response bytes
  (`finite.json`, `finite_no_usage.json`, `finite_tool_call.json`,
  `finite_error_object.json`, `finite_empty_object.json`, `finite_invalid.json`, `error.json`,
  `stream_usage.sse`, `stream_tool_usage.sse`, `stream_error.sse`, `stream_no_terminal.sse`,
  `stream_observation_cap.sse`, `stream_pending_limit.sse`). Scenarios cover unchanged DeepSeek
  behavior, OpenAI Chat Completions dispatch, prepared upstream path `/v1/chat/completions`,
  provider-selected headers and credential, finite and streaming observations, TLS trust and
  refusal, cancellation/deadline/cleanup, one upstream POST and credential, admission, planning
  and unknown-provider refusal, plus 24 OpenAI Responses scenarios covering finite and streaming
  dispatch over `/v1/responses` (`openai-responses-finite`, `openai-responses-stream`),
  credential/admission/planning refusals, finite classification, streaming
  tool/usage/error/no-terminal/observation-cap/pending-limit observation, TLS refusal,
  cancellation, early scope exit, deadline race, one-POST and single-cleanup behavior; optional
  scenario names focus the run and no arguments runs every scenario plus the compiler-resolved
  import-closure check. Pinned client behavior contracts live under
  `tests/client/contracts/` (`CL1`..`CL26`), including `CL20`
  OpenAI Chat dispatch and prepared upstream, `CL21` OpenAI credential boundary, `CL22` OpenAI
  terminal observation boundary, `CL24` OpenAI Responses dispatch and prepared upstream, `CL25`
  OpenAI Responses credential/admission/planning refusal boundary and `CL26` OpenAI Responses
  terminal observation/TLS/cancellation/deadline/cleanup/one-POST boundary.
- `tests/gateway/`: the gateway executed check area: `tests/gateway/run.sh` builds the gateway
  package's check executables, generates ephemeral loopback TLS certificates in a temporary
  directory outside the repository, starts the scripted Bun HTTPS upstream stub
  (`tests/gateway/upstream-stub.bun.js`) on loopback, drives raw loopback HTTP/1.1 requests
  (including two concurrent streaming connections through `tests/gateway/stream-peer.bun.js`),
  and runs the compiler-resolved import-closure check. Optional scenario or group names focus
  the run: the `streaming` group runs the thirteen streaming scenarios (finite/streaming parity,
  tool fragments, sanitised pre-commit errors, sibling isolation, late claim, pending-event
  limit, observation pending limit (`stream-observation-pending-limit`), observation clean-EOF
  unverified completion (`stream-observation-eof-unverified`), response bound, early close,
  upstream/downstream distinction, deadline races and owner expiry (`owner-expiry`)), the
  `finite` group runs the five finite-exchange record scenarios (`finite-record-success`,
  `finite-record-provider-error`, `finite-record-timeout`, `finite-record-no-dispatch`,
  `finite-record-mixed`), the `runtime` group runs the eleven lane, cancellation, stall and
  shutdown scenarios (`lane-capacity-ownership`, `cross-lane-capacity`, `cancel-queued-data`,
  `stall-after-chunk`, `stall-waiting-headers`, `stall-downstream-writes`, `stall-cancelled`,
  `bounded-shutdown`, `bounded-shutdown-report`, `bounded-shutdown-incomplete`,
  `shutdown-data-capacity`), the `openai` group runs the forty OpenAI scenarios (the 23 admission
  and finite dispatch scenarios, the six streaming scenarios and the eleven runtime scenarios
  including `openai-handoff` and `openai-shutdown-incomplete`), the `openai-streaming` group runs
  the six OpenAI streaming scenarios (`openai-stream-parity`, `openai-stream-tool-usage`,
  `openai-stream-no-completion`, `openai-stream-pending-limit`,
  `openai-stream-observation-truncated`, `openai-stream-precommit-errors`), the
  `openai-runtime` group runs the eleven OpenAI deadline, capacity, handoff, early-close, sibling,
  shutdown and record scenarios, the `openai-responses` group runs all forty-two OpenAI Responses
  scenarios (the 23 admission and finite dispatch scenarios, the nine streaming scenarios and the
  ten runtime scenarios), the `openai-responses-streaming` group runs the nine OpenAI Responses
  streaming scenarios (`openai-responses-stream-parity`,
  `openai-responses-stream-tool-usage`, `openai-responses-stream-error`,
  `openai-responses-stream-failed`, `openai-responses-stream-incomplete`,
  `openai-responses-stream-no-completion`, `openai-responses-stream-pending-limit`,
  `openai-responses-stream-observation-truncated` and
  `openai-responses-stream-precommit-errors`), the `openai-responses-runtime` group runs the ten
  OpenAI Responses deadline, capacity, handoff, early-close, sibling, shutdown and record
  scenarios (`openai-responses-deadline`, `openai-responses-capacity`,
  `openai-responses-handoff`, `openai-responses-stream-late-claim`,
  `openai-responses-stream-early-close`, `openai-responses-stream-sibling`,
  `openai-responses-shutdown`, `openai-responses-shutdown-incomplete`,
  `openai-responses-finite-records` and `openai-responses-stream-records`), and `closure` runs
  only the closure check. Synthetic OpenAI request fixtures (`openai_success_chat.json`,
  `openai_stream_chat.json`, `openai_stream_chat_sibling.json`) and response fixtures
  (`openai_success.json`, `openai_provider_error*.json`, `openai_stream_success.sse`,
  `openai_stream_tool_usage.sse`, `openai_stream_no_completion.sse`,
  `openai_stream_limit_pending.sse`, `openai_stream_hold.sse`), and synthetic OpenAI Responses
  request fixtures (`openai_responses_finite.json`, `openai_responses_unknown.json`,
  `openai_responses_rewrite.json`, `openai_responses_routing_override.json`,
  `openai_responses_privileged_mode.json`, `openai_responses_invalid_input.json`,
  `openai_responses_stream.json`, `openai_responses_stream_unknown.json`,
  `openai_responses_stream_sibling.json`) and response fixtures
  (`openai_responses_finite.json`, `openai_responses_finite_no_usage.json`,
  `openai_responses_finite_tool_call.json`, `openai_responses_provider_error*.json`,
  `openai_responses_malformed.json`, `openai_responses_stream_success.sse`,
  `openai_responses_stream_tool_usage.sse`, `openai_responses_stream_error.sse`,
  `openai_responses_stream_failed.sse`, `openai_responses_stream_incomplete.sse`,
  `openai_responses_stream_no_terminal.sse`, `openai_responses_stream_limit_pending.sse`,
  `openai_responses_stream_observation_limit.sse`, `openai_responses_stream_hold.sse`) live
  under `tests/gateway/fixtures/requests` and `tests/gateway/fixtures/responses`. The pinned
  behavior contracts live under `tests/gateway/contracts/`, including
  `gateway-runtime.contract.md`, `gateway-shutdown.contract.md`, the OpenAI contracts `GO1`,
  `GO2` and `GO3` (with its revised `openai-unimplemented-targets` row accepting
  `/openai/v1/responses` while refusing the remaining unimplemented targets), and the OpenAI
  Responses contracts `GO4`, `GO5` and `GO6`. The core guard in
  `tests/core/scenarios/openai_chat_check.lean` scans gateway library sources
  (`LlmGatewayLeanin.lean` and `LlmGatewayLeanin/**/*.lean`, excluding `check/` and
  `lakefile.lean`) for the case-insensitive still-unimplemented-provider tokens `anthropic` and
  `azure`.
- `tests/`: executed checks by area (`tests/core`, `tests/client`, `tests/gateway`,
  `tests/handoff`). Run one area with
  `nix develop "path:$PWD" -c bash tests/<area>/run.sh`, or the full gate with
  `nix develop "path:$PWD" -c bash tests/gate/run.sh`. The gateway area runs with
  `nix develop "path:$PWD" -c bash tests/gateway/run.sh`.
- `tests/gate/run.sh`: builds the root library and runs each discovered `tests/*/run.sh` area
  except itself.
