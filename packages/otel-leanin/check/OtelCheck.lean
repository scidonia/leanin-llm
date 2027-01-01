import Llm
import LlmOtel
import Otel
import Std.Sync

/-!
The behavior check executable of the `otel-leanin` package. Its scenarios exercise the public
`LlmOtel` surface and print `PASS <scenario>` or `FAIL <scenario>: <detail>` lines; a failed
assertion exits nonzero. With no scenario argument it runs every scenario implemented so far.

The recording tracer uses `Otel.Span.start` and a mutex-captured `SpanData` export queue, giving
deterministic span ids and trace ids with no collector I/O.

Scenarios: config, spans, http-spans, terminal-usage, terminal-labels, terminal-privacy,
terminal-truncation.
-/

namespace OtelCheck

open Llm.Instrumentation
open Llm.Deployment
open Llm.Lifecycle
open Llm.Usage

/-- The package's instrumentation surface compiles against the pinned `leanin-otel-api` `v0.4.0`
and the root `Llm.Instrumentation.Hooks` surface. -/
private def surfaceControl : Otel.Telemetry × Llm.Instrumentation.Hooks :=
  ({}, Llm.Instrumentation.Hooks.noop)

/-- The inputs of one recording span start, captured for start-attribute assertions. -/
private structure RecordingStart where
  name : String
  kind : Otel.SpanKind
  attributes : Otel.Attributes

/-- The mutex-protected recording state: deterministic id counters, observed starts and the
span data offered to the export queue by `Span.endSpan`. -/
private structure RecordingState where
  nextTrace : UInt64 := 1
  nextSpan : UInt64 := 1
  starts : List RecordingStart := []
  spans : List Otel.SpanData := []

private def recordingExportQueue (state : Std.Mutex RecordingState) :
    Otel.ExportQueue Otel.SpanData :=
  { enqueue := fun data => do
      state.atomically do
        let st ← get
        set { st with spans := st.spans ++ [data] }
      pure true
    flush := pure ()
    shutdown := pure ()
    stats := do
      let count ← state.atomically do pure (← get).spans.length
      pure ({ accepted := count } : Otel.ExportQueueStats) }

/-- A recording tracer: starts real recording `Otel.Span` handles with deterministic nonzero
contexts, inheriting the parent trace id and recording the parent span id when a valid parent
context is supplied. -/
private def recordingTracer (state : Std.Mutex RecordingState) : Otel.Tracer :=
  { isInert := false
    startSpanImpl := fun name parent kind attributes _links => do
      let queue := recordingExportQueue state
      let (context, parentSpanId) ← state.atomically do
        let st ← get
        let spanId : Otel.SpanId := ⟨st.nextSpan⟩
        let traceId : Otel.TraceId :=
          match parent with
          | some p => p.traceId
          | none => { hi := st.nextTrace, lo := st.nextTrace }
        let nextTrace : UInt64 :=
          match parent with
          | some _ => st.nextTrace
          | none => st.nextTrace + 1
        set { st with
          nextSpan := st.nextSpan + 1
          nextTrace := nextTrace
          starts := st.starts ++
            [({ name := name, kind := kind, attributes := attributes } : RecordingStart)] }
        pure (({ traceId := traceId, spanId := spanId, flags := 1, traceState := "" } :
            Otel.SpanContext), parent.map (fun p => p.spanId))
      Otel.Span.start {
        context := context
        name := name
        startUnixNano := 0
        parentSpanId := parentSpanId
        kind := kind
        attributes := attributes
        recording := true
        exportQueue := some queue } }

private def freshRecording : IO (Std.Mutex RecordingState × Otel.Tracer) := do
  let state ← Std.Mutex.new ({} : RecordingState)
  pure (state, recordingTracer state)

private def capturedSpans (state : Std.Mutex RecordingState) : IO (List Otel.SpanData) :=
  state.atomically do pure (← get).spans

private def capturedStarts (state : Std.Mutex RecordingState) : IO (List RecordingStart) :=
  state.atomically do pure (← get).starts

private def attrsString? (attributes : Otel.Attributes) (key : String) : Option String :=
  match Otel.Attributes.find? attributes key with
  | some (.string value) => some value
  | _ => none

private def attrsBool? (attributes : Otel.Attributes) (key : String) : Option Bool :=
  match Otel.Attributes.find? attributes key with
  | some (.bool value) => some value
  | _ => none

private def attrsInt? (attributes : Otel.Attributes) (key : String) : Option Int :=
  match Otel.Attributes.find? attributes key with
  | some (.int value) => some value
  | _ => none

private def makeConfig (httpSpansEnabled : Bool) : IO LlmOtel.Config := do
  match LlmOtel.Config.create httpSpansEnabled
      [("dep-a", "label-a"), ("dep-b", "label-b")] 4 with
  | .ok config => pure config
  | .error message => throw (IO.userError message)

private def ingressFacts (surface : Surface) : IngressFacts :=
  { surface := surface }

private def attemptFacts (deploymentId : Option String) (operation : Operation)
    (mode : Mode) (usageRole : UsageRole) (parent : Option IngressHandle) : AttemptFacts :=
  { provider := ProviderId.deepSeek
    operation := operation
    mode := mode
    usageRole := usageRole
    deploymentId := deploymentId
    parent := parent }

private def terminalObservation (deploymentId : Option String)
    (outcome : AttemptOutcome) : Observation :=
  { provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "requested-model"
    deploymentId := deploymentId
    observedModel := none
    usageRole := .owner
    outcome := outcome
    usage := UsageReport.empty
    cost := none
    sseEvents := 3
    trailingUsage := false
    responseBytes := 120 }

private def expectedConcurrentSurface (deploymentId : String) : Option String :=
  let pairs := (List.range 8).map fun index =>
    (s!"dep-{index}", if index % 2 == 0 then "client" else "gateway")
  (pairs.find? (fun pair => pair.1 == deploymentId)).map (·.2)

