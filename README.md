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
  OpenTelemetry dependency. `StreamLimits.maxPendingEventBytes` is a hard stream-exchange limit;
  `StreamLimits.maxResponseBytes` remains an observation-only bound over continued native delivery
  and transport body limits stay distinct.
- `packages/gateway-leanin/`: the loopback HTTP/1.1 gateway package (`LlmGatewayLeanin`), pinned to
  LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0` (`http-server-leanin`), built outside the root
  default target. It exposes `POST /deepseek/v1/chat/completions` on
  `http://127.0.0.1:<port>`: static bearer authentication before any body byte, an allowlisted
  ingress header set and media type, a bounded native request body preserved byte-for-byte,
  strict core admission and one explicit deployment whose requested and upstream models match, and
  one finite direct-client exchange. Success relays the native finite response bytes with only
  positive-allowlisted headers (`Content-Type` and optional bounded `x-request-id`); provider
  error responses preserve a safe upstream status other than 401/403 and may also relay optional
  `x-request-id` and eligible-status (`429`/`503`) `Retry-After`. Every refusal and upstream failure
  returns a bounded sanitised provider-shaped error. No provider call occurs on any refusal, and
  provider credentials are resolved and sent only on the upstream leg. The route is finite-only:
  streaming SSE, handler-to-producer handoff ownership and pre-head downstream disconnect detection
  are not implemented or advertised; reads and exchanges are bounded by the configured read and
  exchange deadlines. The root `Llm` core and `packages/client-leanin` keep no HTTP-server or
  gateway dependency.
- `tests/gateway/`: the gateway executed check area: `tests/gateway/run.sh` builds the gateway
  package's check executables, generates ephemeral loopback TLS certificates in a temporary
  directory outside the repository, starts the scripted Bun HTTPS upstream stub, drives raw
  loopback HTTP/1.1 requests, and runs the compiler-resolved import-closure check. Optional
  scenario or group names focus the run; `closure` runs only the closure check.
- `tests/`: executed checks by area (`tests/core`, `tests/client`, `tests/gateway`,
  `tests/handoff`). Run one area with
  `nix develop "path:$PWD" -c bash tests/<area>/run.sh`, or the full gate with
  `nix develop "path:$PWD" -c bash tests/gate/run.sh`. The gateway area runs with
  `nix develop "path:$PWD" -c bash tests/gateway/run.sh`.
- `tests/gate/run.sh`: builds the root library and runs each discovered `tests/*/run.sh` area
  except itself.
