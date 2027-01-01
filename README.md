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
  observation.
- `packages/client-leanin/`: the direct LeanIn client package (`LlmClientLeanin.Client`), pinned to
  LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0`. It exposes `Client.new`, `openExchange`, `runFinite`
  and `withExchange` over the core's opaque plan and prepared upstream request, with loopback TLS
  verification, per-exchange cancellation and deadlines, and no HTTP server, gateway or
  OpenTelemetry dependency. `StreamLimits.maxPendingEventBytes` is a hard stream-exchange limit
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
  are never copied. Clean downstream terminal framing requires the verified-completion outcome:
  the terminal chunk is written only when the client settles `success` on a clean upstream end
  with the provider completion marker (`[DONE]`) observed, no hard pending-event breach, no
  in-band provider error and no malformed event, while a clean upstream HTTP end without the
  marker (including after the observation budget runs out) records unverified completion as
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
  enforced. Clean downstream terminal framing requires verified provider completion (`[DONE]`): a
  valid stream with `[DONE]` after the observation budget delivers all bytes with a terminal
  chunk and outcome `success` with `upstreamCompleted` true; a hard pending-event breach writes
  only the accepted framed prefix and closes with no terminal chunk; and a clean upstream HTTP
  end without the provider completion marker after the observation budget runs out records
  outcome `truncated`, `observationTruncated` true, `upstreamCompleted` false and delivery
  `failed` with no terminal chunk. Each streaming exchange, including a pre-commit streaming
  failure, invokes `onExchange` exactly once with a payload-free terminal record carrying a local
  exchange id, the single `Llm.Lifecycle.Observation` from the direct client,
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
  drains the handoff owner and runner.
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
  the run: the `streaming` group runs the thirteen streaming scenarios (finite/streaming parity,
  tool fragments, sanitised pre-commit errors, sibling isolation, late claim, pending-event
  limit, observation pending limit (`stream-observation-pending-limit`), observation clean-EOF
  unverified completion (`stream-observation-eof-unverified`), response bound, early close,
  upstream/downstream distinction, deadline races and owner expiry (`owner-expiry`)), the
  `finite` group runs the five finite-exchange record scenarios (`finite-record-success`,
  `finite-record-provider-error`, `finite-record-timeout`, `finite-record-no-dispatch`,
  `finite-record-mixed`), and `closure` runs only the closure check.
- `tests/`: executed checks by area (`tests/core`, `tests/client`, `tests/gateway`,
  `tests/handoff`). Run one area with
  `nix develop "path:$PWD" -c bash tests/<area>/run.sh`, or the full gate with
  `nix develop "path:$PWD" -c bash tests/gate/run.sh`. The gateway area runs with
  `nix develop "path:$PWD" -c bash tests/gateway/run.sh`.
- `tests/gate/run.sh`: builds the root library and runs each discovered `tests/*/run.sh` area
  except itself.
