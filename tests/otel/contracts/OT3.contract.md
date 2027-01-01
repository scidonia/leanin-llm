# OT3 — The otel-leanin adapter maps lifecycle callbacks to live correlated server and client spans

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface. Its `LlmOtel.Adapter` implements the four H1 lifecycle callbacks over a
supplied `Otel.Telemetry`, and its `otel-check` executable runs the `spans` scenario against a
recording tracer. `tests/otel/run.sh spans` builds `otel-check` by name through Lake, runs
`otel-check spans`, and exits nonzero on any failed assertion.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/otel/run.sh spans
```

### OT3 — The adapter maps lifecycle callbacks to live correlated server and client spans

**Actor.** A developer or CI invocation at the repository root in the pinned Nix dev shell,
invoking the `spans` scenario of `tests/otel/run.sh`; the suite builds the package check
executable `otel-check` by name through Lake under `packages/otel-leanin`, runs `otel-check spans`,
and exits nonzero on any failed assertion.

**Boundary.** The repository-root command `tests/otel/run.sh spans` and its exit status and
report, over the committed package and check artifacts it builds and runs:
`packages/otel-leanin/LlmOtel.lean`, `packages/otel-leanin/LlmOtel/Config.lean`,
`packages/otel-leanin/LlmOtel/Attributes.lean`, `packages/otel-leanin/LlmOtel/Adapter.lean`,
`packages/otel-leanin/check/OtelCheck.lean`, and `tests/otel/run.sh`, against the root
`Llm.Instrumentation.Hooks` interface (`Llm/Instrumentation.lean`). The check observes only the
public `LlmOtel.Adapter`/`LlmOtel.Attributes` surface and `Otel.Telemetry` tracer hooks; its
recording tracer is a fake `Otel.Tracer` built on `Otel.Span.start` with deterministic nonzero
trace and span ids, mutex-captured start records, and a mutex-captured in-memory
`Otel.ExportQueue SpanData` that captures `SpanData` when a span ends. No external system,
network, collector, model, or clock is reached.

**Given.** The optional `packages/otel-leanin` package exists with the validated
`LlmOtel.Config` surface, the closed attribute and status mapping in `LlmOtel.Attributes`, and
`LlmOtel.Adapter` implementing the four H1 lifecycle callbacks over a supplied
`Otel.Telemetry`. No fixture file is added; the committed package and check files are the
scenario inputs.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh spans`.

**Then.** The command exits 0; its stdout ends with the exact line `PASS spans` followed by
`PASS otel` as the last non-empty stdout line, and neither stdout nor stderr contains a line
beginning with `FAIL`. Its stdout contains each of these exact lines:

- `PASS spans: start returns token-carrying handles and leaves the spans live until end`
- `PASS spans: ingress start carries only the closed surface and attempt start carries closed facts`
- `PASS spans: one ingress server span and one attempt client span end with ok status`
- `PASS spans: attempt parent span id equals the ingress span id and the trace id propagates`
- `PASS spans: ingress end records the closed outcome and mode`
- `PASS spans: attempt end records closed terminal facts from the observation`
- `PASS spans: duplicate, unknown and default handles never end a span a second time`
- `PASS spans: absent and unknown parent handles start root attempts and closed outcomes set status`
- `PASS spans: two interleaved exchanges keep independent handles and parent contexts`
- `PASS spans: concurrent exchanges return distinct handles and independent parent contexts`

The scenario report carries these relational bindings:

1. **Start handle and liveness relation.** `ingressStart` and `attemptStart` return distinct
   token-carrying `IngressHandle`/`AttemptHandle` values; the fake tracer has started two spans
   (`llm.ingress`, `llm.attempt`) and the export queue holds zero ended spans until the matching
   end callbacks run; the ingress start record has kind `.server` with the closed surface
   attribute only, and the attempt start record has kind `.client` with the closed provider,
   operation, mode, usage role, validated deployment id and configured model label attributes.
2. **End and parent/child relation.** `attemptEnd` followed by `ingressEnd` ends exactly the two
   live spans once; the ingress `SpanData` has kind `.server` and status `.ok`, the attempt
   `SpanData` has kind `.client` and status `.ok`, and the attempt's recorded `parentSpanId`
   equals the ingress span's `ctx.spanId` while both share the same `ctx.traceId` and have
   distinct span ids; the ingress end attributes carry the closed outcome and mode, and the
   attempt end attributes carry the closed outcome, usage availability, trailing-usage flag, SSE
   event count and response byte count from the payload-free observation.
3. **Idempotent/no-op relation.** Repeating `attemptEnd`/`ingressEnd` on an already-ended handle,
   passing an unknown token, and passing the default handle leave the captured ended-span list
   exactly unchanged (no second end).
4. **Root-parent relation.** An attempt started with no parent and an attempt started with an
   unknown parent ingress token both record `parentSpanId = none`; the unknown-parent attempt's
   closed non-success outcome sets status `.error`. An attempt's parent context is resolved from
   the ingress handle token's live ingress span.
5. **Interleaved and concurrent isolation relation.** Two interleaved exchanges produce four
   ended spans whose attempt `parentSpanId` equals the corresponding exchange's ingress
   `ctx.spanId` and `ctx.traceId`, with each exchange's trace id distinct. Eight concurrent
   exchanges yield sixteen ended spans (eight ingress, eight attempt) with sixteen distinct
   tokens, eight distinct parent span ids, and each attempt's parent span carrying the surface
   matching that attempt's deployment id.

Only the exit status, the exact `PASS` lines above, the final `PASS otel` line, and the absence of
`FAIL` lines are asserted; span-id values, the number of `PASS` lines, build-log wording and check
binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary showing that it maps
H1 ingress/attempt start/end handles to live `SpanKind.server`/`SpanKind.client` spans, returns
handles matching the end callback, makes the attempt span a child of its ingress span context,
ends each span once, no-ops on duplicate or unknown handles, and keeps concurrent handles
isolated.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package with `LlmOtel.Adapter`, `otel-check`, and `tests/otel/run.sh` is absent
under any name at that revision.
