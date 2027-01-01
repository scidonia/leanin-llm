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
- `tests/`: executed checks by area (`tests/core`, `tests/client`, `tests/handoff`). Run one area with
  `nix develop "path:$PWD" -c bash tests/<area>/run.sh`, or the full gate with
  `nix develop "path:$PWD" -c bash tests/gate/run.sh`.
- `tests/gate/run.sh`: builds the root library and runs each discovered `tests/*/run.sh` area
  except itself.
