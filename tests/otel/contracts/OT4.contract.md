# OT4 — The otel-leanin adapter suppresses or emits ingress and attempt spans according to httpSpansEnabled

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface. Its `LlmOtel.Config` exposes the explicit `httpSpansEnabled : Bool`
switch, and its `otel-check` executable runs the `http-spans` scenario against a recording tracer
for two adapters, one with the switch enabled and one disabled. `tests/otel/run.sh http-spans`
builds `otel-check` by name through Lake, runs `otel-check http-spans`, and exits nonzero on any
failed assertion.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/otel/run.sh http-spans
```

### OT4 — The adapter suppresses or emits ingress and attempt spans according to httpSpansEnabled

**Actor.** A developer or CI invocation at the repository root in the pinned Nix dev shell,
invoking the `http-spans` scenario of `tests/otel/run.sh`; the suite builds the package check
executable `otel-check` by name through Lake under `packages/otel-leanin`, runs `otel-check
http-spans`, and exits nonzero on any failed assertion.

**Boundary.** The repository-root command `tests/otel/run.sh http-spans` and its exit status and
report, over the committed package and check artifacts it builds and runs:
`packages/otel-leanin/LlmOtel.lean`, `packages/otel-leanin/LlmOtel/Config.lean`,
`packages/otel-leanin/LlmOtel/Attributes.lean`, `packages/otel-leanin/LlmOtel/Adapter.lean`,
`packages/otel-leanin/check/OtelCheck.lean`, and `tests/otel/run.sh`, against the root
`Llm.Instrumentation.Hooks` interface (`Llm/Instrumentation.lean`). The check uses recording fake
`Otel.Tracer` instances built on `Otel.Span.start` with deterministic nonzero contexts and
mutex-captured start records and ended `Otel.SpanData`, with no collector I/O. No external system,
network, collector, model, or clock is reached.

**Given.** The optional `packages/otel-leanin` package exposes the explicit
`Config.httpSpansEnabled : Bool` configuration switch through `Config.create` and
`Config.default` (`false`), and `LlmOtel.Adapter` implements the four H1 lifecycle callbacks over
a supplied `Otel.Telemetry`. The check runs one adapter created with `Config.httpSpansEnabled =
true` and one with `false`; both run one ingress/attempt start-end pair with closed payload-free
facts. No fixture file is added.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh http-spans`.

**Then.** The command exits 0; its stdout ends with the exact line `PASS http-spans` followed by
`PASS otel` as the last non-empty stdout line, and neither stdout nor stderr contains a line
beginning with `FAIL`. Its stdout contains these exact lines:

- `PASS http-spans: httpSpansEnabled=true starts zero spans and returns default handles`
- `PASS http-spans: httpSpansEnabled=false emits the ingress server span and attempt client span`

The scenario report carries these relational bindings:

1. **Suppression relation (`httpSpansEnabled = true`).** Over a full ingress-start, attempt-start,
   attempt-end, ingress-end exchange, the recording tracer records zero span starts and the
   export queue records zero ended spans; both `ingressStart` and `attemptStart` return the
   default handles (`IngressHandle.none`, `AttemptHandle.none`) with no token, while the end
   callbacks complete normally. The adapter starts no duplicate server or client spans when HTTP
   server spans are already enabled.
2. **Emission relation (`httpSpansEnabled = false`).** Over the same exchange, the recording
   tracer records exactly two spans: one `llm.ingress` span of kind `.server` and one
   `llm.attempt` span of kind `.client`; both start callbacks return non-default token-carrying
   handles; the attempt span's `parentSpanId` equals the ingress span's `ctx.spanId` and both
   share one trace id.

Only the exit status, these exact `PASS` lines, the final `PASS otel` line, and the absence of
`FAIL` lines are asserted; span-id values, the number of `PASS` lines, build-log wording and
check binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary showing the explicit
HTTP-span deduplication switch: with it enabled the adapter starts no duplicate server or client
spans and returns default handles; with it disabled it emits the live ingress and attempt spans.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package with `LlmOtel.Config.httpSpansEnabled`, `LlmOtel.Adapter`, `otel-check`, and
`tests/otel/run.sh` is absent under any name at that revision.
