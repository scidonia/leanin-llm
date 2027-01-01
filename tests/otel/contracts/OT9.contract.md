# OT9 — The otel-leanin adapter queue reports accepted, overflow and shutdown drops, drains on flush, and shuts down idempotently

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface. Its `LlmOtel.Adapter` runs terminal emission work on a bounded queue and
reports queue statistics from `Otel.ExportQueueStats`; its `otel-check` executable runs the
`queue-pressure` scenario against recording telemetry. `tests/otel/run.sh queue-pressure` builds
`otel-check` by name through Lake, runs `otel-check queue-pressure`, and exits nonzero on any
failed assertion.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/otel/run.sh queue-pressure
```

### OT9 — Bounded queue pressure and shutdown accounting with non-blocking hooks and contained worker failure

**Actor.** A developer or CI invocation at the repository root in the pinned Nix dev shell,
invoking the `queue-pressure` scenario of `tests/otel/run.sh`; the suite builds the package check
executable `otel-check` by name through Lake under `packages/otel-leanin` and runs `otel-check
queue-pressure`, which prints `PASS`/`FAIL` assertion lines and exits nonzero on any failed
assertion.

**Boundary.** The repository-root command `tests/otel/run.sh queue-pressure` and its exit status
and report, over the committed package and check artifacts it builds and runs:
`packages/otel-leanin/LlmOtel.lean`, `packages/otel-leanin/LlmOtel/Config.lean`,
`packages/otel-leanin/LlmOtel/Queue.lean`, `packages/otel-leanin/LlmOtel/Attributes.lean`,
`packages/otel-leanin/LlmOtel/Adapter.lean`,
`packages/otel-leanin/check/OtelCheck.lean`, and `tests/otel/run.sh`, against the root
`Llm.Instrumentation.Hooks` and `Llm.Lifecycle.Observation` interfaces
(`Llm/Instrumentation.lean`, `Llm/Lifecycle.lean`). No external system, network, collector,
model, or real clock is reached.

**Given.** The optional `packages/otel-leanin` package exposes validated `LlmOtel.Config` with
queue capacity 2 (`LlmOtel.Config.create false [("dep-a", "label-a"), ("dep-b", "label-b")] 2`)
and `LlmOtel.Adapter` over a supplied `Otel.Telemetry` with a bounded terminal-emission queue.
The check uses the recording tracer, recording `Otel.LogSink`-backed logger and a gated recording
meter whose counter `record` blocks at a mutex/condvar gate after signaling entry, with
deterministic ids, fixed clock and mutex-captured ended spans, log records, counter records and
sink flush/shutdown call counts. Six exchanges are driven: one accepted exchange blocks the
worker inside its consumer while five further exchanges are enqueued against capacity 2 (one
pending, four dropped). A second adapter uses queue capacity 4 and a throwing recording meter
whose exception carries `CANARY_QUEUE_CONSUMER_EXCEPTION`. No fixture file is added; the committed
package and check files are the scenario inputs.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh queue-pressure`.

**Then.** The command exits 0; its stdout ends with the exact line `PASS queue-pressure` followed
by `PASS otel` as the last non-empty stdout line, and neither stdout nor stderr contains a line
beginning with `FAIL`. Its stdout contains each of these exact lines:

- `PASS queue-pressure: while the worker is blocked every hook returns and all ingress/attempt spans end normally`
- `PASS queue-pressure: queue pressure counts accepted at capacity, overflow drops as attempts minus capacity and no failed records`
- `PASS queue-pressure: flush drains accepted tasks with exportedRecords at capacity and no pending records`
- `PASS queue-pressure: adapter shutdown drains and stops one worker without flushing or shutting down telemetry handles`
- `PASS queue-pressure: an attempt after shutdown returns normally, ends spans and counts a shutdown drop`
- `PASS queue-pressure: a second adapter shutdown is idempotent and stops no second worker`
- `PASS queue-pressure: the application-owned logger remains usable after adapter shutdown`
- `PASS queue-pressure: a throwing counter record is contained by the worker with failed batch and record accounting`
- `PASS queue-pressure: the worker exception text is absent from captured spans and logs`

The scenario report carries these relational bindings, each established by the named assertion
in `check/OtelCheck.lean` over the queue statistics and recording captures:

1. **Blocked-worker non-blocking admission relation.** While the gate holds the worker inside one
   accepted task's consumer, all six exchanges' hooks return normally, the gate recorded exactly
   one entry, and all twelve ingress/attempt spans end with status `.ok`; the queue statistics
   report `accepted = 2` (equal to configuration capacity), `pendingRecords + inFlightRecords = 2`,
   `overflowDrops = 4` (attempts minus capacity), and `failedRecords = 0`, `failedBatches = 0`,
   `shutdownDrops = 0`.
2. **Flush drain relation.** After the gate is released and `Adapter.flush` returns,
   `exportedRecords = 2`, `pendingRecords = 0`, `inFlightRecords = 0`, `overflowDrops = 4`,
   `failedRecords = 0`, and the captures hold exactly two log records and two counter records
   (one per accepted task).
3. **Shutdown ownership and idempotence relation.** `Adapter.shutdown` leaves `stopped = true`,
   `shutdownRequested = true`, `workerStops = 1`, while the telemetry logger sink's `flush` and
   `shutdown` call counts remain zero after both flush and shutdown; a second `Adapter.shutdown`
   leaves the statistics unchanged with `workerStops = 1`; an exchange after shutdown returns
   normally, ends two more spans, and increments `shutdownDrops` to 1 while `accepted` stays 2 and
   `exportedRecords` stays 2; a direct application log call after adapter shutdown still adds one
   captured log record (total 3).
4. **Worker consumer failure relation.** For the capacity-4 adapter with a throwing counter
   record, hooks return normally, two spans end, `accepted = 1`, `failedBatches = 1`,
   `failedRecords = 1`, `exportedRecords = 0`, `pendingRecords = 0`, `inFlightRecords = 0`, and no
   log records are captured.
5. **Exception-text absence with detector control.** The exception text
   `CANARY_QUEUE_CONSUMER_EXCEPTION` is absent from every captured span and log record, checked by
   the same `spansContain`/`logsContain` canary detectors used on the other scenarios.

Only the exit status, the exact `PASS` lines above, the final `PASS otel` line, and the absence of
`FAIL` lines are asserted; span-id values, the number of `PASS` lines, build-log wording and check
binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary showing that the
bounded queue reports accepted, `overflowDrops` and `shutdownDrops` accounting from
`Otel.ExportQueueStats`; saturation or shutdown drops terminal emission tasks without failing or
blocking inference hooks; `flush` drains accepted tasks; and `shutdown` is idempotent.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package with `LlmOtel.Adapter`, `LlmOtel.Queue`, `LlmOtel.Config`, `otel-check` and
`tests/otel/run.sh` is absent under any name at that revision.
