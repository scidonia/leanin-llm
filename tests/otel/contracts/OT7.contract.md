# OT7 — The otel-leanin adapter exports only configured deployment and model labels and never raw caller model strings

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface. Its `LlmOtel.Config` maps deployment ids to configured model labels, and
its `otel-check` executable runs the `terminal-labels` scenario against recording telemetry.
`tests/otel/run.sh terminal-labels` builds `otel-check` by name through Lake, runs `otel-check
terminal-labels`, and exits nonzero on any failed assertion.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/otel/run.sh terminal-labels
```

### OT7 — Only configured deployment-id and model-label mappings are exported on spans, logs and counters

**Actor.** A developer or CI invocation at the repository root in the pinned Nix dev shell,
invoking the `terminal-labels` scenario of `tests/otel/run.sh`; the suite builds the package check
executable `otel-check` by name through Lake under `packages/otel-leanin` and runs `otel-check
terminal-labels`, which prints `PASS`/`FAIL` assertion lines and exits nonzero on any failed
assertion.

**Boundary.** The repository-root command `tests/otel/run.sh terminal-labels` and its exit status
and report, over the committed package and check artifacts it builds and runs:
`packages/otel-leanin/LlmOtel.lean`, `packages/otel-leanin/LlmOtel/Config.lean`,
`packages/otel-leanin/LlmOtel/Queue.lean`, `packages/otel-leanin/LlmOtel/Attributes.lean`,
`packages/otel-leanin/LlmOtel/Adapter.lean`, `packages/otel-leanin/check/OtelCheck.lean`, and
`tests/otel/run.sh`, against the root `Llm.Instrumentation.Hooks` and
`Llm.Lifecycle.Observation` interfaces (`Llm/Instrumentation.lean`, `Llm/Lifecycle.lean`). No
external system, network, collector, model, or real clock is reached.

**Given.** The optional `packages/otel-leanin` package exposes validated `LlmOtel.Config` built
with `modelLabels = [("dep-a", "label-a"), ("dep-b", "label-b")]` (queue capacity 4), and
`LlmOtel.Adapter` over a supplied `Otel.Telemetry` with a bounded terminal-emission queue. The
check uses the recording tracer, recording `Otel.LogSink`-backed logger and recording meter
counters with deterministic ids, fixed clock and mutex-captured ended spans, log records and
counter records. Observations carry raw caller `requestedModel` and `observedModel` strings
(`raw-requested-model-canary`, `raw-observed-model-canary`), mapped, unmapped and invalid
deployment ids. No fixture file is added; the committed package and check files are the scenario
inputs.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh terminal-labels`.

**Then.** The command exits 0; its stdout ends with the exact line `PASS terminal-labels` followed
by `PASS otel` as the last non-empty stdout line, and neither stdout nor stderr contains a line
beginning with `FAIL`. Its stdout contains each of these exact lines:

- `PASS terminal-labels: configured deployment id and model label are exported on span, log and usage counters`
- `PASS terminal-labels: raw requestedModel and observedModel strings are never exported`
- `PASS terminal-labels: an unmapped deployment id emits no model label and raw model strings stay absent`
- `PASS terminal-labels: an invalid deployment id is omitted from span, log and counters`

The scenario report carries these relational bindings, each established over recording captures
after `Adapter.flush`:

1. **Configured label relation.** For a mapped deployment id `dep-a`, the ended `llm.attempt`
   span, the single structured log record and every captured usage counter record carry the
   deployment-id attribute `llm.deployment.id = dep-a` and the configured model-label attribute
   `llm.model.label = label-a`; the log body is the fixed string `llm attempt terminal`.
2. **Raw model omission.** The raw caller strings `raw-requested-model-canary` and
   `raw-observed-model-canary` placed in the observation's `requestedModel` and `observedModel`
   fields are absent from every captured span (name, attributes, status message, events), every
   captured log record (severity text, body, attributes) and every captured counter record (name,
   attributes, value).
3. **Unmapped deployment id.** For `dep-unmapped`, the ended attempt span, the structured log and
   every captured counter carry `llm.deployment.id = dep-unmapped` and no `llm.model.label`
   attribute; the raw requested/observed model canaries stay absent.
4. **Invalid deployment id.** For the invalid id `CANARY_DEPLOYMENT!/INVALID`, the ended attempt
   span, the structured log and every captured counter carry no `llm.deployment.id` and no
   `llm.model.label` attribute, the canary substring `CANARY_DEPLOYMENT` is absent from all
   captured spans, logs and counters, and the raw requested/observed model canaries stay absent.

Only the exit status, the exact `PASS` lines above, the final `PASS otel` line, and the absence of
`FAIL` lines are asserted; span-id values, the number of `PASS` lines, build-log wording and check
binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary showing that model
labels exported on spans, logs and counters come only from configured deployment-model mappings in
validated `Config`, are bounded, and that raw caller/observed model strings and invalid deployment
ids are never emitted.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package with `LlmOtel.Config.modelLabels`, `LlmOtel.Adapter`, `otel-check`, and
`tests/otel/run.sh` is absent under any name at that revision.
