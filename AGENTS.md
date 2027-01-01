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
- `packages/otel-leanin` is an independent Lake package with its own `lean-toolchain` (Lean
  4.35.0) and committed `lake-manifest.json`, requiring the root package by path `../..`,
  `«leanin-otel-api»` from `leanin-otel` `v0.4.0` at `packages/api`, and `leanin` pinned to the
  revision that release materializes. Its default library is `LlmOtel`; its check executables
  `otel-check` and `otel-import-closure-check` are non-default targets built by name through
  `nix develop "path:$PWD" -c bash tests/otel/run.sh` from the repository root inside the dev
  shell. The package builds on its own through the same shell from the repository root with
  `nix develop "path:$PWD" -c bash -c 'cd packages/otel-leanin && lake build'`, and the check
  area needs the dev shell's `cc`, OpenSSL and libuv headers and libraries.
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
  client and gateway import no OpenTelemetry package. `packages/otel-leanin` is the optional
  OpenTelemetry adapter package (`LlmOtel`), implementing
  the core `Llm.Instrumentation.Hooks` surface over an application-supplied `Otel.Telemetry`
  (tracer, logger, meter) from `leanin-otel-api` v0.4.0; the root core, client and gateway
  packages carry no OTel dependency and build without it. Its public surface is
  `LlmOtel.Config` (`httpSpansEnabled`, `modelLabels`, `queueCapacity`; `Config.create`
  validating with bounded value-free errors and `Config.default` with HTTP-span deduplication
  off, an empty mapping and capacity 256), `LlmOtel.Queue.boundedExportQueue`, and
  `LlmOtel.Adapter` (`create`, `hooks`, `stats`, `flush`, `shutdown`). An application constructs
  `Otel.Telemetry` from its own tracer, logger and meter, installs its telemetry, creates the
  adapter (which creates its six usage counter instruments from `telemetry.meter` at creation
  time), and passes `Adapter.hooks` as `lifecycleHooks` of `ClientConfig` or `GatewayConfig`.
  Applications install exporters and own `flush`/`shutdown` of their telemetry handles;
  `Adapter.flush` and idempotent `Adapter.shutdown` cover only the adapter's bounded
  terminal-emission queue worker. `Config.httpSpansEnabled` defaults to `false` (live
  `llm.ingress` server and child `llm.attempt` client spans); `true` suppresses adapter spans
  while still emitting terminal usage counters and structured logs, and loses span coverage when
  no other HTTP spans exist. Queue enqueue is non-blocking: a full queue drops and increments
  `overflowDrops`, enqueue after shutdown increments `shutdownDrops`, and `Adapter.stats` reports
  `accepted`, `exportedRecords`, `failedRecords`, `overflowDrops`, `shutdownDrops`, pending,
  in-flight and worker state. Hook and worker exceptions are contained; exported records use
  closed attributes, empty status messages and the fixed log body `llm attempt terminal`, with
  no raw request/response/URL/header/credential/exception text or raw model strings, model labels
  only from validated deployment ids present in `Config.modelLabels`, owner-role-only usage
  counters with relay exclusion, truncation/usage-availability facts separate from known usage
  counts, and no exporter or collector I/O on the inference path.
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
- `tests/otel` holds the adapter checks: deterministic recording tracer, logger, meter and sink
  implementations with no real exporter, collector, network or model, and `tests/otel/run.sh`,
  which builds `otel-check` and `otel-import-closure-check` by name, runs the `config`, `spans`,
  `http-spans`, `terminal-usage`, `terminal-truncation`, `terminal-labels`, `terminal-privacy`,
  `queue-pressure`, `containment` and `inference-path` scenarios, and whose `closure` scenario
  runs `otel-import-closure-check`, builds the client check target `client-check` first, then
  runs `tests/client/run.sh closure` and `tests/gateway/run.sh closure`.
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
- OpenTelemetry adapter checks use synthetic recording `Otel.Tracer`, `Otel.Logger`,
  `Otel.Meter`/counter and `Otel.LogSink` implementations with deterministic trace and span ids
  and a fixed clock. Privacy and label checks place synthetic canary strings in non-exportable
  fields (raw model strings, provider error code, refusal parameter, URL, header, credential and
  payload) and assert their absence with affirmative detector controls in the same run. No
  fixture file is needed and no real exporter, collector, network or model is contacted.
