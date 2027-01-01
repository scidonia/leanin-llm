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

- `Llm.lean`, `Llm/`: the dependency-free core library: strict DeepSeek request admission and
  deployment planning, bounded SSE observation, pure finite-response classification
  (`Llm.DeepSeek.Finite`), versioned pricing, first-wins exchange lifecycle and terminal
  observation. `Llm.Instrumentation` is the OpenTelemetry-independent lifecycle hook surface:
  closed payload-free facts and outcomes (`Surface`, `IngressOutcome`, `IngressFacts`,
  `IngressEndFacts`, `AttemptFacts`), distinct opaque caller-token handles (`IngressHandle`,
  `AttemptHandle`) threaded from start to the matching end, a `Hooks` record with four no-op
  default callbacks, and exception-contained `Hooks.runIngressStart`/`runIngressEnd`/
  `runAttemptStart`/`runAttemptEnd` helpers. Hook facts carry only validated enum values, a
  configured deployment id, a parent handle and the payload-free terminal `Observation`; no request
  or response content, URL, header, credential or exception text enters a hook, and the core
  imports no LeanIn, HTTP transport, server or telemetry package.
- `packages/client-leanin/`: the direct LeanIn client package (`LlmClientLeanin.Client`), pinned to
  LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0`. It exposes `Client.new`, `openExchange`, `runFinite`
  and `withExchange` over the core's opaque plan and prepared upstream request, with loopback TLS
  verification, per-exchange cancellation and deadlines, and no HTTP server, gateway or
  OpenTelemetry dependency. `ClientConfig.lifecycleHooks` (default `Llm.Instrumentation.Hooks.noop`,
  distinct from the scheduler runtime `hooks`) instruments the direct-client ingress and attempt
  boundaries: `openExchange` starts a client ingress at entry unless `ExchangeOptions.parentIngress`
  supplies a caller-owned handle (which suppresses the client ingress pair and becomes the attempt
  parent), a pre-dispatch error ends the owned ingress as `refused` with no attempt hooks, and the
  exchange's single first-wins settlement ends the attempt with the payload-free terminal
  observation and then the owned ingress once, carrying per-exchange handles across async tasks.
  Hook exceptions are contained and the no-op default leaves client behavior unchanged.
  `StreamLimits.maxPendingEventBytes` is a hard stream-exchange limit;
  `StreamLimits.maxResponseBytes` remains an observation-only bound over continued native delivery
  and transport body limits stay distinct.
- `packages/gateway-leanin/`: the loopback HTTP/1.1 gateway package (`LlmGatewayLeanin`), pinned to
  LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0` (`http-server-leanin`), built outside the root
  default target. It exposes `POST /deepseek/v1/chat/completions` on
  `http://127.0.0.1:<port>`: static bearer authentication before any body byte, an allowlisted
  ingress header set and media type, a bounded native request body preserved byte-for-byte,
  strict core admission and one explicit deployment whose requested and upstream models match, and
  one direct-client exchange per admitted request. A finite request relays the native finite
  response bytes with only positive-allowlisted headers (`Content-Type` and optional bounded
  `x-request-id`); provider error responses preserve a safe upstream status other than 401/403 and
  may also relay optional `x-request-id` and eligible-status (`429`/`503`) `Retry-After`. A
  request with `"stream": true` is served as a streaming HTTP/1.1 response: native DeepSeek SSE
  bytes from the upstream `200` head are forwarded unchanged through server-owned chunked
  framing, with only a validated `Content-Type` (`text/event-stream`, or an absent upstream
  content type defaulted to it) and optional bounded `x-request-id`; `Content-Length`,
  `Retry-After`, cookies, redirects, authentication challenges, routing and hop-by-hop headers
  are never copied. A clean upstream end writes the terminal chunk; a producer failure, limit
  breach or downstream early close leaves the stream without a fabricated terminal chunk or
  synthetic protocol event. Every refusal and pre-commit streaming failure returns a bounded
  sanitised provider-shaped finite error envelope with no streaming commitment and no provider
  body, URL, account detail or credential. No provider call occurs on any refusal, and provider
  credentials are resolved and sent only on the upstream leg.
- Gateway streaming configuration and records live in `GatewayConfig` and `Delivery`.
  `streamLimits.maxPendingEventBytes` is a hard stream-exchange limit: the exchange settles
  promptly on the offending byte, delivers only the valid prefix, retains earlier usage facts and
  releases upstream once. `streamLimits.maxResponseBytes` is observation-only: a response breach
  is recorded in the exchange observation while native delivery continues unabridged; the
  gateway's own `maxResponseBytes` transport bound stays distinct. Each streaming exchange,
  including a pre-commit streaming failure, invokes `onExchange` exactly once with a payload-free
  terminal record carrying a local exchange id, the single
  `Llm.Lifecycle.Observation` from the direct client, `upstreamCompleted` (true only when the
  client settled success on a clean protocol end) and a separate downstream delivery outcome
  (`preCommitError`, `notRun`, `delivered`, `closedEarly`, `limitBreach`, `failed`, `deadline`).
  Upstream completion and downstream delivery are distinguished, usage facts from that single
  observation are retained on early-close, limit and deadline paths, and no second provider
  observation or attempt is made.
