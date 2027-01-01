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
  modules, observation, pricing inputs, errors and lifecycle transitions). It imports no LeanIn,
  HTTP transport, server or telemetry package.
- `packages/`: separate Lake packages for runtime composition and optional integrations, added as
  their interfaces are decided. `packages/gateway-leanin` is the loopback HTTP/1.1 gateway
  package (`LlmGatewayLeanin`), pinned to LeanIn `v0.37.0` and `sc-http-lean` `v0.37.0`
  `http-server-leanin` with no OpenTelemetry requirement. It serves finite and streaming
  (`"stream": true`, native SSE over server-owned chunked framing) DeepSeek Chat Completions
  requests with per-exchange handoff ownership and a payload-free observer for streaming
  exchanges and dispatched finite exchange attempts (finite delivery `responseUnconfirmed`);
  the root core and `packages/client-leanin` keep no HTTP-server or gateway dependency.
- `tests/`: executed behavior checks, kept outside the default library target. `tests/gateway`
  holds the gateway checks, their synthetic fixtures, the scripted Bun HTTPS upstream stub
  `tests/gateway/upstream-stub.bun.js` and the raw concurrent streaming peer
  `tests/gateway/stream-peer.bun.js`; `tests/gateway/run.sh` generates ephemeral loopback TLS
  certificates in a temporary directory outside the repository, starts the stub on loopback, runs
  `gateway-check` and `gateway-import-closure-check`, and accepts optional scenario or group names
  (`streaming` selects the thirteen streaming scenarios, including
  `stream-observation-pending-limit`, `stream-observation-eof-unverified` and
  `owner-expiry`; `finite` selects the five finite-exchange record scenarios
  `finite-record-success`, `finite-record-provider-error`, `finite-record-timeout`,
  `finite-record-no-dispatch` and `finite-record-mixed`; `closure` runs only the closure check).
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
- Gateway fixtures are synthetic request and response data under `tests/gateway/fixtures`: finite
  JSON responses, streaming request bodies (`stream_true.json`, `stream_true_reasoner.json`) and
  synthetic SSE response streams under `tests/gateway/fixtures/responses`
  (`stream_success.sse`, `stream_tool_fragments.sse`, `stream_usage.sse`, `stream_hold.sse`,
  `stream_limit_pending.sse`, `stream_limit_sibling.sse`, `stream_limit_observation.sse` (13
  ASCII bytes `data: 1234567`), `stream_no_completion.sse` (SSE stream without `[DONE]`) and
  `stream_observation_sibling.sse` (14 ASCII bytes `data: [DONE]\n\n`)), using synthetic
  bearer/provider credentials, model names and payloads. Runtime TLS certificates and
  upstream-stub state (scenario selector, sync gates, request records) are created in a
  temporary directory outside the repository and removed on exit; never commit generated
  certificates, stub state or real provider responses.