private def checkConfig : IO Bool := do
  let ok ← IO.mkRef true
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL config: {label}: {detail}"
    ok.set false
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS config: {label}"

  let default := LlmOtel.Config.default
  if default.httpSpansEnabled == false && default.modelLabels.isEmpty
      && default.queueCapacity == 256 then
    pass "the default configuration disables HTTP spans, has no labels and capacity 256"
  else
    fail "the default configuration disables HTTP spans, has no labels and capacity 256"
      s!"httpSpansEnabled={default.httpSpansEnabled}, labels={default.modelLabels.length}, capacity={default.queueCapacity}"

  match LlmOtel.Config.create false [("deepseek-chat-main", "deepseek-chat Label_1.v2")] 8 with
  | .error message => fail "a valid configuration is accepted" message
  | .ok config =>
      if config.httpSpansEnabled == false
          && config.modelLabels == [("deepseek-chat-main", "deepseek-chat Label_1.v2")]
          && config.queueCapacity == 8 then
        pass "a valid configuration preserves its fields"
      else
        fail "a valid configuration preserves its fields" s!"{reprStr config}"

  let rejected (label : String) (result : Except String LlmOtel.Config)
      (forbidden : List String) : IO Unit := do
    match result with
    | .ok _ => fail label "configuration was accepted"
    | .error message =>
        if forbidden.any fun value => (message.splitOn value).length > 1 then
          fail label s!"error echoed a configuration value: {message}"
        else if message.isEmpty then
          fail label "error message is empty"
        else
          pass label

  let longId := String.ofList (List.replicate 65 'a')
  let longLabel := String.ofList (List.replicate 129 'a')
  let nonAscii := String.ofList ['m', 'o', 'd', Char.ofNat 233, 'l', 'e']
  rejected "an empty deployment id is refused"
    (LlmOtel.Config.create false [("", "model")] 1) []
  rejected "a deployment id longer than 64 characters is refused"
    (LlmOtel.Config.create false [(longId, "model")] 1) [longId]
  rejected "a deployment id with a disallowed character is refused"
    (LlmOtel.Config.create false [("SECRETCANARYID!", "model")] 1) ["SECRETCANARYID", "!"]
  rejected "a duplicate deployment id is refused"
    (LlmOtel.Config.create false [("SECRETDUPID", "a"), ("SECRETDUPID", "b")] 1)
    ["SECRETDUPID"]
  rejected "an empty model label is refused"
    (LlmOtel.Config.create false [("deployment", "")] 1) []
  rejected "a model label longer than 128 UTF-8 bytes is refused"
    (LlmOtel.Config.create false [("deployment", longLabel)] 1) [longLabel]
  rejected "a model label with a non-printable character is refused"
    (LlmOtel.Config.create false [("deployment", "SECRETLABEL\t")] 1) ["SECRETLABEL"]
  rejected "a model label with a non-ASCII character is refused"
    (LlmOtel.Config.create false [("deployment", nonAscii)] 1) [nonAscii]
  rejected "a zero queue capacity is refused"
    (LlmOtel.Config.create false [] 0) []
  ok.get

