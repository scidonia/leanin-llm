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
- `tests/`: executed checks by area (`tests/core`, `tests/client`, `tests/gateway`,
  `tests/handoff`). Lifecycle hook behavior, payload-free facts, handle pairing and isolation,
  no-op parity and no-OpenTelemetry import closure are pinned across the core contract checks
  and opaque negative handle probes, the fourteen client `record-*` scenarios, and the gateway
  `lifecycle` and `stream-hooks` groups. Run one area with
  `nix develop "path:$PWD" -c bash tests/<area>/run.sh`, or the full gate with
  `nix develop "path:$PWD" -c bash tests/gate/run.sh`. The gateway area runs with
  `nix develop "path:$PWD" -c bash tests/gateway/run.sh`.
- `tests/gate/run.sh`: builds the root library and runs each discovered `tests/*/run.sh` area
  except itself.
