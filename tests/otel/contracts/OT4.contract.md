# OT4 — The otel-leanin adapter suppresses or emits ingress and attempt spans according to httpSpansEnabled

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface. Its `LlmOtel.Config` exposes the explicit `httpSpansEnabled : Bool`
switch, and its `otel-check` executable runs the `http-spans` scenario against recording telemetry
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
executable `otel-check` by name through Lake under `packages/otel-leanin` and runs `otel-check
http-spans`, which prints `PASS`/`FAIL` assertion lines and exits nonzero on any failed assertion.

**Boundary.** The repository-root command `tests/otel/run.sh http-spans` and its exit status and
report, over the committed package and check artifacts it builds and runs:
`packages/otel-leanin/LlmOtel.lean`, `packages/otel-leanin/LlmOtel/Config.lean`,
`packages/otel-leanin/LlmOtel/Queue.lean`, `packages/otel-leanin/LlmOtel/Attributes.lean`,
`packages/otel-leanin/LlmOtel/Adapter.lean`, `packages/otel-leanin/check/OtelCheck.lean`, and
`tests/otel/run.sh`, against the root `Llm.Instrumentation.Hooks` and
`Llm.Lifecycle.Observation` interfaces (`Llm/Instrumentation.lean`, `Llm/Lifecycle.lean`). No
external system, network, collector, model, or real clock is reached.

**Given.** The optional `packages/otel-leanin` package exposes the explicit
`Config.httpSpansEnabled : Bool` configuration switch through `Config.create` and `Config.default`
(`false`), validated `modelLabels` (deployment `dep-a` mapped to configured label `label-a`), the
six usage counter instruments created at `Adapter.create` and a bounded terminal-emission queue.
The check uses two adapters over the same recording fake telemetry shape as the terminal
observations: recording `Otel.Tracer` via `Otel.Span.start` with deterministic nonzero contexts and
mutex-captured starts and ended `Otel.SpanData`; recording logger via
`Otel.LogSink.create "recording-log" 0 true Otel.SinkDelivery.direct` with `Otel.Clock.fixed 0`
and mutex-captured `Otel.LogRecord`s; and recording meter counters with mutex-captured
name/value/attributes records. One adapter is created with `Config.httpSpansEnabled = true` and
runs one ingress/attempt start-end pair with a closed observation (outcome `.success`, usage role
`.owner`, deployment id `dep-a`, raw requested model `requested-model`, observed model none, usage
`{ availability := .complete, input := .known 4 }`, SSE event count 3, trailing usage `false`,
response byte count 120); the other is created with `false` and runs one ingress/attempt
start-end pair with closed payload-free facts. No fixture file is added; the committed package and
check files are the scenario inputs. No collector I/O is performed.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh http-spans`.

**Then.** The command exits 0; its stdout ends with the exact line `PASS http-spans` followed by
`PASS otel` as the last non-empty stdout line, and neither stdout nor stderr contains a line
beginning with `FAIL`. Its stdout contains these exact lines:

- `PASS http-spans: httpSpansEnabled=true starts zero spans and returns default handles`
- `PASS http-spans: httpSpansEnabled=true emits terminal usage counters and structured log without span context`
- `PASS http-spans: httpSpansEnabled=false emits the ingress server span and attempt client span`

The scenario report carries these relational bindings:

1. **Suppression and handle relation (`httpSpansEnabled = true`).** Over the full ingress-start,
   attempt-start, attempt-end, ingress-end exchange, the recording tracer records zero span starts
   and zero ended spans; both `ingressStart` and `attemptStart` return the default handles
   (`IngressHandle.none`, `AttemptHandle.none`) with no token, while the end callbacks complete
   normally.
2. **Terminal emission relation (`httpSpansEnabled = true`).** After `Adapter.flush`, the
   recording logger captures exactly one structured log record whose body is the fixed string
   `llm attempt terminal`, whose severity is `.info`, whose `spanContext` is `none`, and whose
   attributes carry outcome `success`, usage role `owner`, deployment id `dep-a`, model label
   `label-a`, usage availability `complete`, SSE event count 3 and response byte count 120; the
   recording meter captures exactly one counter record with name `llm.usage.input_tokens`, int
   value 4 and attributes carrying outcome `success`, usage role `owner`, deployment id `dep-a`
   and model label `label-a`. With HTTP-span deduplication enabled the adapter still emits
   terminal usage counters and structured logs without span context.
3. **Emission relation (`httpSpansEnabled = false`).** Over the same ingress/attempt exchange
   with closed payload-free facts, the recording tracer records exactly two spans: one
   `llm.ingress` span of kind `.server` and one `llm.attempt` span of kind `.client`; both start
   callbacks return non-default token-carrying handles; the attempt span's `parentSpanId` equals
   the ingress span's `ctx.spanId` and both share one trace id.

Only the exit status, these exact `PASS` lines, the final `PASS otel` line, and the absence of
`FAIL` lines are asserted; span-id values, counter/log record counts beyond the stated relations,
the number of `PASS` lines, build-log wording and check binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary covering both sides
of the explicit HTTP-span deduplication switch: with `httpSpansEnabled = true` the adapter starts
no duplicate server or client spans and returns default handles while still emitting terminal
usage counters and structured logs, and with `false` it emits the live ingress and attempt spans.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package with `LlmOtel.Config.httpSpansEnabled`, `LlmOtel.Adapter`, `LlmOtel.Queue`,
`otel-check`, and `tests/otel/run.sh` is absent under any name at that revision.