private def checkSpans : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS spans: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL spans: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let config ← makeConfig false

  -- One exchange: live start handles, matching end correlation, parent-child context and
  -- closed attributes.
  let (state1, tracer1) ← freshRecording
  let adapter1 ← LlmOtel.Adapter.create config { tracer := tracer1 }
  let hooks1 := LlmOtel.Adapter.hooks adapter1
  let ingress1 ← hooks1.ingressStart (ingressFacts .client)
  let attempt1 ← hooks1.attemptStart
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress1))
  let ingressToken1 := IngressHandle.token? ingress1
  let attemptToken1 := AttemptHandle.token? attempt1
  let liveSpans ← capturedSpans state1
  let starts1 ← capturedStarts state1
  expect "start returns token-carrying handles and leaves the spans live until end"
    (ingressToken1.isSome && attemptToken1.isSome
      && ingressToken1 != attemptToken1 && liveSpans.isEmpty && starts1.length == 2)
    s!"ingress={reprStr ingressToken1}, attempt={reprStr attemptToken1}, ended={liveSpans.length}, starts={starts1.length}"
  let ingressStartOnly :=
    match starts1 with
    | [first, second] =>
        first.name == "llm.ingress" && first.kind == .server
          && first.attributes == [(LlmOtel.attrSurface, Otel.Value.string "client")]
          && second.name == "llm.attempt" && second.kind == .client
          && attrsString? second.attributes LlmOtel.attrProvider == some "deepseek"
          && attrsString? second.attributes LlmOtel.attrOperation == some "chat_completions"
          && attrsString? second.attributes LlmOtel.attrMode == some "stream"
          && attrsString? second.attributes LlmOtel.attrUsageRole == some "owner"
          && attrsString? second.attributes LlmOtel.attrDeploymentId == some "dep-a"
          && attrsString? second.attributes LlmOtel.attrModelLabel == some "label-a"
    | _ => false
  expect "ingress start carries only the closed surface and attempt start carries closed facts"
    ingressStartOnly "start attributes did not match the closed mapping"

  hooks1.attemptEnd attempt1 (terminalObservation (some "dep-a") .success)
  hooks1.ingressEnd ingress1 { outcome := .completed, mode := some .stream }
  let spans1 ← capturedSpans state1
  let ingressSpan? := spans1.find? (fun span => span.name == "llm.ingress")
  let attemptSpan? := spans1.find? (fun span => span.name == "llm.attempt")
  expect "one ingress server span and one attempt client span end with ok status"
    (spans1.length == 2
      && match ingressSpan?, attemptSpan? with
         | some ingressSpan, some attemptSpan =>
             ingressSpan.kind == .server && attemptSpan.kind == .client
               && ingressSpan.status.code == .ok && attemptSpan.status.code == .ok
         | _, _ => false)
    s!"ended={spans1.length}"
  let pairCorrelated :=
    match ingressSpan?, attemptSpan? with
    | some ingressSpan, some attemptSpan =>
        attemptSpan.parentSpanId == some ingressSpan.ctx.spanId
          && attemptSpan.ctx.traceId == ingressSpan.ctx.traceId
          && attemptSpan.ctx.spanId != ingressSpan.ctx.spanId
    | _, _ => false
  expect "attempt parent span id equals the ingress span id and the trace id propagates"
    pairCorrelated "parent/child context relation did not hold"
  let ingressClosedAttrs :=
    match ingressSpan? with
    | none => false
    | some ingressSpan =>
        attrsString? ingressSpan.attributes LlmOtel.attrSurface == some "client"
          && attrsString? ingressSpan.attributes LlmOtel.attrOutcome == some "completed"
          && attrsString? ingressSpan.attributes LlmOtel.attrMode == some "stream"
  expect "ingress end records the closed outcome and mode"
    ingressClosedAttrs "ingress end attributes missing"
  let attemptClosedAttrs :=
    match attemptSpan? with
    | none => false
    | some attemptSpan =>
        attrsString? attemptSpan.attributes LlmOtel.attrOutcome == some "success"
          && attrsString? attemptSpan.attributes LlmOtel.attrUsageAvailability == some "unknown"
          && attrsBool? attemptSpan.attributes LlmOtel.attrTrailingUsage == some false
          && attrsInt? attemptSpan.attributes LlmOtel.attrSseEvents == some 3
          && attrsInt? attemptSpan.attributes LlmOtel.attrResponseBytes == some 120
  expect "attempt end records closed terminal facts from the observation"
    attemptClosedAttrs "attempt end attributes missing"

  -- Duplicate, unknown and default handles are no-ops.
  hooks1.attemptEnd attempt1 (terminalObservation (some "dep-a") .transportFailure)
  hooks1.attemptEnd (AttemptHandle.ofToken 999999)
    (terminalObservation (some "dep-a") .success)
  hooks1.attemptEnd AttemptHandle.none (terminalObservation (some "dep-a") .success)
  hooks1.ingressEnd ingress1 { outcome := .failed }
  hooks1.ingressEnd (IngressHandle.ofToken 999999) { outcome := .failed }
  hooks1.ingressEnd IngressHandle.none { outcome := .failed }
  let spans1After ← capturedSpans state1
  expect "duplicate, unknown and default handles never end a span a second time"
    (spans1After == spans1)
    s!"span count changed from {spans1.length} to {spans1After.length}"

  -- Missing and unknown parents start root attempt spans.
  let rootAttempt ← hooks1.attemptStart
    (attemptFacts (some "dep-b") .responses .finite .relay none)
  let unknownParentAttempt ← hooks1.attemptStart
    (attemptFacts none .messages .finite .owner (some (IngressHandle.ofToken 999999)))
  hooks1.attemptEnd rootAttempt (terminalObservation (some "dep-b") .success)
  hooks1.attemptEnd unknownParentAttempt (terminalObservation none .cancelled)
  let spansWithRoot ← capturedSpans state1
  let rootSpans := spansWithRoot.filter (fun span => span.name == "llm.attempt")
  let rootSpan? := rootSpans.find? fun span =>
    attrsString? span.attributes LlmOtel.attrDeploymentId == some "dep-b"
  let unknownParentSpan? := rootSpans.find? fun span =>
    (attrsString? span.attributes LlmOtel.attrDeploymentId).isNone
  let rootParentsNone :=
    match rootSpan?, unknownParentSpan? with
    | some rootSpan, some unknownSpan =>
        rootSpan.parentSpanId == none && unknownSpan.parentSpanId == none
          && unknownSpan.status.code == .error
          && attrsString? unknownSpan.attributes LlmOtel.attrOutcome == some "cancelled"
    | _, _ => false
  expect "absent and unknown parent handles start root attempts and closed outcomes set status"
    (spansWithRoot.length == 4 && rootParentsNone)
    s!"spans={spansWithRoot.length}"
  LlmOtel.Adapter.shutdown adapter1

  -- Two interleaved exchanges keep independent handles and parents.
  let (state2, tracer2) ← freshRecording
  let adapter2 ← LlmOtel.Adapter.create config { tracer := tracer2 }
  let hooks2 := LlmOtel.Adapter.hooks adapter2
  let ingressA ← hooks2.ingressStart (ingressFacts .client)
  let ingressB ← hooks2.ingressStart (ingressFacts .gateway)
  let attemptA ← hooks2.attemptStart
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingressA))
  let attemptB ← hooks2.attemptStart
    (attemptFacts (some "dep-b") .responses .finite .relay (some ingressB))
  hooks2.attemptEnd attemptB (terminalObservation (some "dep-b") .success)
  hooks2.attemptEnd attemptA (terminalObservation (some "dep-a") .success)
  hooks2.ingressEnd ingressB { outcome := .completed, mode := some .finite }
  hooks2.ingressEnd ingressA { outcome := .completed, mode := some .stream }
  let spans2 ← capturedSpans state2
  let interIngressA? := spans2.find? fun span =>
    span.name == "llm.ingress"
      && attrsString? span.attributes LlmOtel.attrSurface == some "client"
  let interIngressB? := spans2.find? fun span =>
    span.name == "llm.ingress"
      && attrsString? span.attributes LlmOtel.attrSurface == some "gateway"
  let interAttemptA? := spans2.find? fun span =>
    span.name == "llm.attempt"
      && attrsString? span.attributes LlmOtel.attrDeploymentId == some "dep-a"
  let interAttemptB? := spans2.find? fun span =>
    span.name == "llm.attempt"
      && attrsString? span.attributes LlmOtel.attrDeploymentId == some "dep-b"
  let tokensDistinct2 :=
    let tokens := [IngressHandle.token? ingressA, IngressHandle.token? ingressB,
      AttemptHandle.token? attemptA, AttemptHandle.token? attemptB]
    tokens.all (fun token => token.isSome)
      && tokens.all (fun token => (tokens.filter (· == token)).length == 1)
  let interleavedParentsMatch :=
    match interIngressA?, interIngressB?, interAttemptA?, interAttemptB? with
    | some ingressA, some ingressB, some attemptA, some attemptB =>
        attemptA.parentSpanId == some ingressA.ctx.spanId
          && attemptA.ctx.traceId == ingressA.ctx.traceId
          && attemptB.parentSpanId == some ingressB.ctx.spanId
          && attemptB.ctx.traceId == ingressB.ctx.traceId
          && ingressA.ctx.traceId != ingressB.ctx.traceId
          && ingressA.ctx.spanId != ingressB.ctx.spanId
    | _, _, _, _ => false
  expect "two interleaved exchanges keep independent handles and parent contexts"
    (spans2.length == 4 && tokensDistinct2 && interleavedParentsMatch)
    s!"spans={spans2.length}, distinctTokens={tokensDistinct2}, parents={interleavedParentsMatch}"
  LlmOtel.Adapter.shutdown adapter2

  -- Eight concurrent exchanges keep distinct handles and resolve their own parent ingress span.
  let (state3, tracer3) ← freshRecording
  let adapter3 ← LlmOtel.Adapter.create config { tracer := tracer3 }
  let hooks3 := LlmOtel.Adapter.hooks adapter3
  let exchange (index : Nat) : IO (Option USize × Option USize) := do
    let surface : Surface := if index % 2 == 0 then .client else .gateway
    let deploymentId := s!"dep-{index}"
    let ingress ← hooks3.ingressStart (ingressFacts surface)
    let attempt ← hooks3.attemptStart
      (attemptFacts (some deploymentId) .chatCompletions .stream .owner (some ingress))
    hooks3.attemptEnd attempt (terminalObservation (some deploymentId) .success)
    hooks3.ingressEnd ingress { outcome := .completed, mode := some .stream }
    pure (IngressHandle.token? ingress, AttemptHandle.token? attempt)
  let tasks ← (List.range 8).mapM fun index =>
    IO.asTask (exchange index) _root_.Task.Priority.dedicated
  let results ← tasks.mapM fun task => do
    match ← IO.wait task with
    | .ok value => pure value
    | .error error => throw error
  let allTokens := results.flatMap fun pair =>
    match pair with
    | (some ingressToken, some attemptToken) => [ingressToken, attemptToken]
    | _ => []
  let concurrentTokensOk :=
    results.length == 8 && allTokens.length == 16
      && allTokens.all fun token => (allTokens.filter (· == token)).length == 1
  let spans3 ← capturedSpans state3
  let ingressSpans3 := spans3.filter fun span => span.name == "llm.ingress"
  let attemptSpans3 := spans3.filter fun span => span.name == "llm.attempt"
  let parentIds := attemptSpans3.filterMap (·.parentSpanId)
  let concurrentParentsOk :=
    attemptSpans3.all fun attemptSpan =>
      let deploymentId? := attrsString? attemptSpan.attributes LlmOtel.attrDeploymentId
      match deploymentId?, attemptSpan.parentSpanId with
      | some deploymentId, some parentId =>
          match ingressSpans3.find? (fun span => span.ctx.spanId == parentId) with
          | some ingressSpan =>
              match expectedConcurrentSurface deploymentId with
              | some expectedSurface =>
                  attrsString? ingressSpan.attributes LlmOtel.attrSurface == some expectedSurface
                    && attemptSpan.ctx.traceId == ingressSpan.ctx.traceId
              | none => false
          | none => false
      | _, _ => false
  let concurrentParentDistinct :=
    parentIds.length == 8
      && parentIds.all fun parentId =>
          (parentIds.filter (· == parentId)).length == 1
  expect "concurrent exchanges return distinct handles and independent parent contexts"
    (spans3.length == 16 && ingressSpans3.length == 8 && attemptSpans3.length == 8
      && concurrentTokensOk && concurrentParentsOk && concurrentParentDistinct)
    s!"spans={spans3.length}, tokens={concurrentTokensOk}, parents={concurrentParentsOk}, distinctParents={concurrentParentDistinct}"
  LlmOtel.Adapter.shutdown adapter3
  okRef.get

private structure RecordingLogState where
  records : List Otel.LogRecord := []

private structure CounterRecord where
  name : String
  value : Otel.MetricNumber
  attributes : Otel.Attributes

private structure RecordingMeterState where
  counters : List CounterRecord := []

