# Repository test decisions

## Toolchain

- The Lean toolchain is pinned to Lean 4.35.0 (`lean-toolchain`) and supplied by the Nix dev shell
  (`flake.nix`). Run every command that needs the toolchain through the flake, never an activated
  shell: `nix develop "path:$PWD" -c lake build`.
- The same dev shell supplies `cc`, OpenSSL's headers and libraries, libuv's headers and libraries,
  and Bun for scripted native-client and upstream-stub checks.
- `nix develop "path:$PWD" -c lake build` builds the root `Llm` library, the default target: the
  root module `Llm` plus every module under `Llm/` picked up by the glob. Tests and every package
  under `packages/` are outside that target unless built by name.
- `lake build` is compilation evidence: the package loads and its modules elaborate. It is not
  evidence that an exchange, a stream, a gateway route or a telemetry path behaves as claimed.
- `packages/gateway-leanin` builds outside the root default target. Its library and check
  executables (`gateway-check` and `gateway-import-closure-check`) are built by name through
  `nix develop "path:$PWD" -c bash tests/gateway/run.sh`; run that area from the repository root
  inside the pinned dev shell. The gateway area needs the dev shell's `cc`, OpenSSL headers and
  libraries, libuv headers and libraries, and Bun.
- `nix flake check` checks the flake's outputs and treefmt formatting on a clean tree. It builds
  no library and proves no behavior.

## Layout

- `Llm.lean`, `Llm/`: the pure core (provider-neutral exchange model, provider and wire-protocol
  modules, observation, pricing inputs, errors and lifecycle transitions). It implements DeepSeek
  and OpenAI Chat Completions (OpenAI Chat request admission, deployment planning,
  provider-prepared upstream request, finite-response classification and streaming
  observation), and OpenAI Responses request admission, deployment planning, provider-prepared
  upstream request (`/v1/responses`), finite-response classification
  (`Llm.OpenAI.Responses.Finite`) and streaming observation with usage extraction
  (`Llm/OpenAI/Responses/Observe.lean`, namespace `Llm.OpenAI.Responses`), with named SSE
  `event:` names authoritative, terminal and error events `response.completed`,
  `response.failed`, `response.incomplete` and `error`, text and tool item delta accumulation by
  output index, model/status/usage extraction with missing distinct from known zero, and hard
  pending-event and observation-only response limits preserving the accepted prefix and
  retained facts. Anthropic Messages request admission (provider wire name `anthropic`,
  operation `messages`, strict bounded JSON with non-empty `model` and `messages`, required
  positive integer `max_tokens` and optional boolean `stream`, routing/authority and
  privileged-mode refusals, preserved native bytes, and refusal of native headers,
  unsupported operations and unknown providers before parsing), deployment planning over the
  validated registry (`apiVersion` required as `anthropic-version`, optional
  `Deployment.betaVersion` as `anthropic-beta`), provider-prepared upstream requests
  (`POST /v1/messages` with the ordered `Host`, `x-api-key` raw credential, `anthropic-version`,
  optional `anthropic-beta`, `Content-Type`, `Content-Length` and mode `Accept` allowlist and
  sealed body bytes unchanged) and finite-response classification (`Llm.Anthropic.Finite`,
  namespace `Llm.Anthropic`: non-200 status-only provider error, 200 top-level `error` object
  bounded code-or-type provider error, success requiring `type: "message"` and a non-empty
  `content` array of objects with a recognized `text` or `tool_use` block, raw `stop_reason`, usage
  with cache read/write tokens and missing distinct from known zero, malformed bodies) are
  implemented in the pure core. Anthropic Messages streaming observation, direct client
  dispatch and gateway routes remain unimplemented; Azure remains counterexample-only. The
  direct client supports DeepSeek Chat Completions, OpenAI Chat Completions and OpenAI
  Responses finite and streaming exchanges through operation-aware provider dispatch on the
  core admission, deployment planning, provider-prepared upstream request
  (`/v1/responses` for Responses), finite-response classification
  (`Llm.OpenAI.Responses.Finite`) and streaming observation
  (`Llm.OpenAI.Responses.Observe`), looking up each provider's credential once from its
  provider-selected store (the OpenAI store for both OpenAI Chat and Responses). The gateway
  serves DeepSeek Chat Completions, OpenAI Chat Completions and OpenAI Responses over the exact
  ingress targets `POST /deepseek/v1/chat/completions`, `POST /openai/v1/chat/completions` and
  `POST /openai/v1/responses` while adding no Anthropic Messages or Azure route. It imports no
  LeanIn, HTTP transport, server or telemetry package.
