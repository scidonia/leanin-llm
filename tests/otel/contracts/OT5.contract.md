# OT5 — The otel-leanin adapter exports terminal usage counters, structured logs and queue accounting from lifecycle observations

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface. Its `LlmOtel.Adapter` implements the four H1 lifecycle callbacks over a
supplied `Otel.Telemetry` with a bounded terminal-emission queue, and its `otel-check` executable
runs the `terminal-usage` scenario against recording telemetry. `tests/otel/run.sh terminal-usage`
builds `otel-check` by name through Lake, runs `otel-check terminal-usage`, and exits nonzero on
any failed assertion.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/otel/run.sh terminal-usage
```

### OT5 — Terminal observations increment owner usage counters, emit structured logs and account bounded queue emission

**Actor.** A developer or CI invocation at the repository root in the pinned Nix dev shell,
invoking the `terminal-usage` scenario of `tests/otel/run.sh`; the suite builds the package check
executable `otel-check` by name through Lake under `packages/otel-leanin` and runs `otel-check
terminal-usage`, which prints `PASS`/`FAIL` assertion lines and exits nonzero on any failed
assertion.

**Boundary.** The repository-root command `tests/otel/run.sh terminal-usage` and its exit status
and report, over the committed package and check artifacts it builds and runs:
`packages/otel-leanin/LlmOtel.lean`, `packages/otel-leanin/LlmOtel/Config.lean`,
`packages/otel-leanin/LlmOtel/Queue.lean`, `packages/otel-leanin/LlmOtel/Attributes.lean`,
`packages/otel-leanin/LlmOtel/Adapter.lean`, `packages/otel-leanin/check/OtelCheck.lean`, and
`tests/otel/run.sh`, against the root `Llm.Instrumentation.Hooks` and
`Llm.Lifecycle.Observation` interfaces (`Llm/Instrumentation.lean`, `Llm/Lifecycle.lean`). The
check observes only the public `LlmOtel` surface and `Otel.Telemetry` recorder hooks; no external
system, network, collector, model, or real clock is reached.

**Given.** The optional `packages/otel-leanin` package exposes validated `LlmOtel.Config`
(deployment `dep-a` mapped to configured label `label-a`, queue capacity 4), the six usage counter
instruments created from the supplied meter at `Adapter.create`
(`llm.usage.input_tokens`, `llm.usage.output_tokens`, `llm.usage.total_reported_tokens`,
`llm.usage.cache_read_tokens`, `llm.usage.cache_write_tokens`, `llm.usage.reasoning_tokens`), and
`LlmOtel.Adapter` implementing the four H1 lifecycle callbacks over a supplied `Otel.Telemetry`
with a bounded terminal-emission queue. The check uses recording fake telemetry: a recording
tracer built on `Otel.Span.start` with deterministic nonzero contexts and mutex-captured ended
`Otel.SpanData`; a recording logger built from `Otel.LogSink.create "recording-log" 0 true
Otel.SinkDelivery.direct` with a fixed clock and a mutex-captured in-memory list of
`Otel.LogRecord`; and a recording meter whose `counter` factory returns counters appending
name/value/attributes records under a mutex. No fixture file is added; the committed package and
check files are the scenario inputs.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh terminal-usage`.

**Then.** The command exits 0; its stdout ends with the exact line `PASS terminal-usage` followed
by `PASS otel` as the last non-empty stdout line, and neither stdout nor stderr contains a line
beginning with `FAIL`. Its stdout contains each of these exact lines:

- `PASS terminal-usage: complete owner usage increments all six counters with nested categories and reported total separate`
- `PASS terminal-usage: the terminal log carries the fixed body, severity, closed attributes and attempt span context`
- `PASS terminal-usage: queue emission is visible after flush with accepted and exported accounting`
- `PASS terminal-usage: partial usage increments only known counts and logs partial availability`
- `PASS terminal-usage: missing usage increments no counters and logs unknown availability`
- `PASS terminal-usage: known zero usage is recorded distinctly from missing usage`
- `PASS terminal-usage: relay role emits the terminal log and span facts without token counter increments`

The scenario report carries these relational bindings, each established over recording captures
after `Adapter.flush`:

1. **Complete owner usage counters.** For an owner-role `success` observation with complete usage
   input 10, output 20, totalReported 35, cacheRead 5, cacheWrite 2 and reasoning 7, exactly six
   counter records are captured, one per counter instrument name above, carrying values 10, 20,
   35, 5, 2 and 7 respectively; nested cache/reasoning categories and the provider-reported total
   are separate counters and are never folded into input/output.
2. **Structured terminal log and span facts.** For that exchange the recording logger captures
   exactly one `LogRecord` whose body is the fixed string `llm attempt terminal`, whose severity
   is `.info` (`severityNumber` equal to `Otel.Severity.info.number`), and whose attributes carry
   the closed outcome `success`, usage availability `complete`, mode `stream`, usage role
   `owner`, deployment id `dep-a`, model label `label-a`, trailing-usage flag `false`, SSE event
   count 3 and response byte count 120; that record's `spanContext` equals the ended
   `llm.attempt` span's `ctx`. The ended `llm.attempt` `SpanData` has status `.ok` and the same
   closed terminal attributes.
3. **Queue emission accounting.** After `Adapter.flush` the adapter stats report `accepted = 1`,
   `exportedRecords = 1`, `failedRecords = 0`, `failedBatches = 0`, `overflowDrops = 0`,
   `shutdownDrops = 0`, `pendingRecords = 0` and `inFlightRecords = 0`, matching one captured log
   and six captured counter records.
4. **Partial, missing and known-zero usage.** Partial usage with only input `.known 4` yields
   exactly one counter record (input counter value 4) and a log with availability `partial`;
   `UsageReport.empty` yields zero counter records and a log with availability `unknown`; known
   zero input `.known 0` yields exactly one input counter record with value 0, distinct from
   missing usage.
5. **Relay exclusion.** A relay-role `success` observation with complete usage yields zero
   counter records, while its ended attempt span and its single structured log both carry usage
   role `relay`, outcome `success`, availability `complete`, trailing-usage `true`, SSE event
   count 5 and response byte count 200.

Only the exit status, the exact `PASS` lines above, the final `PASS otel` line, and the absence of
`FAIL` lines are asserted; captured record values beyond the stated relations, span-id values, the
number of `PASS` lines, build-log wording and check binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary showing that each
terminal `Llm.Lifecycle.Observation` produces structured log records and owner-role usage counter
increments for known usage counts, omits missing counts, keeps nested categories separate,
excludes relay-role attempts from aggregate token counters, and emits through the bounded queue
without failing inference.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package with `LlmOtel.Adapter`, `LlmOtel.Queue`, `LlmOtel.Attributes`, `otel-check`,
and `tests/otel/run.sh` is absent under any name at that revision.