private structure TerminalRecording where
  tracerState : Std.Mutex RecordingState
  logState : Std.Mutex RecordingLogState
  meterState : Std.Mutex RecordingMeterState
  telemetry : Otel.Telemetry

private structure TerminalRun where
  spans : List Otel.SpanData
  logs : List Otel.LogRecord
  counters : List CounterRecord
  stats : Otel.ExportQueueStats

private def recordingLogger (state : Std.Mutex RecordingLogState) : IO Otel.Logger := do
  let sink ← Otel.LogSink.create "recording-log" 0 true Otel.SinkDelivery.direct
    (fun records => do
      state.atomically do
        let st ← get
        set { st with records := st.records ++ records }
      pure (Except.ok () : Except Otel.SinkError Unit))
    (fun _ => pure ())
    (Otel.Clock.fixed 0)
  pure { Otel.Logger.noop with sinks := [sink] }

private def recordingMeter (state : Std.Mutex RecordingMeterState) : Otel.Meter :=
  { scope := {}
    counter := fun name _options =>
      pure ({ record := fun value attributes => do
        state.atomically do
          let st ← get
          set { st with counters := st.counters ++
            [({ name := name, value := value, attributes := attributes } : CounterRecord)] } } :
        Otel.Counter)
    upDownCounter := fun _ _ => pure Otel.UpDownCounter.inert
    gauge := fun _ _ => pure Otel.Gauge.inert
    histogram := fun _ _ => pure Otel.Histogram.inert }

private def freshTerminalRecording : IO TerminalRecording := do
  let tracerState ← Std.Mutex.new ({} : RecordingState)
  let logState ← Std.Mutex.new ({} : RecordingLogState)
  let meterState ← Std.Mutex.new ({} : RecordingMeterState)
  let logger ← recordingLogger logState
  let telemetry : Otel.Telemetry :=
    { tracer := recordingTracer tracerState
      logger := logger
      meter := recordingMeter meterState }
  pure { tracerState := tracerState, logState := logState, meterState := meterState, telemetry := telemetry }

private def capturedLogs (state : Std.Mutex RecordingLogState) :
    IO (List Otel.LogRecord) :=
  state.atomically do pure (← get).records

private def capturedCounters (state : Std.Mutex RecordingMeterState) :
    IO (List CounterRecord) :=
  state.atomically do pure (← get).counters

private def buildObservation (requestedModel : String) (deploymentId : Option String)
    (observedModel : Option String) (usageRole : UsageRole) (outcome : AttemptOutcome)
    (usage : UsageReport) (sseEvents : Nat) (trailingUsage : Bool)
    (responseBytes : Nat) : Observation :=
  { provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := requestedModel
    deploymentId := deploymentId
    observedModel := observedModel
    usageRole := usageRole
    outcome := outcome
    usage := usage
    cost := none
    sseEvents := sseEvents
    trailingUsage := trailingUsage
    responseBytes := responseBytes }

private def runTerminalExchange (config : LlmOtel.Config)
    (attempt : AttemptFacts) (observation : Observation) : IO TerminalRun := do
  let recording ← freshTerminalRecording
  let adapter ← LlmOtel.Adapter.create config recording.telemetry
  let hooks := LlmOtel.Adapter.hooks adapter
  let ingress ← hooks.ingressStart (ingressFacts .client)
  let handle ← hooks.attemptStart { attempt with parent := some ingress }
  hooks.attemptEnd handle observation
  let ingressOutcome : IngressOutcome :=
    match observation.outcome with
    | .success => .completed
    | _ => .failed
  hooks.ingressEnd ingress { outcome := ingressOutcome, mode := some attempt.mode }
  LlmOtel.Adapter.flush adapter
  let spans ← capturedSpans recording.tracerState
  let logs ← capturedLogs recording.logState
  let counters ← capturedCounters recording.meterState
  let stats ← LlmOtel.Adapter.stats adapter
  LlmOtel.Adapter.shutdown adapter
  pure { spans := spans, logs := logs, counters := counters, stats := stats }

private def attemptSpan? (spans : List Otel.SpanData) : Option Otel.SpanData :=
  spans.find? fun span => span.name == "llm.attempt"

private def logBodyString (record : Otel.LogRecord) : Option String :=
  match record.body with
  | .string value => some value
  | _ => none

private def counterValue? (record : CounterRecord) : Option Int :=
  match record.value with
  | .int value => some value
  | .double _ => none

private def countersFor (counters : List CounterRecord) (name : String) :
    List CounterRecord :=
  counters.filter fun record => record.name == name

private def countValues (counters : List CounterRecord) (name : String) : List Int :=
  (countersFor counters name).filterMap counterValue?

private def counterHas (counters : List CounterRecord) (name : String)
    (expected : List Int) : Bool :=
  let values := countValues counters name
  values.length == expected.length && expected.all fun value => values.contains value

private def hasAttribute (attributes : Otel.Attributes) (key : String) : Bool :=
  (Otel.Attributes.find? attributes key).isSome

private partial def valueText : Otel.Value → String
  | .string value => value
  | .bool value => if value then "true" else "false"
  | .int value => toString value
  | .double value => toString value
  | .array elems => String.join (elems.map valueText)
  | .kvlist entries =>
      String.join (entries.map fun entry => entry.1 ++ "=" ++ valueText entry.2)
  | .bytes bytes => String.join (bytes.map toString)

private def attrsText (attributes : Otel.Attributes) : String :=
  String.join (attributes.map fun entry => entry.1 ++ "=" ++ valueText entry.2)

private def spanText (span : Otel.SpanData) : String :=
  span.name ++ "|" ++ attrsText span.attributes ++ "|" ++ span.status.message ++ "|" ++
    String.join (span.events.map fun event =>
      event.name ++ "=" ++ attrsText event.attributes)

private def logText (record : Otel.LogRecord) : String :=
  record.severityText ++ "|" ++ valueText record.body ++ "|" ++ attrsText record.attributes

private def counterText (record : CounterRecord) : String :=
  record.name ++ "|" ++ attrsText record.attributes ++ "|" ++
    match record.value with
    | .int value => toString value
    | .double value => toString value

private def containsCanary (text : String) (canary : String) : Bool :=
  (text.splitOn canary).length > 1

private def spansContain (spans : List Otel.SpanData) (canary : String) : Bool :=
  spans.any fun span => containsCanary (spanText span) canary

private def logsContain (logs : List Otel.LogRecord) (canary : String) : Bool :=
  logs.any fun record => containsCanary (logText record) canary

private def countersContain (counters : List CounterRecord) (canary : String) : Bool :=
  counters.any fun record => containsCanary (counterText record) canary