- `packages/`: separate Lake packages for runtime composition and optional integrations, added as
  their interfaces are decided. `packages/client-leanin` is the direct LeanIn client package
  (`LlmClientLeanin`), pinned to LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0`; it dispatches
  DeepSeek Chat Completions, OpenAI Chat Completions and OpenAI Responses finite and streaming
  exchanges through operation-aware provider dispatch on the core's admission, deployment
  planning, provider-prepared upstream request (`/v1/responses` for Responses), finite
  classification (`Llm.OpenAI.Responses.Finite`) and streaming observation
  (`Llm.OpenAI.Responses.Observe`), looks up each provider's credential from its
  provider-selected store once at dispatch (`ClientConfig.credentialStore` for DeepSeek,
  defaulted `ClientConfig.openAICredentialStore` for both OpenAI Chat and OpenAI Responses),
  refuses unknown providers at admission, and keeps no HTTP-server, gateway or telemetry
  dependency. Responses exchanges share the loopback TLS verification, cancellation, deadline,
  single cleanup release, one-POST-per-attempt behavior and one cached terminal observation
  through the same shared exchange machinery. `packages/gateway-leanin` is the loopback
  HTTP/1.1 gateway package (`LlmGatewayLeanin`), pinned to LeanIn `v0.37.0` and `sc-http-lean`
  `v0.37.0` `http-server-leanin` with no OpenTelemetry requirement. It serves finite and
  streaming (`"stream": true`, native SSE over server-owned chunked framing) DeepSeek Chat
  Completions, OpenAI Chat Completions and OpenAI Responses requests over the exact ingress
  targets `POST /deepseek/v1/chat/completions`, `POST /openai/v1/chat/completions` and
  `POST /openai/v1/responses`: exact-target provider and operation dispatch selects the provider
  and operation, static bearer authentication precedes any body byte, allowlisted ingress
  headers and media type, bounded native body, provider-dispatched core admission and one
  explicit deployment keyed by `(provider, operation, requestedModel)` whose requested and
  upstream models match apply to all three, each provider resolves its credential from its own
  store (`GatewayConfig.credentialStore` for DeepSeek, defaulted `openAICredentialStore` shared
  by OpenAI Chat and OpenAI Responses, with missing/refused/throwing lookups returning
  `provider_credential_failed`) with no cross-store lookup, and one direct-client exchange is
  performed per admitted request with per-exchange handoff ownership and a payload-free observer
  for streaming exchanges and dispatched finite exchange attempts (finite delivery
  `responseUnconfirmed`). Both providers share the limits, headers, error envelopes, handoff,
  terminal records and instrumentation; non-200 provider errors are classified by operation,
  with OpenAI Responses finite bodies parsed through
  `Llm.OpenAI.Responses.parseFiniteSnapshot` and bounded `Llm.OpenAI.errorCodeOrType`. No
  Anthropic Messages or Azure route is accepted: every other target, including bare
  `/v1/responses`, query or trailing-slash variants, and Anthropic or Azure paths, is refused
  with `route_not_found` with no credential lookup or provider call; the root core and
  `packages/client-leanin` keep no HTTP-server or gateway dependency.
- `tests/`: executed behavior checks, kept outside the default library target. `tests/client`
  holds the direct-client checks driven by `tests/client/run.sh` against the scripted Bun
  loopback TLS stub `tests/client/stub.bun.js`, with synthetic DeepSeek fixtures under
  `tests/client/fixtures/`, synthetic OpenAI Chat fixtures under
  `tests/client/fixtures/openai/` and synthetic OpenAI Responses fixtures under
  `tests/client/fixtures/openai_responses/`
  (`requests/{finite,stream,unknown_model,routing_override}.json` and response fixtures under
  `responses/`); scenarios cover DeepSeek Chat Completions, OpenAI Chat Completions and the 24
  OpenAI Responses scenarios (finite and streaming exchanges, observations, TLS trust and
  refusal, cancellation/deadline/cleanup, one upstream POST and credential, admission, planning
  and unknown-provider refusal), with optional scenario names and a default run including the
  compiler-resolved import-closure check; pinned client behavior contracts live under
  `tests/client/contracts/` (`CL1`..`CL26`), including `CL20` OpenAI Chat dispatch and
  prepared upstream, `CL21` OpenAI credential boundary, `CL22` OpenAI terminal observation
  boundary, `CL24` OpenAI Responses dispatch and prepared upstream, `CL25` OpenAI Responses
  credential/admission/planning refusal boundary and `CL26` OpenAI Responses terminal
  observation/TLS/cancellation/deadline/cleanup/one-POST boundary. `tests/gateway`
  holds the gateway checks, their synthetic fixtures, the scripted Bun HTTPS upstream stub
  `tests/gateway/upstream-stub.bun.js` and the raw concurrent streaming peer
  `tests/gateway/stream-peer.bun.js`; `tests/gateway/run.sh` generates ephemeral loopback TLS
  certificates in a temporary directory outside the repository, starts the stub on loopback, runs
  `gateway-check` and `gateway-import-closure-check`, and accepts optional scenario or group names
  (`streaming` selects the thirteen streaming scenarios, including
  `stream-observation-pending-limit`, `stream-observation-eof-unverified` and
  `owner-expiry`; `finite` selects the five finite-exchange record scenarios
  `finite-record-success`, `finite-record-provider-error`, `finite-record-timeout`,
  `finite-record-no-dispatch` and `finite-record-mixed`; `runtime` selects the eleven lane,
  cancellation, stall and shutdown scenarios `lane-capacity-ownership`, `cross-lane-capacity`,
  `cancel-queued-data`, `stall-after-chunk`, `stall-waiting-headers`,
  `stall-downstream-writes`, `stall-cancelled`, `bounded-shutdown`, `bounded-shutdown-report`,
  `bounded-shutdown-incomplete` and `shutdown-data-capacity`; `openai` selects the forty OpenAI
  scenarios combining the 23 admission and finite dispatch scenarios, the six streaming scenarios
  and the eleven runtime scenarios including `openai-handoff` and `openai-shutdown-incomplete`;
  `openai-streaming` selects the six OpenAI streaming scenarios `openai-stream-parity`,
  `openai-stream-tool-usage`, `openai-stream-no-completion`, `openai-stream-pending-limit`,
  `openai-stream-observation-truncated` and `openai-stream-precommit-errors`; `openai-runtime`
  selects the eleven OpenAI deadline, capacity, handoff, early-close, sibling, shutdown and
  record scenarios `openai-unimplemented-targets`, `openai-deadline`, `openai-capacity`,
  `openai-handoff`, `openai-stream-late-claim`, `openai-stream-early-close`,
  `openai-stream-sibling`, `openai-shutdown`, `openai-shutdown-incomplete`,
  `openai-finite-records` and `openai-stream-records`; `openai-responses` selects all
  forty-two OpenAI Responses scenarios combining the 23 admission and finite dispatch scenarios,
  the nine streaming scenarios and the ten runtime scenarios; `openai-responses-streaming`
  selects the nine OpenAI Responses streaming scenarios `openai-responses-stream-parity`,
  `openai-responses-stream-tool-usage`, `openai-responses-stream-error`,
  `openai-responses-stream-failed`, `openai-responses-stream-incomplete`,
  `openai-responses-stream-no-completion`, `openai-responses-stream-pending-limit`,
  `openai-responses-stream-observation-truncated` and
  `openai-responses-stream-precommit-errors`; `openai-responses-runtime` selects the ten OpenAI
  Responses deadline, capacity, handoff, early-close, sibling, shutdown and record scenarios
  `openai-responses-deadline`, `openai-responses-capacity`, `openai-responses-handoff`,
  `openai-responses-stream-late-claim`, `openai-responses-stream-early-close`,
  `openai-responses-stream-sibling`, `openai-responses-shutdown`,
  `openai-responses-shutdown-incomplete`, `openai-responses-finite-records` and
  `openai-responses-stream-records`; `closure` runs only the closure check).
  Pinned gateway behavior contracts live under `tests/gateway/contracts/`, including
  `gateway-runtime.contract.md`, `gateway-shutdown.contract.md`, the OpenAI contracts `GO1`,
  `GO2` and `GO3` (with its revised `openai-unimplemented-targets` row accepting
  `/openai/v1/responses` while refusing the remaining unimplemented targets), and the OpenAI
  Responses contracts `GO4`, `GO5` and `GO6`. The core guard in
  `tests/core/scenarios/openai_chat_check.lean` scans gateway library sources
  (`LlmGatewayLeanin.lean` and `LlmGatewayLeanin/**/*.lean`, excluding `check/` and
  `lakefile.lean`) for the case-insensitive still-unimplemented-provider tokens `anthropic` and
  `azure`.
- Gateway runtime bounds and shutdown semantics:
  - The runner owns one dedicated upstream carrier executor (`LeanIn.Runtime.Executor 256` with
    one carrier) shared across all exchanges and distinct from the route's fixed server carrier
    group (`Route.start` creates a metered `Executor 256` over its configured `carriers` count,
    default one). No per-exchange OS thread is allocated; carrier count and thread ids stay fixed
    across concurrent and sequential exchanges. Admission is bounded by `maxInFlight` permits
    (default 4) and `maxPendingHandoffs` pending handoff entries (default 4); a full or stopped
    runner refuses before credential lookup or provider dispatch. Shutdown is bounded by
    `shutdownDeadlineMs` (default 5000); the direct client's `drainDeadlineMs` (default 5000) is an
    upper bound, and the runner's `effectiveClientDrainDeadlineMs` passes
    `min drainDeadlineMs (if shutdownDeadlineMs <= 1 then 0 else max 1 (shutdownDeadlineMs / 4))`
    so cleanup settles within the shutdown window.
  - The delivery pump pulls at most one upstream chunk per completed downstream write: it pulls
    one chunk, awaits the downstream sink `write`, then pulls the next. The server's per-stream
    `ResponseSink` is a single-producer capacity-1 job queue whose `.full` and `.busy` results are
    reported as `.closed`; the gateway producer is its only submitter and awaits each sink
    operation before submitting the next, so no competing submitter can turn a full job into
    closure. Downstream closure is observed from the producer's sink results and the server's
    owner-lane peer-close cancellation. Cancellation and terminal observation recovery use their
    own one-shot `LeanIn.Task.Slot` submission and never share or await the body-data completion
    cell, so queued or pending body data cannot block cancellation. Cross-lane results use
    first-wins one-shot `LeanIn.Task.Slot` completion cells
    with no bounded capacity, so a result cannot be dropped or blocked when capacity is full.
    Shutdown stops admission, cancels every admitted exchange through the control path, drains and
    settles within `shutdownDeadlineMs`, then stops and joins the runner carriers. Settlement is
    first-wins: one cleanup, one permit release, one terminal record and one upstream cancel/close
    attempt; a repeat shutdown is a no-op, and an expired budget returns an explicit
    incomplete-drain report naming the remaining count and exchange ids rather than hanging.
  - Observable settlement is not physical kernel I/O interruption. It fixes the first-wins
    observation outcome, runs the single cleanup, releases the permit once, emits the single
    terminal record and attempts to cancel or close the upstream; it does not recall a native
    write already accepted by the loop, discard bytes already in kernel or socket buffers or
    delivered to the peer, or prove a downstream client vanished before the streaming head. A
    deadline outcome is not proof of downstream cancellation, and the pre-head downstream
    disconnect deferral is retained.
  - The accounted user-space retained-byte bound for one admitted streaming exchange uses maximum
    upstream chunk `C = 65536`: `TransportLeanin.Client.Standalone.Config.recvChunkSize` and
    `TransportLeanin.Client.ConnectionConfig.recvChunkSize` both default to 65536, and the plain
    TCP carrier reads at most 65536 bytes per call. One in-flight downstream sink write carries the
    chunk bytes plus HTTP chunk framing: for 65536 bytes the lowercase hexadecimal size line is
    `10000` (5 bytes) followed by CRLF after the size line (2 bytes), then the 65536 data bytes,
    then the 2-byte data CRLF, so the framed write totals
    `65536 + 5 + 2 + 2 = 65545` bytes (65543 before the data CRLF). The hard pending-event
    accumulator is bounded by `streamLimits.maxPendingEventBytes` (default 1048576),
    checked before buffering. The summed bound is 65536 + 1048576 + 65545 = 1179657 bytes, plus the
    connection's separately retained next-request head buffer of up to
    `Http.Wire.Limits.maxHeadBytes` (default 1048576) while the response is open. Separate bounds
    are `requestLimits.maxBodyBytes` (default 1048576) for the native request body,
    `maxResponseBytes` (default 1048576) for finite response assembly and the transport body
    bound, and observation-only `streamLimits.maxResponseBytes` with default unbounded (`none`).
    This bound does not cover HTTP client read-ahead, transport internal pending queues and
    buffers, TLS library (OpenSSL) input/output copies, server libuv write queues, or kernel
    socket buffers, and is not a byte-exact bound over them.
- Gateway streaming and finite-record scenarios are deterministic loopback checks: stub scenario
  selection, body gates, held sockets and mid-body resets are driven by files in a temporary
  sync directory, no real provider, network or model is contacted, and configured exchange and
  handoff deadlines are short test values with bounded observation and record waits rather than
  wall-clock correctness thresholds. Absence assertions for terminal chunks, forbidden headers,
  provider markers and finite records carry affirmative detector controls in the same run.

## Fixtures

- Provider fixtures are hand-written, not captured transcripts. Use synthetic model names, tool
  names and payloads.
- Never commit a credential, token, connection string, full provider URL, customer payload or
  captured exchange carrying any of them.
- Provider counterexample fixtures under `tests/fixtures/providers/` are hand-written synthetic
  files grouped by provider convention (`openai_chat/`, `openai_responses/`,
  `anthropic_messages/`, `azure/`): each group holds `options.txt`, `request.json` and a small
  synthetic `.sse` stream; `openai_chat/` also holds the streaming observation fixtures
  `stream_text_tool_deltas.sse`, `stream_missing_usage.sse` and `stream_usage_zeros.sse`,
  `openai_responses/` also holds the six streaming observation fixtures
  `stream_text_tool_deltas.sse`, `stream_missing_usage.sse`, `stream_usage_zeros.sse`,
  `stream_failed_error.sse`, `stream_incomplete.sse` and `stream_no_terminal.sse`, and
  `anthropic_messages/` also holds the four finite response fixtures `response_text.json`,
  `response_tool_use.json`, `response_missing_usage.json` and `response_error.json`. The
  pure core check `tests/core/scenarios/provider_wire_check.lean`
  exercises the counterexample streams through the shared SSE scanner and observer framing,
  generic upstream assembly and admission refusals, covering named SSE
  events with no unnamed data event, streams without `[DONE]`, completion in named terminal
  events, usage in first/last/intermediate frames, and provider options/deployment/query
  selection outside the JSON body. The `openai_chat/` streaming observation fixtures are
  exercised by `tests/core/scenarios/openai_stream_check.lean` and pinned by contracts `C17a`
  and `C17b`; the `openai_responses/` streaming observation fixtures are exercised by
  `tests/core/scenarios/openai_responses_stream_check.lean` and pinned by contracts `C19a` and
  `C19b`; the `anthropic_messages/` fixtures are exercised by
  `tests/core/scenarios/anthropic_messages_check.lean` and pinned by contracts `C20a`,
  `C20b` and `C20c` (`tests/core/contracts/c20.contract.md`) alongside admission, planning
  and prepared upstream checks, and the whole provider fixture corpus is pinned for
  inventory, encoding and privacy by `C15a`. They implement no provider route or protocol
  beyond the pure-core surfaces; the pure core implements DeepSeek Chat Completions, OpenAI
  Chat Completions, OpenAI Responses and Anthropic Messages request admission, deployment
  planning, provider-prepared upstream requests and finite-response classification
  (`Llm.Anthropic.Finite`), with streaming observation for DeepSeek Chat Completions, OpenAI
  Chat Completions and OpenAI Responses (`Llm.OpenAI.Responses.Observe`), while Anthropic
  Messages streaming observation and Azure remain counterexample-only; the direct client
  supports OpenAI Responses exchanges through that pure-core surface, and the gateway serves
  OpenAI Responses requests over `POST /openai/v1/responses`. The `openai_responses/` group
  (`request.json`, `options.txt`, `stream_named_events.sse` plus the six streaming observation
  fixtures) is used for pure-core Responses admission and planning, while its named-event
  stream remains a shared-scanner counterexample for named events versus DeepSeek and OpenAI
  Chat `[DONE]` assumptions.
- Client fixtures are synthetic request and response data under `tests/client/fixtures`:
  DeepSeek request bodies under `requests/` (`finite.json`, `stream.json`) and response bytes
  under `responses/` (finite, no-usage, tool-call, error-object, malformed and streaming SSE
  fixtures); OpenAI Chat request bodies under `openai/requests/` (`finite.json`,
  `stream.json`, `routing_override.json`, `unknown_model.json`) with response bytes under
  `openai/responses/` (`finite.json`, `finite_no_usage.json`, `finite_tool_call.json`,
  `finite_error_object.json`, `finite_empty_object.json`, `finite_invalid.json`, `error.json`,
  `stream_usage.sse`, `stream_tool_usage.sse`, `stream_error.sse`); and OpenAI Responses
  request bodies under `openai_responses/requests/` (`finite.json`, `stream.json`,
  `unknown_model.json`, `routing_override.json`) with response bytes under
  `openai_responses/responses/` (`finite.json`, `finite_no_usage.json`,
  `finite_tool_call.json`, `finite_error_object.json`, `finite_empty_object.json`,
  `finite_invalid.json`, `error.json`, `stream_usage.sse`, `stream_tool_usage.sse`,
  `stream_error.sse`, `stream_no_terminal.sse`, `stream_observation_cap.sse`,
  `stream_pending_limit.sse`), using synthetic model names (`deepseek-chat`,
  `gpt-synthetic-chat`, `gpt-synthetic-responses`), synthetic credentials and payloads. Runtime
  TLS certificates, stub sync state, request records and recorded request bodies are created in
  a temporary directory outside the repository and removed on exit; never commit generated
  certificates, stub state or real provider responses. Pinned client behavior contracts live
  under `tests/client/contracts/` (`CL1`..`CL26`), including `CL20` OpenAI Chat dispatch and
  prepared upstream, `CL21` OpenAI credential boundary, `CL22` OpenAI terminal observation
  boundary, `CL24` OpenAI Responses dispatch and prepared upstream, `CL25` OpenAI Responses
  credential/admission/planning refusal boundary and `CL26` OpenAI Responses terminal
  observation/TLS/cancellation/deadline/cleanup/one-POST boundary.
- Gateway fixtures are synthetic request and response data under `tests/gateway/fixtures`: finite
  JSON responses, streaming request bodies (`stream_true.json`, `stream_true_reasoner.json`) and
  synthetic SSE response streams under `tests/gateway/fixtures/responses`
  (`stream_success.sse`, `stream_tool_fragments.sse`, `stream_usage.sse`, `stream_hold.sse`,
  `stream_limit_pending.sse`, `stream_limit_sibling.sse`, `stream_limit_observation.sse` (13
  ASCII bytes `data: 1234567`), `stream_no_completion.sse` (SSE stream without `[DONE]`) and
  `stream_observation_sibling.sse` (14 ASCII bytes `data: [DONE]\n\n`)), and synthetic OpenAI
  Chat request and response data with synthetic model `gpt-synthetic-gateway` and credential
  `sk-synthetic-gateway-openai-key`: request bodies `openai_success_chat.json`,
  `openai_stream_chat.json` and `openai_stream_chat_sibling.json`, finite responses
  `openai_success.json`, `openai_provider_error.json`, `openai_provider_error_type_only.json`,
  `openai_provider_error_bad_code.json` and `openai_provider_error_long_code.json`, and SSE
  responses `openai_stream_success.sse`, `openai_stream_tool_usage.sse`,
  `openai_stream_no_completion.sse`, `openai_stream_limit_pending.sse` and
  `openai_stream_hold.sse`, and synthetic OpenAI Responses request and response data with
  synthetic model `gpt-synthetic-responses` and credential `sk-synthetic-gateway-openai-key`:
  request bodies `openai_responses_finite.json`, `openai_responses_unknown.json`,
  `openai_responses_rewrite.json`, `openai_responses_routing_override.json`,
  `openai_responses_privileged_mode.json`, `openai_responses_invalid_input.json`,
  `openai_responses_stream.json`, `openai_responses_stream_unknown.json` and
  `openai_responses_stream_sibling.json`, finite responses `openai_responses_finite.json`,
  `openai_responses_finite_no_usage.json`, `openai_responses_finite_tool_call.json`,
  `openai_responses_provider_error.json`, `openai_responses_provider_error_type_only.json`,
  `openai_responses_provider_error_bad_code.json`,
  `openai_responses_provider_error_long_code.json` and `openai_responses_malformed.json`, and
  SSE responses `openai_responses_stream_success.sse`,
  `openai_responses_stream_tool_usage.sse`, `openai_responses_stream_error.sse`,
  `openai_responses_stream_failed.sse`, `openai_responses_stream_incomplete.sse`,
  `openai_responses_stream_no_terminal.sse`,
  `openai_responses_stream_limit_pending.sse`,
  `openai_responses_stream_observation_limit.sse` and
  `openai_responses_stream_hold.sse`, using synthetic bearer/provider credentials, model names
  and payloads. Runtime TLS certificates and
  upstream-stub state (scenario selector, sync gates, request records) are created in a
  temporary directory outside the repository and removed on exit; never commit generated
  certificates, stub state or real provider responses.