- `packages/otel-leanin/`: the optional OpenTelemetry adapter package (`LlmOtel`), an independent
  Lake package with its own `lean-toolchain` (Lean 4.35.0) and committed `lake-manifest.json`,
  requiring the root `Llm` package by path `../..` and `«leanin-otel-api»` from
  `https://github.com/scidonia/leanin-otel.git` at tag `v0.4.0`, subdirectory `packages/api`
  (`leanin` is pinned to the revision that release materializes). It implements the core
  `Llm.Instrumentation.Hooks` surface over an application-supplied `Otel.Telemetry`; the root
  package, `packages/client-leanin` and `packages/gateway-leanin` carry no dependency on it.
  Build the package on its own from the repository root with
  `nix develop "path:$PWD" -c bash -c 'cd packages/otel-leanin && lake build'`. Its public surface
  is `LlmOtel.Config` (`httpSpansEnabled`, `modelLabels`, `queueCapacity`; `Config.create`
  validates every field and refuses invalid configuration with a fixed bounded message that
  echoes no configuration value, while `Config.default` is HTTP-span deduplication off, an empty
  model-label mapping and queue capacity 256), the minimal bounded `Otel.ExportQueue` constructor
  `LlmOtel.Queue.boundedExportQueue`, and `LlmOtel.Adapter` (`Adapter.create`, `Adapter.hooks`,
  `Adapter.stats`, `Adapter.flush`, `Adapter.shutdown`).
- Application wiring and adapter behavior: an application constructs an `Otel.Telemetry` value
  from its own tracer, logger and meter, installs its telemetry, then creates an adapter with
  `Adapter.create config telemetry` (the six usage counter instruments are created from
  `telemetry.meter` at creation time). It passes `Adapter.hooks` as the `lifecycleHooks` of the
  client (`ClientConfig`) or gateway (`GatewayConfig`) configuration. Applications install their
  own exporters and own `flush`/`shutdown` of their telemetry handles: `Adapter.flush` waits for
  accepted terminal-emission tasks and `Adapter.shutdown` (idempotent) drains and stops only the
  adapter's bounded terminal-emission queue worker, never flushing or shutting down the
  application's tracer, logger or meter. `Config.httpSpansEnabled` is the explicit HTTP-span
  deduplication switch: when `true` the adapter starts no ingress or attempt spans and returns
  default handles, while still recording terminal usage counters and structured logs without
  span context; when `false` (the default) it emits live `llm.ingress` server spans and child
  `llm.attempt` client spans correlated through the lifecycle handles. Enabling `httpSpansEnabled`
  when no HTTP server spans are emitted elsewhere loses span coverage. Terminal observations are
  enqueued on a bounded queue of `Config.queueCapacity` (default 256) without blocking the
  inference path: enqueue returns immediately, a full queue drops the task and increments
  `overflowDrops`, enqueue after shutdown increments `shutdownDrops`, and `Adapter.stats` reports
  the queue's `accepted`, `exportedRecords`, `failedRecords`, `overflowDrops`, `shutdownDrops`,
  pending and in-flight counts and worker state. Exceptions from tracer, logger, meter, span and
  queue consumer paths are contained on every hook and worker callback, so an adapter failure
  never fails an inference exchange. The package performs no exporter or collector I/O on the
  inference path and declares no exporter, collector or HTTP package dependency.
- Privacy and configuration rules: exported span attributes, span status messages, log attributes,
  log bodies and counter attributes carry only fixed attribute keys with closed-enum strings,
  booleans, validated deployment ids, configured model labels and natural-number values; every
  structured log body is the fixed string `llm attempt terminal`, span status messages stay empty,
  and no exception event is recorded. Raw request or response content, URLs, headers, credentials,
  arbitrary exception text, provider error code strings, refusal parameters, and raw caller or
  observed model strings are never read into any exported record. `Config.modelLabels` is the
  only source of model labels: keys are validated deployment ids (non-empty, at most 64
  characters in `[A-Za-z0-9._-]`, duplicates refused) and values are non-empty printable ASCII
  labels of at most 128 UTF-8 bytes; an absent, invalid or unmapped deployment id emits no model
  label. Six usage counters (`llm.usage.input_tokens`, `llm.usage.output_tokens`,
  `llm.usage.total_reported_tokens`, `llm.usage.cache_read_tokens`,
  `llm.usage.cache_write_tokens`, `llm.usage.reasoning_tokens`) increment only for known usage
  counts and only on owner-role observations; relay-role observations emit span and log terminal
  facts without token counter increments. Truncation, limit-breach and usage
  availability/completeness facts (`llm.outcome`, `llm.usage.availability`,
  `llm.trailing_usage`, `llm.sse_events`, `llm.response_bytes`) are exported separately from the
  usage counters, retaining observed known counts when a response is truncated.
