# OT8 — The otel-leanin adapter exports no raw request, response, credentials, model or deployment content

The `packages/otel-leanin` package is the optional OpenTelemetry adapter for the root `Llm`
lifecycle hook surface. Its `LlmOtel.Adapter` exports closed attributes, status and fixed log
bodies without raw content, and its `otel-check` executable runs the `terminal-privacy` scenario
against recording telemetry. `tests/otel/run.sh terminal-privacy` builds `otel-check` by name
through Lake, runs `otel-check terminal-privacy`, and exits nonzero on any failed assertion.

Command (from the repository root), with heavy builds serialized:

```bash
flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash tests/otel/run.sh terminal-privacy
```

### OT8 — Provider errors and refusals export closed facts while canary content is absent from spans, logs and counters

**Actor.** A developer or CI invocation at the repository root in the pinned Nix dev shell,
invoking the `terminal-privacy` scenario of `tests/otel/run.sh`; the suite builds the package check
executable `otel-check` by name through Lake under `packages/otel-leanin` and runs `otel-check
terminal-privacy`, which prints `PASS`/`FAIL` assertion lines and exits nonzero on any failed
assertion.

**Boundary.** The repository-root command `tests/otel/run.sh terminal-privacy` and its exit status
and report, over the committed package and check artifacts it builds and runs:
`packages/otel-leanin/LlmOtel.lean`, `packages/otel-leanin/LlmOtel/Config.lean`,
`packages/otel-leanin/LlmOtel/Queue.lean`, `packages/otel-leanin/LlmOtel/Attributes.lean`,
`packages/otel-leanin/LlmOtel/Adapter.lean`, `packages/otel-leanin/check/OtelCheck.lean`, and
`tests/otel/run.sh`, against the root `Llm.Instrumentation.Hooks` and
`Llm.Lifecycle.Observation` interfaces (`Llm/Instrumentation.lean`, `Llm/Lifecycle.lean`). No
external system, network, collector, model, or real clock is reached.

**Given.** The optional `packages/otel-leanin` package exposes validated `LlmOtel.Config` with
deployment `dep-b` mapped to `label-b` (queue capacity 4), and `LlmOtel.Adapter` over a supplied
`Otel.Telemetry` with a bounded terminal-emission queue. The check uses the recording tracer,
recording `Otel.LogSink`-backed logger and recording meter counters with deterministic ids, fixed
clock and mutex-captured ended spans, log records and counter records. Two observations carry
canary strings in every non-exportable field: a `providerError` outcome `(some 429) (some
"CANARY_PROVIDER_CODE")` with `requestedModel` containing `CANARY_REQUESTED_MODEL`, `CANARY_URL`,
`CANARY_HEADER`, `CANARY_CREDENTIAL`, `CANARY_PAYLOAD`, `observedModel := some
"CANARY_OBSERVED_MODEL"`, complete usage and deployment `dep-b`; and a `refused` outcome
`{ code := .invalidModel, param := some "CANARY_REFUSAL_PARAM" }` with an invalid deployment id
`CANARY_DEPLOYMENT!/bad`, partial usage and the same raw request/observed text. No fixture file is
added; the committed package and check files are the scenario inputs.

**When.** From the repository root the invocation runs the focused command above:
`tests/otel/run.sh terminal-privacy`.

**Then.** The command exits 0; its stdout ends with the exact line `PASS terminal-privacy` followed
by `PASS otel` as the last non-empty stdout line, and neither stdout nor stderr contains a line
beginning with `FAIL`. Its stdout contains each of these exact lines:

- `PASS terminal-privacy: closed outcomes, provider status and configured model labels are present as affirmative controls`
- `PASS terminal-privacy: the privacy detector finds canaries in span, status-body, log-body, log-attribute and counter controls`
- `PASS terminal-privacy: requested/observed model, URL, header, credential, payload and deployment canaries are absent from spans, logs and counters`
- `PASS terminal-privacy: provider error code and refusal param canaries are absent while closed outcomes and provider status remain`
- `PASS terminal-privacy: span status messages are empty, log bodies are fixed and no exception events are recorded`

The scenario report carries these relational bindings, each established over recording captures
after `Adapter.flush` of the two exchanges:

1. **Affirmative closed-fact controls.** The ended provider-error `llm.attempt` span has status
   `.error`, provider-status attribute 429, deployment id `dep-b` and model label `label-b`; its
   structured log record has outcome `provider_error`, provider-status 429, deployment id `dep-b`
   and model label `label-b`; the refusal log record has outcome `refused`; all six provider-error
   counters carry provider-status 429 and the single refusal counter carries outcome `refused`.
2. **Detector-validity controls.** Synthetic control records consisting of one span (attribute
   canary `CANARY_REQUESTED_MODEL`, status-message canary `CANARY_PROVIDER_CODE`), one log record
   (body canary `CANARY_REFUSAL_PARAM`, attribute canary `CANARY_URL`) and one counter record
   (attribute canary `CANARY_OBSERVED_MODEL`) are all found by the same span/log/counter canary
   detectors used on the captured exports, establishing that the detectors fire on span
   attributes, span status messages, log bodies, log attributes and counter attributes.
3. **Canary absence across spans, logs and counters.** The nine canaries
   `CANARY_REQUESTED_MODEL`, `CANARY_OBSERVED_MODEL`, `CANARY_PROVIDER_CODE`,
   `CANARY_REFUSAL_PARAM`, `CANARY_URL`, `CANARY_HEADER`, `CANARY_CREDENTIAL`, `CANARY_PAYLOAD`
   and `CANARY_DEPLOYMENT` are each absent from every captured span (name, attributes, status
   message, events), every captured log record (severity text, body, attributes) and every
   captured counter record (name, attributes, value) across both exchanges.
4. **Error code and refusal parameter absence.** The provider error code string
   `CANARY_PROVIDER_CODE` and refusal parameter `CANARY_REFUSAL_PARAM` are absent from all spans,
   logs and counters while the closed outcome categories and provider status 429 remain present.
5. **Empty status messages, fixed log bodies and no exception events.** Every captured span has
   an empty status message and no events; every captured log record has body exactly
   `llm attempt terminal` and severity `.error`; exactly four spans (two ingress, two attempt) and
   two log records are captured.

Only the exit status, the exact `PASS` lines above, the final `PASS otel` line, and the absence of
`FAIL` lines are asserted; span-id values, the number of `PASS` lines, build-log wording and check
binary hashes are not.

**Why.** A consumer of the optional adapter needs one reproducible boundary showing that no span,
log, metric or counter export contains raw request/response content, URLs, headers, credentials,
arbitrary exception text, provider error code strings or refusal `param` values, with canary
detectors finding none and affirmative same-run controls proving the detectors work.

**Reachability.** `new surface` at base `4a6d4a88a2c8bfeb0f59f9c7851f0957b60b864c`: the
`otel-leanin` package with `LlmOtel.Adapter`, `LlmOtel.Attributes`, `LlmOtel.Queue`, `otel-check`,
and `tests/otel/run.sh` is absent under any name at that revision.