private def checkHttpSpans : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS http-spans: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL http-spans: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let configOn ← makeConfig true
  let recordingOn ← freshTerminalRecording
  let adapterOn ← LlmOtel.Adapter.create configOn recordingOn.telemetry
  let hooksOn := LlmOtel.Adapter.hooks adapterOn
  let ingressOn ← hooksOn.ingressStart (ingressFacts .client)
  let attemptOn ← hooksOn.attemptStart
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingressOn))
  let httpUsage : UsageReport := { availability := .complete, input := .known 4 }
  let httpObservation :=
    buildObservation "requested-model" (some "dep-a") none .owner .success httpUsage 3 false 120
  hooksOn.attemptEnd attemptOn httpObservation
  hooksOn.ingressEnd ingressOn { outcome := .completed, mode := some .stream }
  let spansOn ← capturedSpans recordingOn.tracerState
  let startsOn ← capturedStarts recordingOn.tracerState
  expect "httpSpansEnabled=true starts zero spans and returns default handles"
    (spansOn.isEmpty && startsOn.isEmpty
      && ingressOn == IngressHandle.none && attemptOn == AttemptHandle.none
      && IngressHandle.token? ingressOn == none && AttemptHandle.token? attemptOn == none)
    s!"ended={spansOn.length}, starts={startsOn.length}"
  LlmOtel.Adapter.flush adapterOn
  LlmOtel.Adapter.shutdown adapterOn
  let spansOnAfter ← capturedSpans recordingOn.tracerState
  let logsOn ← capturedLogs recordingOn.logState
  let countersOn ← capturedCounters recordingOn.meterState
  let logOnOk :=
    match logsOn with
    | [logRecord] =>
        logBodyString logRecord == some LlmOtel.terminalLogBody
          && logRecord.severityNumber == Otel.Severity.info.number
          && logRecord.spanContext == none
          && attrsString? logRecord.attributes LlmOtel.attrOutcome == some "success"
          && attrsString? logRecord.attributes LlmOtel.attrUsageAvailability == some "complete"
          && attrsString? logRecord.attributes LlmOtel.attrUsageRole == some "owner"
          && attrsString? logRecord.attributes LlmOtel.attrDeploymentId == some "dep-a"
          && attrsString? logRecord.attributes LlmOtel.attrModelLabel == some "label-a"
          && attrsBool? logRecord.attributes LlmOtel.attrTrailingUsage == some false
          && attrsInt? logRecord.attributes LlmOtel.attrSseEvents == some 3
          && attrsInt? logRecord.attributes LlmOtel.attrResponseBytes == some 120
          && !hasAttribute logRecord.attributes LlmOtel.attrMode
    | _ => false
  let countersOnOk :=
    countersOn.length == 1
      && counterHas countersOn LlmOtel.counterInputTokens [4]
      && countersOn.all fun record =>
          record.name == LlmOtel.counterInputTokens
            && attrsString? record.attributes LlmOtel.attrUsageRole == some "owner"
            && attrsString? record.attributes LlmOtel.attrDeploymentId == some "dep-a"
            && attrsString? record.attributes LlmOtel.attrModelLabel == some "label-a"
  expect "httpSpansEnabled=true emits terminal usage counters and structured log without span context"
    (logOnOk && countersOnOk && spansOnAfter.isEmpty)
    s!"logs={logsOn.length}, logOk={logOnOk}, counters={reprStr (countersOn.map fun record => (record.name, counterValue? record))}, counterOk={countersOnOk}, spans={spansOnAfter.length}"

  let configOff ← makeConfig false
  let (stateOff, tracerOff) ← freshRecording
  let adapterOff ← LlmOtel.Adapter.create configOff { tracer := tracerOff }
  let hooksOff := LlmOtel.Adapter.hooks adapterOff
  let ingressOff ← hooksOff.ingressStart (ingressFacts .client)
  let attemptOff ← hooksOff.attemptStart
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingressOff))
  hooksOff.attemptEnd attemptOff (terminalObservation (some "dep-a") .success)
  hooksOff.ingressEnd ingressOff { outcome := .completed, mode := some .stream }
  let spansOff ← capturedSpans stateOff
  let ingressSpan? := spansOff.find? fun span => span.name == "llm.ingress"
  let attemptSpan? := spansOff.find? fun span => span.name == "llm.attempt"
  expect "httpSpansEnabled=false emits the ingress server span and attempt client span"
    (spansOff.length == 2 && IngressHandle.token? ingressOff != none
      && AttemptHandle.token? attemptOff != none
      && match ingressSpan?, attemptSpan? with
         | some ingressSpan, some attemptSpan =>
             ingressSpan.kind == .server && attemptSpan.kind == .client
               && attemptSpan.parentSpanId == some ingressSpan.ctx.spanId
               && attemptSpan.ctx.traceId == ingressSpan.ctx.traceId
         | _, _ => false)
    s!"ended={spansOff.length}"
  LlmOtel.Adapter.shutdown adapterOff
  okRef.get