- Handler-to-producer handoff is owned per exchange by `Handoff.HandoffOwner`. Before dispatch a
  handler reserves a bounded pending slot (`maxPendingHandoffs`, validated nonzero) and deposits
  the opened exchange and its gateway ingress handle under an independent expiry measured from
  deposit (`handoffDeadlineMs`, validated nonzero); the producer claims it atomically at most
  once. Each pending entry expires and is reaped independently with its own exchange, permit,
  record and gateway ingress end, so a failed head write for one connection never reaps an
  unrelated concurrent exchange, and a late claim fails visibly
  without a terminal chunk, a second read or a double release. No shared sweep is used, and the
  pinned `onBodyFailure` callback, which carries no exchange identity, is a no-op. Route stop
  drains the handoff owner and runner.
- Gateway lifecycle hooks live in `GatewayConfig.lifecycleHooks` (default
  `Llm.Instrumentation.Hooks.noop`) and the trailing defaulted `lifecycleHooks` parameter of
  `GatewayConfig.create`. `Route.handleRequest` starts one gateway ingress boundary
  (`surface := .gateway`) at entry before policy, body and admission checks, and ends it exactly
  once: `refused` with no mode on route, policy, body and admission refusals; `completed`,
  `deadline`, `cancelled` or `failed` with `finite` mode after a finite exchange; and
  `failed`/`deadline` with `stream` mode on pre-commit streaming failures. After deposit the
  gateway ingress handle travels in `Handoff.Entry` to the single finalization, reap or shutdown
  path, which ends it once with the closed delivery outcome (`delivered` as `completed`,
  `closedEarly` as `closedEarly`, `limitBreach`, `deadline`, `notRun` as `cancelled`, and
  `preCommitError`/`failed` as `failed`) and `stream` mode. Each dispatched gateway exchange runs
  one internal client attempt pair parented to the gateway ingress handle; because the parent is
  supplied, the internal client fires no client ingress pair. Hook exceptions are contained, the
  default no-op preserves gateway behavior, and the gateway imports no OpenTelemetry package.
- Pre-head downstream disconnect detection is an accepted deferral: there is no speculative
  `200`, no competing socket read and no server fork. The absolute exchange deadline starts
  before permit queueing and bounds connect, TLS, head wait and body; a timeout is a deadline
  outcome and is not proof that the downstream client cancelled. After a streaming head is
  committed, a downstream close cancels the upstream exchange promptly, and blocked writes stay
  bounded by the pinned response sink's backpressure and connection closure. The root `Llm` core
  and `packages/client-leanin` keep no HTTP-server or gateway dependency.
- `tests/gateway/`: the gateway executed check area: `tests/gateway/run.sh` builds the gateway
  package's check executables, generates ephemeral loopback TLS certificates in a temporary
  directory outside the repository, starts the scripted Bun HTTPS upstream stub
  (`tests/gateway/upstream-stub.bun.js`) on loopback, drives raw loopback HTTP/1.1 requests
  (including two concurrent streaming connections through `tests/gateway/stream-peer.bun.js`),
  and runs the compiler-resolved import-closure check. Optional scenario or group names focus
  the run: the `streaming` group runs the ten streaming scenarios (finite/streaming parity, tool
  fragments, sanitised pre-commit errors, sibling isolation, late claim, pending-event limit,
  response bound, early close, upstream/downstream distinction and deadline races), the
  `lifecycle` group runs the seven gateway lifecycle-hook scenarios, the `stream-hooks` group
  runs the ten streaming lifecycle-hook scenarios, and `closure` runs only the closure check.
- `tests/otel/`: the OpenTelemetry adapter check area. `tests/otel/run.sh` builds the package
  check executables `otel-check` and `otel-import-closure-check` by name under
  `packages/otel-leanin` and runs `otel-check` scenarios against deterministic recording tracer,
  logger, meter and sink implementations with no real exporter, collector, network or model:
  `config`, `spans`, `http-spans`, `terminal-usage`, `terminal-truncation`, `terminal-labels`,
  `terminal-privacy`, `queue-pressure`, `containment` and `inference-path`. Its `closure`
  scenario runs `otel-import-closure-check` (the package closure, manifest pin and root/client/
  gateway isolation check), builds the client check target `client-check` first, then runs
  `tests/client/run.sh closure` and `tests/gateway/run.sh closure` for the existing packages'
  closures. Run all scenarios or a selection with
  `nix develop "path:$PWD" -c bash tests/otel/run.sh [scenario ...]`.
- `tests/`: executed checks by area (`tests/core`, `tests/client`, `tests/gateway`,
  `tests/handoff`, `tests/otel`). Lifecycle hook behavior, payload-free facts, handle pairing and
  isolation, no-op parity and no-OpenTelemetry import closure are pinned across the core contract
  checks and opaque negative handle probes, the fourteen client `record-*` scenarios, and the
  gateway `lifecycle` and `stream-hooks` groups. Run one area with
  `nix develop "path:$PWD" -c bash tests/<area>/run.sh`, or the full gate with
  `nix develop "path:$PWD" -c bash tests/gate/run.sh`. The gateway area runs with
  `nix develop "path:$PWD" -c bash tests/gateway/run.sh`.
- `tests/gate/run.sh`: builds the root library and runs each discovered `tests/*/run.sh` area
  except itself.
