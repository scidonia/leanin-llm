# OT6 — The otel-leanin adapter exports truncation and limit-breach terminal facts separately from observed known usage counts

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface. Its `LlmOtel.Adapter` maps terminal `Llm.Lifecycle.Observation` values to
structured log records, counters and span attributes, and its `otel-check` executable runs the
`terminal-truncation` scenario against recording telemetry. `tests/otel/run.sh terminal-truncation`
builds `otel-check` by name through Lake, runs `otel-check terminal-truncation`, and exits nonzero
on any failed assertion.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/otel/run.sh terminal-truncation
```

### OT6 — Truncated and limit-breach observations retain known usage counts and carry separate terminal facts

**Actor.** A developer or CI invocation at the repository root in the pinned Nix dev shell,
invoking the `terminal-truncation` scenario of `tests/otel/run.sh`; the suite builds the package
check executable `otel-check` by name through Lake under `packages/otel-leanin` and runs
`otel-check terminal-truncation`, which prints `PASS`/`FAIL` assertion lines and exits nonzero on
any failed assertion.

**Boundary.** The repository-root command `tests/otel/run.sh terminal-truncation` and its exit
status and report, over the committed package and check artifacts it builds and runs:
`packages/otel-leanin/LlmOtel.lean`, `packages/otel-leanin/LlmOtel/Config.lean`,
`packages/otel-leanin/LlmOtel/Queue.lean`, `packages/otel-leanin/LlmOtel/Attributes.lean`,
`packages/otel-leanin/LlmOtel/Adapter.lean`, `packages/otel-leanin/check/OtelCheck.lean`, and
`tests/otel/run.sh`, against the root `Llm.Instrumentation.Hooks` and
`Llm.Lifecycle.Observation` interfaces (`Llm/Instrumentation.lean`, `Llm/Lifecycle.lean`). No
external system, network, collector, model, or real clock is reached.

**Given.** The optional `packages/otel-leanin` package exposes validated `LlmOtel.Config` with
deployment `dep-a` mapped to configured label `label-a` and deployment `dep-b` mapped to
`label-b` (queue capacity 4), the six usage counter instruments and `LlmOtel.Adapter` over a
supplied `Otel.Telemetry` with a bounded terminal-emission queue. The check uses the recording
tracer, recording `Otel.LogSink`-backed logger and recording meter counters described for terminal
observations: deterministic nonzero contexts, fixed clock, mutex-captured ended `Otel.SpanData`,
`Otel.LogRecord`s and counter name/value/attributes records. No fixture file is added; the
committed package and check files are the scenario inputs.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh terminal-truncation`.

**Then.** The command exits 0; its stdout ends with the exact line `PASS terminal-truncation`
followed by `PASS otel` as the last non-empty stdout line, and neither stdout nor stderr contains
a line beginning with `FAIL`. Its stdout contains each of these exact lines:

- `PASS terminal-truncation: truncated partial usage retains observed known counts separately and records truncation facts on span and log`
- `PASS terminal-truncation: limit-breach partial usage retains known counts and carries separate terminal facts on span and log`

The scenario report carries these relational bindings, each established over recording captures
after `Adapter.flush`:

1. **Truncated partial usage.** For an owner-role observation with outcome `.truncated`, usage
   availability `partial`, known input 12, output 3, cacheRead 1 and reasoning 2, and
   trailing-usage `true`, SSE event count 9 and response byte count 777: the captured counter
   records are exactly four (input 12, output 3, cacheRead 1, reasoning 2) with no
   `llm.usage.total_reported_tokens` or `llm.usage.cache_write_tokens` record; the single
   structured log record has severity `.warn`, outcome `truncated`, usage availability `partial`,
   usage role `owner`, trailing-usage `true`, SSE event count 9 and response byte count 777; and
   the ended `llm.attempt` span has status `.error` and the same closed outcome, availability,
   trailing-usage, SSE and response-byte attributes. Observed known usage counts are retained and
   truncation/terminal facts are carried as separate attributes, never folded into counters.
2. **Limit-breach partial usage.** For an owner-role observation with outcome
   `.limitBreach (Llm.Limits.LimitBreach.responseBytes 101 100)`, usage availability `partial`,
   known input 5 and output 2, trailing-usage `false`, SSE event count 2 and response byte count
   101: the captured counter records are exactly two (input 5, output 2); the single structured
   log record has severity `.warn`, outcome `limit_breach`, usage availability `partial`,
   trailing-usage `false`, SSE event count 2 and response byte count 101; and the ended
   `llm.attempt` span has status `.error` and the same closed outcome, availability,
   trailing-usage, SSE and response-byte attributes.

Only the exit status, the exact `PASS` lines above, the final `PASS otel` line, and the absence of
`FAIL` lines are asserted; span-id values, the number of `PASS` lines, build-log wording and check
binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary showing that
observation truncation and terminal facts (outcome category, usage availability/completeness,
trailing-usage flag, SSE event count, response byte count, usage role) are exported as separate
closed attributes and log fields alongside counters, never folding truncation into or erasing
observed known usage counts.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package with `LlmOtel.Adapter`, `LlmOtel.Attributes`, `LlmOtel.Queue`, `otel-check`,
and `tests/otel/run.sh` is absent under any name at that revision.