private def checkTerminalUsage : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS terminal-usage: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL terminal-usage: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let config ← makeConfig false
  let completeUsage : UsageReport :=
    { availability := .complete
      input := .known 10
      output := .known 20
      totalReported := .known 35
      cacheRead := .known 5
      cacheWrite := .known 2
      reasoning := .known 7 }
  let completeRun ← runTerminalExchange config
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner none)
    (buildObservation "requested-model" (some "dep-a") none .owner .success completeUsage
      3 false 120)
  let completeCountersOk :=
    completeRun.counters.length == 6
      && counterHas completeRun.counters LlmOtel.counterInputTokens [10]
      && counterHas completeRun.counters LlmOtel.counterOutputTokens [20]
      && counterHas completeRun.counters LlmOtel.counterTotalReportedTokens [35]
      && counterHas completeRun.counters LlmOtel.counterCacheReadTokens [5]
      && counterHas completeRun.counters LlmOtel.counterCacheWriteTokens [2]
      && counterHas completeRun.counters LlmOtel.counterReasoningTokens [7]
  expect "complete owner usage increments all six counters with nested categories and reported total separate"
    completeCountersOk
    s!"counters={reprStr (completeRun.counters.map fun record => (record.name, counterValue? record))}"

  let completeLogOk :=
    match completeRun.logs with
    | [logRecord] =>
        logBodyString logRecord == some LlmOtel.terminalLogBody
          && logRecord.severityNumber == Otel.Severity.info.number
          && attrsString? logRecord.attributes LlmOtel.attrOutcome == some "success"
          && attrsString? logRecord.attributes LlmOtel.attrUsageAvailability == some "complete"
          && attrsString? logRecord.attributes LlmOtel.attrMode == some "stream"
          && attrsString? logRecord.attributes LlmOtel.attrUsageRole == some "owner"
          && attrsString? logRecord.attributes LlmOtel.attrDeploymentId == some "dep-a"
          && attrsString? logRecord.attributes LlmOtel.attrModelLabel == some "label-a"
          && attrsBool? logRecord.attributes LlmOtel.attrTrailingUsage == some false
          && attrsInt? logRecord.attributes LlmOtel.attrSseEvents == some 3
          && attrsInt? logRecord.attributes LlmOtel.attrResponseBytes == some 120
          && match attemptSpan? completeRun.spans with
             | some span => logRecord.spanContext == some span.ctx
             | none => false
    | _ => false
  let completeSpanOk :=
    match attemptSpan? completeRun.spans with
    | some span =>
        span.status.code == .ok
          && attrsString? span.attributes LlmOtel.attrOutcome == some "success"
          && attrsString? span.attributes LlmOtel.attrUsageAvailability == some "complete"
          && attrsString? span.attributes LlmOtel.attrMode == some "stream"
          && attrsString? span.attributes LlmOtel.attrUsageRole == some "owner"
          && attrsString? span.attributes LlmOtel.attrDeploymentId == some "dep-a"
          && attrsString? span.attributes LlmOtel.attrModelLabel == some "label-a"
          && attrsBool? span.attributes LlmOtel.attrTrailingUsage == some false
          && attrsInt? span.attributes LlmOtel.attrSseEvents == some 3
          && attrsInt? span.attributes LlmOtel.attrResponseBytes == some 120
    | none => false
  expect "the terminal log carries the fixed body, severity, closed attributes and attempt span context"
    (completeLogOk && completeSpanOk)
    s!"logs={completeRun.logs.length}, spanFacts={completeSpanOk}"

  let completeStatsOk :=
    completeRun.stats.accepted == 1
      && completeRun.stats.exportedRecords == 1
      && completeRun.stats.failedRecords == 0
      && completeRun.stats.failedBatches == 0
      && completeRun.stats.overflowDrops == 0
      && completeRun.stats.shutdownDrops == 0
      && completeRun.stats.pendingRecords == 0
      && completeRun.stats.inFlightRecords == 0
  expect "queue emission is visible after flush with accepted and exported accounting"
    (completeRun.logs.length == 1 && completeRun.counters.length == 6 && completeStatsOk)
    s!"stats={reprStr completeRun.stats}"

  let partialUsage : UsageReport := { availability := .partial, input := .known 4 }
  let partialRun ← runTerminalExchange config
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner none)
    (buildObservation "requested-model" (some "dep-a") none .owner .success partialUsage
      1 false 40)
  let partialOk :=
    partialRun.counters.length == 1
      && counterHas partialRun.counters LlmOtel.counterInputTokens [4]
      && match partialRun.logs with
         | [logRecord] =>
             attrsString? logRecord.attributes LlmOtel.attrUsageAvailability == some "partial"
         | _ => false
  expect "partial usage increments only known counts and logs partial availability"
    partialOk
    s!"counters={partialRun.counters.length}"

  let missingRun ← runTerminalExchange config
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner none)
    (buildObservation "requested-model" (some "dep-a") none .owner .success
      UsageReport.empty 2 false 50)
  let missingOk :=
    missingRun.counters.isEmpty
      && match missingRun.logs with
         | [logRecord] =>
             attrsString? logRecord.attributes LlmOtel.attrUsageAvailability == some "unknown"
         | _ => false
  expect "missing usage increments no counters and logs unknown availability"
    missingOk
    s!"counters={missingRun.counters.length}"

  let zeroUsage : UsageReport := { availability := .complete, input := .known 0 }
  let zeroRun ← runTerminalExchange config
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner none)
    (buildObservation "requested-model" (some "dep-a") none .owner .success zeroUsage
      1 false 20)
  let zeroOk :=
    zeroRun.counters.length == 1
      && zeroRun.counters.all fun record =>
          record.name == LlmOtel.counterInputTokens && counterValue? record == some 0
  expect "known zero usage is recorded distinctly from missing usage"
    zeroOk
    s!"counters={zeroRun.counters.length}"

  let relayRun ← runTerminalExchange config
    (attemptFacts (some "dep-a") .chatCompletions .stream .relay none)
    (buildObservation "requested-model" (some "dep-a") none .relay .success completeUsage
      5 true 200)
  let relaySpanOk :=
    match attemptSpan? relayRun.spans with
    | some span =>
        attrsString? span.attributes LlmOtel.attrUsageRole == some "relay"
          && attrsString? span.attributes LlmOtel.attrOutcome == some "success"
    | none => false
  let relayOk :=
    relayRun.counters.isEmpty && relaySpanOk
      && match relayRun.logs with
         | [logRecord] =>
             attrsString? logRecord.attributes LlmOtel.attrUsageRole == some "relay"
               && attrsString? logRecord.attributes LlmOtel.attrOutcome == some "success"
               && attrsString? logRecord.attributes LlmOtel.attrUsageAvailability == some "complete"
               && attrsBool? logRecord.attributes LlmOtel.attrTrailingUsage == some true
               && attrsInt? logRecord.attributes LlmOtel.attrSseEvents == some 5
               && attrsInt? logRecord.attributes LlmOtel.attrResponseBytes == some 200
         | _ => false
  expect "relay role emits the terminal log and span facts without token counter increments"
    relayOk
    s!"counters={relayRun.counters.length}, spanFacts={relaySpanOk}"
  okRef.get

private def checkTerminalTruncation : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS terminal-truncation: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL terminal-truncation: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let config ← makeConfig false
  let truncUsage : UsageReport :=
    { availability := .partial
      input := .known 12
      output := .known 3
      cacheRead := .known 1
      reasoning := .known 2 }
  let truncRun ← runTerminalExchange config
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner none)
    (buildObservation "requested-model" (some "dep-a") none .owner .truncated truncUsage
      9 true 777)
  let truncCountersOk :=
    truncRun.counters.length == 4
      && counterHas truncRun.counters LlmOtel.counterInputTokens [12]
      && counterHas truncRun.counters LlmOtel.counterOutputTokens [3]
      && counterHas truncRun.counters LlmOtel.counterCacheReadTokens [1]
      && counterHas truncRun.counters LlmOtel.counterReasoningTokens [2]
      && (countersFor truncRun.counters LlmOtel.counterTotalReportedTokens).isEmpty
      && (countersFor truncRun.counters LlmOtel.counterCacheWriteTokens).isEmpty
  let truncLogOk :=
    match truncRun.logs with
    | [logRecord] =>
        logRecord.severityNumber == Otel.Severity.warn.number
          && attrsString? logRecord.attributes LlmOtel.attrOutcome == some "truncated"
          && attrsString? logRecord.attributes LlmOtel.attrUsageAvailability == some "partial"
          && attrsString? logRecord.attributes LlmOtel.attrUsageRole == some "owner"
          && attrsBool? logRecord.attributes LlmOtel.attrTrailingUsage == some true
          && attrsInt? logRecord.attributes LlmOtel.attrSseEvents == some 9
          && attrsInt? logRecord.attributes LlmOtel.attrResponseBytes == some 777
    | _ => false
  let truncSpanOk :=
    match attemptSpan? truncRun.spans with
    | some span =>
        span.status.code == .error
          && attrsString? span.attributes LlmOtel.attrOutcome == some "truncated"
          && attrsString? span.attributes LlmOtel.attrUsageAvailability == some "partial"
          && attrsBool? span.attributes LlmOtel.attrTrailingUsage == some true
          && attrsInt? span.attributes LlmOtel.attrSseEvents == some 9
          && attrsInt? span.attributes LlmOtel.attrResponseBytes == some 777
    | none => false
  expect "truncated partial usage retains observed known counts separately and records truncation facts on span and log"
    (truncCountersOk && truncLogOk && truncSpanOk)
    s!"counters={truncRun.counters.length}, logFacts={truncLogOk}, spanFacts={truncSpanOk}"

  let breachUsage : UsageReport :=
    { availability := .partial, input := .known 5, output := .known 2 }
  let breachRun ← runTerminalExchange config
    (attemptFacts (some "dep-b") .chatCompletions .stream .owner none)
    (buildObservation "requested-model" (some "dep-b") none .owner
      (.limitBreach (Llm.Limits.LimitBreach.responseBytes 101 100)) breachUsage 2 false 101)
  let breachCountersOk :=
    breachRun.counters.length == 2
      && counterHas breachRun.counters LlmOtel.counterInputTokens [5]
      && counterHas breachRun.counters LlmOtel.counterOutputTokens [2]
  let breachLogOk :=
    match breachRun.logs with
    | [logRecord] =>
        logRecord.severityNumber == Otel.Severity.warn.number
          && attrsString? logRecord.attributes LlmOtel.attrOutcome == some "limit_breach"
          && attrsString? logRecord.attributes LlmOtel.attrUsageAvailability == some "partial"
          && attrsBool? logRecord.attributes LlmOtel.attrTrailingUsage == some false
          && attrsInt? logRecord.attributes LlmOtel.attrSseEvents == some 2
          && attrsInt? logRecord.attributes LlmOtel.attrResponseBytes == some 101
    | _ => false
  let breachSpanOk :=
    match attemptSpan? breachRun.spans with
    | some span =>
        span.status.code == .error
          && attrsString? span.attributes LlmOtel.attrOutcome == some "limit_breach"
          && attrsString? span.attributes LlmOtel.attrUsageAvailability == some "partial"
          && attrsBool? span.attributes LlmOtel.attrTrailingUsage == some false
          && attrsInt? span.attributes LlmOtel.attrSseEvents == some 2
          && attrsInt? span.attributes LlmOtel.attrResponseBytes == some 101
    | none => false
  expect "limit-breach partial usage retains known counts and carries separate terminal facts on span and log"
    (breachCountersOk && breachLogOk && breachSpanOk)
    s!"counters={breachRun.counters.length}, logFacts={breachLogOk}, spanFacts={breachSpanOk}"
  okRef.get

