# Repository test decisions

## Toolchain

- The Lean toolchain is pinned to Lean 4.35.0 (`lean-toolchain`) and supplied by the Nix dev shell
  (`flake.nix`). Run every command that needs the toolchain through the flake, never an activated
  shell: `nix develop "path:$PWD" -c lake build`.
- The same dev shell supplies `cc`, OpenSSL's headers and libraries, libuv's headers and libraries,
  and Bun for scripted native-client and upstream-stub checks.
- `nix develop "path:$PWD" -c lake build` builds the root `Llm` library, the default target: the
  root module `Llm` and its transitive imports (the lakefile `globs` is `#[.one `Llm]`, so a
  module under `Llm/` joins the target only when `Llm.lean` imports it; `Llm.Instrumentation` is
  imported from `Llm.lean`). Tests and every package under `packages/` are outside that target
  unless built by name.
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
  modules, observation, pricing inputs, errors, lifecycle transitions and the
  OpenTelemetry-independent `Llm.Instrumentation` hook surface: closed payload-free facts and
  outcomes, distinct opaque `IngressHandle`/`AttemptHandle` threaded from start to matching end,
  `Hooks` with a no-op default and exception-contained invocation helpers). It imports no LeanIn,
  HTTP transport, server or telemetry package.
- `packages/`: separate Lake packages for runtime composition and optional integrations, added as
  their interfaces are decided. `packages/gateway-leanin` is the loopback HTTP/1.1 gateway
  package (`LlmGatewayLeanin`), pinned to LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0`
  `http-server-leanin` with no OpenTelemetry requirement. It serves finite and streaming
  (`"stream": true`, native SSE over server-owned chunked framing) DeepSeek Chat Completions
  requests with per-exchange handoff ownership, a payload-free observer for streaming exchange
  records, and no-op-default instrumentation hooks (`ClientConfig.lifecycleHooks` and
  `GatewayConfig.lifecycleHooks`, with `ExchangeOptions.parentIngress` carrying a caller-owned
  ingress handle) on ingress and attempt boundaries; the
  root core and `packages/client-leanin` keep no HTTP-server or gateway dependency, and the core,
  client and gateway import no OpenTelemetry package.
- `tests/`: executed behavior checks, kept outside the default library target. `tests/gateway`
  holds the gateway checks, their synthetic fixtures, the scripted Bun HTTPS upstream stub
  `tests/gateway/upstream-stub.bun.js` and the raw concurrent streaming peer
  `tests/gateway/stream-peer.bun.js`; `tests/gateway/run.sh` generates ephemeral loopback TLS
  certificates in a temporary directory outside the repository, starts the stub on loopback, runs
  `gateway-check` and `gateway-import-closure-check`, and accepts optional scenario or group names
  (`streaming` selects the ten streaming scenarios, `lifecycle` the seven gateway lifecycle-hook
  scenarios, `stream-hooks` the ten streaming lifecycle-hook scenarios; `closure` runs only the
  closure check). Core hook-surface and core import-closure contracts live in
  `tests/core/contracts/c14.contract.md`, `C14a.lean` and `C14b.lean` with opaque negative handle
  probes under `tests/core/opaque/negative`; the client area registers fourteen `record-*`
  lifecycle-hook scenarios, and the client and gateway closure checks also prove no
  OpenTelemetry import.
- Gateway streaming and lifecycle-hook scenarios are deterministic loopback checks: stub scenario
  selection, body gates, held sockets and mid-body resets are driven by files in a temporary sync
  directory, no real provider, network or model is contacted, and configured exchange and handoff
  deadlines are short test values with bounded observation waits rather than wall-clock
  correctness thresholds. Absence assertions for terminal chunks, forbidden headers, provider
  markers and payload, URL, credential or exception markers in recorded hook facts and
  observations carry affirmative detector controls in the same run.

## Fixtures

- Provider fixtures are hand-written, not captured transcripts. Use synthetic model names, tool
  names and payloads.
- Never commit a credential, token, connection string, full provider URL, customer payload or
  captured exchange carrying any of them.
- Gateway fixtures are synthetic request and response data under `tests/gateway/fixtures`: finite
  JSON responses, streaming request bodies (`stream_true.json`, `stream_true_reasoner.json`) and
  synthetic SSE response streams under `tests/gateway/fixtures/responses`
  (`stream_success.sse`, `stream_tool_fragments.sse`, `stream_usage.sse`, `stream_hold.sse`,
  `stream_limit_pending.sse`, `stream_limit_sibling.sse`), using synthetic bearer/provider
  credentials, model names and payloads. Runtime TLS certificates and upstream-stub state
  (scenario selector, sync gates, request records) are created in a temporary directory outside
  the repository and removed on exit; never commit generated certificates, stub state or real
  provider responses.