private def checkTerminalLabels : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS terminal-labels: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL terminal-labels: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let config ← makeConfig false
  let smallUsage : UsageReport := { availability := .complete, input := .known 1 }
  let rawRequested := "raw-requested-model-canary"
  let rawObserved := "raw-observed-model-canary"
  let configuredRun ← runTerminalExchange config
    (attemptFacts (some "dep-a") .chatCompletions .finite .owner none)
    (buildObservation rawRequested (some "dep-a") (some rawObserved) .owner .success
      smallUsage 0 false 10)
  let configuredSpanOk :=
    match attemptSpan? configuredRun.spans with
    | some span =>
        attrsString? span.attributes LlmOtel.attrDeploymentId == some "dep-a"
          && attrsString? span.attributes LlmOtel.attrModelLabel == some "label-a"
    | none => false
  let configuredLogOk :=
    match configuredRun.logs with
    | [logRecord] =>
        logBodyString logRecord == some LlmOtel.terminalLogBody
          && attrsString? logRecord.attributes LlmOtel.attrDeploymentId == some "dep-a"
          && attrsString? logRecord.attributes LlmOtel.attrModelLabel == some "label-a"
    | _ => false
  let configuredCounterOk :=
    !configuredRun.counters.isEmpty
      && configuredRun.counters.all fun record =>
          attrsString? record.attributes LlmOtel.attrDeploymentId == some "dep-a"
            && attrsString? record.attributes LlmOtel.attrModelLabel == some "label-a"
  expect "configured deployment id and model label are exported on span, log and usage counters"
    (configuredSpanOk && configuredLogOk && configuredCounterOk)
    s!"span={configuredSpanOk}, log={configuredLogOk}, counters={configuredCounterOk}"

  let rawModelAbsent (spans : List Otel.SpanData) (logs : List Otel.LogRecord)
      (counters : List CounterRecord) : Bool :=
    [rawRequested, rawObserved].all fun canary =>
      !spansContain spans canary && !logsContain logs canary && !countersContain counters canary
  expect "raw requestedModel and observedModel strings are never exported"
    (rawModelAbsent configuredRun.spans configuredRun.logs configuredRun.counters)
    "a raw model string appeared in an exported record"

  let unmappedRun ← runTerminalExchange config
    (attemptFacts (some "dep-unmapped") .responses .stream .owner none)
    (buildObservation rawRequested (some "dep-unmapped") (some rawObserved) .owner .success
      smallUsage 1 false 11)
  let unmappedSpanOk :=
    match attemptSpan? unmappedRun.spans with
    | some span =>
        attrsString? span.attributes LlmOtel.attrDeploymentId == some "dep-unmapped"
          && !hasAttribute span.attributes LlmOtel.attrModelLabel
    | none => false
  let unmappedLogOk :=
    match unmappedRun.logs with
    | [logRecord] =>
        attrsString? logRecord.attributes LlmOtel.attrDeploymentId == some "dep-unmapped"
          && !hasAttribute logRecord.attributes LlmOtel.attrModelLabel
    | _ => false
  let unmappedCounterOk :=
    !unmappedRun.counters.isEmpty
      && unmappedRun.counters.all fun record =>
          attrsString? record.attributes LlmOtel.attrDeploymentId == some "dep-unmapped"
            && !hasAttribute record.attributes LlmOtel.attrModelLabel
  expect "an unmapped deployment id emits no model label and raw model strings stay absent"
    (unmappedSpanOk && unmappedLogOk && unmappedCounterOk
      && rawModelAbsent unmappedRun.spans unmappedRun.logs unmappedRun.counters)
    s!"span={unmappedSpanOk}, log={unmappedLogOk}, counters={unmappedCounterOk}"

  let deploymentCanary := "CANARY_DEPLOYMENT!/INVALID"
  let invalidRun ← runTerminalExchange config
    (attemptFacts (some deploymentCanary) .chatCompletions .finite .owner none)
    (buildObservation rawRequested (some deploymentCanary) (some rawObserved) .owner .success
      smallUsage 2 false 12)
  let invalidSpanOk :=
    match attemptSpan? invalidRun.spans with
    | some span =>
        !hasAttribute span.attributes LlmOtel.attrDeploymentId
          && !hasAttribute span.attributes LlmOtel.attrModelLabel
    | none => false
  let invalidLogOk :=
    match invalidRun.logs with
    | [logRecord] =>
        !hasAttribute logRecord.attributes LlmOtel.attrDeploymentId
          && !hasAttribute logRecord.attributes LlmOtel.attrModelLabel
    | _ => false
  let invalidCounterOk :=
    !invalidRun.counters.isEmpty
      && invalidRun.counters.all fun record =>
          !hasAttribute record.attributes LlmOtel.attrDeploymentId
            && !hasAttribute record.attributes LlmOtel.attrModelLabel
  let deploymentCanaryAbsent :=
    !spansContain invalidRun.spans "CANARY_DEPLOYMENT"
      && !logsContain invalidRun.logs "CANARY_DEPLOYMENT"
      && !countersContain invalidRun.counters "CANARY_DEPLOYMENT"
  expect "an invalid deployment id is omitted from span, log and counters"
    (invalidSpanOk && invalidLogOk && invalidCounterOk && deploymentCanaryAbsent
      && rawModelAbsent invalidRun.spans invalidRun.logs invalidRun.counters)
    s!"span={invalidSpanOk}, log={invalidLogOk}, counters={invalidCounterOk}, canaryAbsent={deploymentCanaryAbsent}"
  okRef.get

private def checkTerminalPrivacy : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS terminal-privacy: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL terminal-privacy: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let config ← makeConfig false
  let canaries :=
    [ "CANARY_REQUESTED_MODEL", "CANARY_OBSERVED_MODEL", "CANARY_PROVIDER_CODE"
    , "CANARY_REFUSAL_PARAM", "CANARY_URL", "CANARY_HEADER", "CANARY_CREDENTIAL"
    , "CANARY_PAYLOAD", "CANARY_DEPLOYMENT" ]
  let requestText :=
    "CANARY_REQUESTED_MODEL CANARY_URL=https://example.invalid/path " ++
      "CANARY_HEADER=authorization CANARY_CREDENTIAL=sk-secret CANARY_PAYLOAD=body-content"
  let observedText := "CANARY_OBSERVED_MODEL"
  let privacyUsage : UsageReport :=
    { availability := .complete
      input := .known 7
      output := .known 8
      totalReported := .known 15
      cacheRead := .known 1
      cacheWrite := .known 2
      reasoning := .known 3 }
  let providerErrorRun ← runTerminalExchange config
    (attemptFacts (some "dep-b") .chatCompletions .stream .owner none)
    (buildObservation requestText (some "dep-b") (some observedText) .owner
      (.providerError (some 429) (some "CANARY_PROVIDER_CODE")) privacyUsage 4 true 444)
  let refusalRun ← runTerminalExchange config
    (attemptFacts (some "CANARY_DEPLOYMENT!/bad") .messages .finite .owner none)
    (buildObservation requestText (some "CANARY_DEPLOYMENT!/bad") none .owner
      (.refused { code := .invalidModel, param := some "CANARY_REFUSAL_PARAM" })
      { availability := .partial, input := .known 6 } 1 false 55)
  let allSpans := providerErrorRun.spans ++ refusalRun.spans
  let allLogs := providerErrorRun.logs ++ refusalRun.logs
  let allCounters := providerErrorRun.counters ++ refusalRun.counters

  let providerErrorSpan? := allSpans.find? fun span =>
    span.name == "llm.attempt"
      && attrsString? span.attributes LlmOtel.attrOutcome == some "provider_error"
  let providerErrorLog? := allLogs.find? fun record =>
    attrsString? record.attributes LlmOtel.attrOutcome == some "provider_error"
  let refusalLog? := allLogs.find? fun record =>
    attrsString? record.attributes LlmOtel.attrOutcome == some "refused"
  let closedFactsOk :=
    match providerErrorSpan?, providerErrorLog?, refusalLog? with
    | some span, some logRecord, some refusalRecord =>
        span.status.code == .error
          && attrsInt? span.attributes LlmOtel.attrProviderStatus == some 429
          && attrsString? span.attributes LlmOtel.attrDeploymentId == some "dep-b"
          && attrsString? span.attributes LlmOtel.attrModelLabel == some "label-b"
          && attrsInt? logRecord.attributes LlmOtel.attrProviderStatus == some 429
          && attrsString? logRecord.attributes LlmOtel.attrDeploymentId == some "dep-b"
          && attrsString? logRecord.attributes LlmOtel.attrModelLabel == some "label-b"
          && attrsString? refusalRecord.attributes LlmOtel.attrOutcome == some "refused"
    | _, _, _ => false
  let counterFactsOk :=
    providerErrorRun.counters.length == 6
      && providerErrorRun.counters.all fun record =>
          attrsInt? record.attributes LlmOtel.attrProviderStatus == some 429
      && refusalRun.counters.length == 1
      && refusalRun.counters.all fun record =>
          attrsString? record.attributes LlmOtel.attrOutcome == some "refused"
  expect "closed outcomes, provider status and configured model labels are present as affirmative controls"
    (closedFactsOk && counterFactsOk)
    s!"closedFacts={closedFactsOk}, counterFacts={counterFactsOk}"

  let controlSpan : Otel.SpanData :=
    { ctx := Otel.SpanContext.invalid
      name := "control-span"
      startUnixNano := 0
      endUnixNano := 0
      attributes := [("control.attr", Otel.Value.string "CANARY_REQUESTED_MODEL")]
      status := { code := .error, message := "CANARY_PROVIDER_CODE" } }
  let controlLog : Otel.LogRecord :=
    { timeUnixNano := 0
      observedTimeUnixNano := 0
      severityNumber := 0
      severityText := "INFO"
      body := Otel.Value.string "CANARY_REFUSAL_PARAM"
      attributes := [("control.attr", Otel.Value.string "CANARY_URL")] }
  let controlCounter : CounterRecord :=
    { name := "control.counter"
      value := .int 1
      attributes := [("control.attr", Otel.Value.string "CANARY_OBSERVED_MODEL")] }
  let controlOk :=
    spansContain [controlSpan] "CANARY_REQUESTED_MODEL"
      && spansContain [controlSpan] "CANARY_PROVIDER_CODE"
      && logsContain [controlLog] "CANARY_REFUSAL_PARAM"
      && logsContain [controlLog] "CANARY_URL"
      && countersContain [controlCounter] "CANARY_OBSERVED_MODEL"
  expect "the privacy detector finds canaries in span, status-body, log-body, log-attribute and counter controls"
    controlOk "a synthetic canary control was not detected"

  let allCanariesAbsent :=
    canaries.all fun canary =>
      !spansContain allSpans canary
        && !logsContain allLogs canary
        && !countersContain allCounters canary
  expect "requested/observed model, URL, header, credential, payload and deployment canaries are absent from spans, logs and counters"
    allCanariesAbsent
    s!"present={canaries.filter fun canary =>
      spansContain allSpans canary || logsContain allLogs canary || countersContain allCounters canary}"

  let errorCodeCanaryAbsent :=
    !spansContain allSpans "CANARY_PROVIDER_CODE"
      && !logsContain allLogs "CANARY_PROVIDER_CODE"
      && !countersContain allCounters "CANARY_PROVIDER_CODE"
      && !spansContain allSpans "CANARY_REFUSAL_PARAM"
      && !logsContain allLogs "CANARY_REFUSAL_PARAM"
      && !countersContain allCounters "CANARY_REFUSAL_PARAM"
  expect "provider error code and refusal param canaries are absent while closed outcomes and provider status remain"
    (errorCodeCanaryAbsent && closedFactsOk)
    "a provider error code or refusal param canary appeared"

  let statusBodiesOk :=
    allSpans.all fun span => span.status.message == "" && span.events.isEmpty
      && allLogs.all fun record =>
          logBodyString record == some LlmOtel.terminalLogBody
            && record.severityNumber == Otel.Severity.error.number
  expect "span status messages are empty, log bodies are fixed and no exception events are recorded"
    (statusBodiesOk && allSpans.length == 4 && allLogs.length == 2)
    s!"spans={allSpans.length}, logs={allLogs.length}, statusBodies={statusBodiesOk}"
  okRef.get

private def runScenario (scenario : String) : IO Bool := do
  match scenario with
  | "config" => checkConfig
  | "spans" => checkSpans
  | "http-spans" => checkHttpSpans
  | "terminal-usage" => checkTerminalUsage
  | "terminal-labels" => checkTerminalLabels
  | "terminal-privacy" => checkTerminalPrivacy
  | "terminal-truncation" => checkTerminalTruncation
  | _ =>
      IO.println s!"FAIL {scenario}: unknown scenario"
      pure false

private def allScenarios : List String :=
  ["config", "spans", "http-spans", "terminal-usage", "terminal-labels",
    "terminal-privacy", "terminal-truncation"]

unsafe def main (args : List String) : IO UInt32 := do
  let _ := surfaceControl
  let scenarios := if args.isEmpty then allScenarios else args
  let mut ok := true
  for scenario in scenarios do
    if !(← runScenario scenario) then
      ok := false
  if ok then
    IO.println s!"PASS otel-check ({scenarios.length} scenario(s))"
    pure 0
  else
    pure 1

end OtelCheck

unsafe def main (args : List String) : IO UInt32 :=
  OtelCheck.main args
