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
terminal-truncation, queue-pressure, containment, inference-path.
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

private def makeConfigCapacity (capacity : Nat) : IO LlmOtel.Config := do
  match LlmOtel.Config.create false [("dep-a", "label-a"), ("dep-b", "label-b")] capacity with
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
  flushCalls : Nat := 0
  shutdownCalls : Nat := 0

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
  let sink := { sink with
    flush := state.atomically do
      let st ← get
      set { st with flushCalls := st.flushCalls + 1 }
    shutdown := state.atomically do
      let st ← get
      set { st with shutdownCalls := st.shutdownCalls + 1 } }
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

private structure GateState where
  entered : Nat := 0
  released : Bool := false

private structure Gate where
  state : Std.Mutex GateState
  cond : Std.Condvar

private def newGate : IO Gate := do
  let state ← Std.Mutex.new ({} : GateState)
  let cond ← Std.Condvar.new
  pure { state := state, cond := cond }

/-- Signal entry and block until the gate is released. Every caller increments the entry count
before waiting, so a scenario can observe that the worker reached a particular consumer point
while inference hooks remain free. -/
private def Gate.enter (gate : Gate) : IO Unit := do
  gate.state.atomically do
    let st ← get
    set { st with entered := st.entered + 1 }
  gate.cond.notifyAll
  let mut waiting := true
  while waiting do
    waiting ← gate.state.atomically do
      let st ← get
      if st.released then
        pure false
      else
        gate.cond.wait gate.state.mutex
        pure true

private def Gate.release (gate : Gate) : IO Unit := do
  gate.state.atomically do
    let st ← get
    set { st with released := true }
  gate.cond.notifyAll

private def Gate.waitEntered (gate : Gate) (target : Nat) : IO Unit := do
  let mut waiting := true
  while waiting do
    waiting ← gate.state.atomically do
      let st ← get
      if st.entered >= target then
        pure false
      else
        gate.cond.wait gate.state.mutex
        pure true

private def Gate.enteredCount (gate : Gate) : IO Nat :=
  gate.state.atomically do pure (← get).entered

private structure WriterState where
  calls : Nat := 0
  records : List Otel.LogRecord := []

private def recordingDirectLogger (state : Std.Mutex WriterState) : IO Otel.Logger := do
  let sink ← Otel.LogSink.create "recording-direct-log" 0 true Otel.SinkDelivery.direct
    (fun records => do
      state.atomically do
        let st ← get
        set { st with calls := st.calls + 1, records := st.records ++ records }
      pure (Except.ok () : Except Otel.SinkError Unit))
    (fun _ => pure ())
    (Otel.Clock.fixed 0)
  pure { Otel.Logger.noop with sinks := [sink] }

private def gatedRecordingMeter (state : Std.Mutex RecordingMeterState) (gate : Gate) :
    Otel.Meter :=
  { scope := {}
    counter := fun name _options =>
      pure ({ record := fun value attributes => do
        gate.enter
        state.atomically do
          let st ← get
          set { st with counters := st.counters ++
            [({ name := name, value := value, attributes := attributes } : CounterRecord)] } } :
        Otel.Counter)
    upDownCounter := fun _ _ => pure Otel.UpDownCounter.inert
    gauge := fun _ _ => pure Otel.Gauge.inert
    histogram := fun _ _ => pure Otel.Histogram.inert }

private def throwingRecordingMeter (canary : String) : Otel.Meter :=
  { scope := {}
    counter := fun _name _options => do
      let counter : Otel.Counter :=
        { record := fun _value _attributes => do
            throw (IO.userError canary) }
      pure counter
    upDownCounter := fun _ _ => pure Otel.UpDownCounter.inert
    gauge := fun _ _ => pure Otel.Gauge.inert
    histogram := fun _ _ => pure Otel.Histogram.inert }

private def throwingTracer (canary : String) : Otel.Tracer :=
  { isInert := false
    startSpanImpl := fun _ _ _ _ _ => throw (IO.userError canary) }

private def throwingSpanTracer (canary : String) : Otel.Tracer :=
  { isInert := false
    startSpanImpl := fun _ _ _ _ _ =>
      pure
        { context :=
            { traceId := { hi := 9, lo := 9 }, spanId := ⟨9⟩, flags := 1, traceState := "" }
          isRecording := true
          recordAttribute := fun _ _ => throw (IO.userError canary)
          recordAttributes := fun _ => throw (IO.userError canary)
          recordEvent := fun _ _ => throw (IO.userError canary)
          recordLink := fun _ _ => throw (IO.userError canary)
          updateName := fun _ => throw (IO.userError canary)
          setStatus := fun _ => throw (IO.userError canary)
          recordException := fun _ _ _ _ => throw (IO.userError canary)
          endSpan := throw (IO.userError canary) } }

private def throwingLogger (canary : String) : Otel.Logger :=
  { Otel.Logger.noop with
      resolve := some ((throw (IO.userError canary)) : IO (Option Otel.LoggerTarget)) }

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

private def checkQueuePressure : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS queue-pressure: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL queue-pressure: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let config ← makeConfigCapacity 2
  let capacity := config.queueCapacity
  let attempts := 6
  let gate ← newGate
  let tracerState ← Std.Mutex.new ({} : RecordingState)
  let logState ← Std.Mutex.new ({} : RecordingLogState)
  let meterState ← Std.Mutex.new ({} : RecordingMeterState)
  let logger ← recordingLogger logState
  let telemetry : Otel.Telemetry :=
    { tracer := recordingTracer tracerState
      logger := logger
      meter := gatedRecordingMeter meterState gate }
  let adapter ← LlmOtel.Adapter.create config telemetry
  let hooks := LlmOtel.Adapter.hooks adapter
  let usage : UsageReport := { availability := .complete, input := .known 1 }
  let observation :=
    buildObservation "requested-model" (some "dep-a") none .owner .success usage 1 false 10
  let driveExchange : IO Bool := do
    try
      let ingress ← hooks.ingressStart (ingressFacts .client)
      let attempt ← hooks.attemptStart
        (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress))
      hooks.attemptEnd attempt observation
      hooks.ingressEnd ingress { outcome := .completed, mode := some .stream }
      pure true
    catch _ =>
      pure false

  let firstOk ← driveExchange
  gate.waitEntered 1
  let enteredBefore := ← gate.enteredCount
  let mut hooksOk := firstOk
  for _ in List.range (attempts - 1) do
    if !(← driveExchange) then
      hooksOk := false
  let statsDuring ← LlmOtel.Adapter.stats adapter
  let spansDuring ← capturedSpans tracerState
  let spansDuringOk :=
    spansDuring.length == attempts * 2
      && spansDuring.all fun span => span.status.code == .ok
  expect "while the worker is blocked every hook returns and all ingress/attempt spans end normally"
    (hooksOk && enteredBefore == 1 && spansDuringOk)
    s!"hooksOk={hooksOk}, entered={enteredBefore}, spans={spansDuring.length}, spansOk={spansDuringOk}"
  let duringOk :=
    statsDuring.accepted == capacity
      && statsDuring.pendingRecords + statsDuring.inFlightRecords <= capacity
      && statsDuring.pendingRecords + statsDuring.inFlightRecords == capacity
      && statsDuring.overflowDrops == attempts - capacity
      && statsDuring.failedRecords == 0
      && statsDuring.failedBatches == 0
      && statsDuring.shutdownDrops == 0
  expect "queue pressure counts accepted at capacity, overflow drops as attempts minus capacity and no failed records"
    duringOk s!"stats={reprStr statsDuring}"

  gate.release
  LlmOtel.Adapter.flush adapter
  let statsAfterFlush ← LlmOtel.Adapter.stats adapter
  let logsAfterFlush ← capturedLogs logState
  let countersAfterFlush ← capturedCounters meterState
  let flushCallsAfterFlush ← logState.atomically do pure (← get).flushCalls
  let shutdownCallsAfterFlush ← logState.atomically do pure (← get).shutdownCalls
  let flushOk :=
    statsAfterFlush.exportedRecords == capacity
      && statsAfterFlush.pendingRecords == 0
      && statsAfterFlush.inFlightRecords == 0
      && statsAfterFlush.overflowDrops == attempts - capacity
      && statsAfterFlush.failedRecords == 0
      && logsAfterFlush.length == capacity
      && countersAfterFlush.length == capacity
  expect "flush drains accepted tasks with exportedRecords at capacity and no pending records"
    flushOk
    s!"stats={reprStr statsAfterFlush}, logs={logsAfterFlush.length}, counters={countersAfterFlush.length}"

  LlmOtel.Adapter.shutdown adapter
  let statsShutdown ← LlmOtel.Adapter.stats adapter
  let flushCallsShutdown ← logState.atomically do pure (← get).flushCalls
  let shutdownCallsShutdown ← logState.atomically do pure (← get).shutdownCalls
  expect "adapter shutdown drains and stops one worker without flushing or shutting down telemetry handles"
    (statsShutdown.stopped && statsShutdown.shutdownRequested
      && statsShutdown.workerStops == 1
      && flushCallsAfterFlush == 0 && shutdownCallsAfterFlush == 0
      && flushCallsShutdown == 0 && shutdownCallsShutdown == 0)
    s!"stats={reprStr statsShutdown}, flushCalls={flushCallsShutdown}, shutdownCalls={shutdownCallsShutdown}"

  let postShutdownOk ← driveExchange
  let statsAfterDrop ← LlmOtel.Adapter.stats adapter
  let spansAfterDrop ← capturedSpans tracerState
  let dropOk :=
    postShutdownOk
      && statsAfterDrop.shutdownDrops == 1
      && statsAfterDrop.accepted == capacity
      && statsAfterDrop.exportedRecords == capacity
      && spansAfterDrop.length == (attempts + 1) * 2
      && spansAfterDrop.all fun span => span.status.code == .ok
  expect "an attempt after shutdown returns normally, ends spans and counts a shutdown drop"
    dropOk
    s!"hookOk={postShutdownOk}, stats={reprStr statsAfterDrop}, spans={spansAfterDrop.length}"

  LlmOtel.Adapter.shutdown adapter
  let statsSecondShutdown ← LlmOtel.Adapter.stats adapter
  expect "a second adapter shutdown is idempotent and stops no second worker"
    (statsSecondShutdown == statsAfterDrop && statsSecondShutdown.workerStops == 1
      && statsSecondShutdown.stopped)
    s!"stats={reprStr statsSecondShutdown}"

  Otel.Logger.log logger .info (Otel.Value.string "direct-after-adapter-shutdown") []
  let logsAfterDirect ← capturedLogs logState
  expect "the application-owned logger remains usable after adapter shutdown"
    (logsAfterDirect.length == capacity + 1)
    s!"logs={logsAfterDirect.length}"

  let errorCanary := "CANARY_QUEUE_CONSUMER_EXCEPTION"
  let errorTracerState ← Std.Mutex.new ({} : RecordingState)
  let errorLogState ← Std.Mutex.new ({} : RecordingLogState)
  let errorLogger ← recordingLogger errorLogState
  let errorTelemetry : Otel.Telemetry :=
    { tracer := recordingTracer errorTracerState
      logger := errorLogger
      meter := throwingRecordingMeter errorCanary }
  let errorAdapter ← LlmOtel.Adapter.create (← makeConfigCapacity 4) errorTelemetry
  let errorHooks := LlmOtel.Adapter.hooks errorAdapter
  let errorHookOk ← try
      let ingress ← errorHooks.ingressStart (ingressFacts .client)
      let attempt ← errorHooks.attemptStart
        (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress))
      errorHooks.attemptEnd attempt observation
      errorHooks.ingressEnd ingress { outcome := .completed, mode := some .stream }
      pure true
    catch _ =>
      pure false
  LlmOtel.Adapter.flush errorAdapter
  let errorStats ← LlmOtel.Adapter.stats errorAdapter
  let errorSpans ← capturedSpans errorTracerState
  let errorLogs ← capturedLogs errorLogState
  let errorOk :=
    errorHookOk
      && errorStats.accepted == 1
      && errorStats.failedBatches == 1
      && errorStats.failedRecords == 1
      && errorStats.exportedRecords == 0
      && errorStats.pendingRecords == 0
      && errorStats.inFlightRecords == 0
      && errorSpans.length == 2
      && errorLogs.isEmpty
  expect "a throwing counter record is contained by the worker with failed batch and record accounting"
    errorOk
    s!"hookOk={errorHookOk}, stats={reprStr errorStats}, spans={errorSpans.length}, logs={errorLogs.length}"
  let errorControlSpan : Otel.SpanData :=
    { ctx := Otel.SpanContext.invalid
      name := "control-span"
      startUnixNano := 0
      endUnixNano := 0
      attributes := [("control.attr", Otel.Value.string errorCanary)]
      status := { code := .error, message := errorCanary } }
  let errorControlLog : Otel.LogRecord :=
    { timeUnixNano := 0
      observedTimeUnixNano := 0
      severityNumber := 0
      severityText := "ERROR"
      body := Otel.Value.string errorCanary
      attributes := [("control.attr", Otel.Value.string errorCanary)] }
  expect "the worker exception text is absent from captured spans and logs"
    (spansContain [errorControlSpan] errorCanary
      && logsContain [errorControlLog] errorCanary
      && !spansContain errorSpans errorCanary && !logsContain errorLogs errorCanary)
    "the worker exception text appeared in an exported record"
  LlmOtel.Adapter.shutdown errorAdapter
  okRef.get

private def checkContainment : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS containment: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL containment: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let config ← makeConfig false
  let configOne ← makeConfigCapacity 1
  let usage : UsageReport := { availability := .complete, input := .known 1 }
  let observation :=
    buildObservation "requested-model" (some "dep-a") none .owner .success usage 1 false 10
  let tracerCanary := "CANARY_TRACER_EXCEPTION"
  let spanCanary := "CANARY_SPAN_EXCEPTION"
  let loggerCanary := "CANARY_LOGGER_EXCEPTION"
  let meterCanary := "CANARY_METER_EXCEPTION"
  let canaries := [tracerCanary, spanCanary, loggerCanary, meterCanary]

  -- Throwing tracer start: start hooks return default handles and end hooks return normally.
  let tracerStateA ← Std.Mutex.new ({} : RecordingState)
  let logStateA ← Std.Mutex.new ({} : RecordingLogState)
  let meterStateA ← Std.Mutex.new ({} : RecordingMeterState)
  let loggerA ← recordingLogger logStateA
  let adapterA ← LlmOtel.Adapter.create config
    { tracer := throwingTracer tracerCanary
      logger := loggerA
      meter := recordingMeter meterStateA }
  let hooksA := LlmOtel.Adapter.hooks adapterA
  let (ingressA, attemptA, hooksAOk) ← try
      let ingress ← hooksA.ingressStart (ingressFacts .client)
      let attempt ← hooksA.attemptStart
        (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress))
      hooksA.ingressEnd ingress { outcome := .completed, mode := some .stream }
      hooksA.attemptEnd attempt observation
      pure (ingress, attempt, true)
    catch _ =>
      pure (IngressHandle.none, AttemptHandle.none, false)
  let unknownAOk ← try
      hooksA.ingressEnd (IngressHandle.ofToken 999999) { outcome := .failed }
      hooksA.ingressEnd IngressHandle.none { outcome := .failed }
      hooksA.attemptEnd (AttemptHandle.ofToken 999999) observation
      hooksA.attemptEnd AttemptHandle.none observation
      pure true
    catch _ =>
      pure false
  let spansA ← capturedSpans tracerStateA
  let logsA ← capturedLogs logStateA
  let countersA ← capturedCounters meterStateA
  expect "a throwing tracer start returns default handles and end hooks return normally"
    (hooksAOk && unknownAOk && ingressA == IngressHandle.none
      && attemptA == AttemptHandle.none && spansA.isEmpty && logsA.isEmpty
      && countersA.isEmpty)
    s!"hooksOk={hooksAOk}, unknownOk={unknownAOk}, spans={spansA.length}, logs={logsA.length}, counters={countersA.length}"
  LlmOtel.Adapter.shutdown adapterA

  -- Throwing span recording/end methods on valid handles: end hooks still return normally.
  let tracerStateB ← Std.Mutex.new ({} : RecordingState)
  let logStateB ← Std.Mutex.new ({} : RecordingLogState)
  let meterStateB ← Std.Mutex.new ({} : RecordingMeterState)
  let loggerB ← recordingLogger logStateB
  let adapterB ← LlmOtel.Adapter.create config
    { tracer := throwingSpanTracer spanCanary
      logger := loggerB
      meter := recordingMeter meterStateB }
  let hooksB := LlmOtel.Adapter.hooks adapterB
  let (ingressB, attemptB, hooksBOk) ← try
      let ingress ← hooksB.ingressStart (ingressFacts .client)
      let attempt ← hooksB.attemptStart
        (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress))
      hooksB.attemptEnd attempt observation
      hooksB.ingressEnd ingress { outcome := .completed, mode := some .stream }
      pure (ingress, attempt, true)
    catch _ =>
      pure (IngressHandle.none, AttemptHandle.none, false)
  LlmOtel.Adapter.flush adapterB
  let spansB ← capturedSpans tracerStateB
  let logsB ← capturedLogs logStateB
  let countersB ← capturedCounters meterStateB
  expect "valid handle end callbacks contain throwing span recording and end methods"
    (hooksBOk && IngressHandle.token? ingressB != none
      && AttemptHandle.token? attemptB != none && spansB.isEmpty
      && logsB.length == 1 && countersB.length == 1)
    s!"hooksOk={hooksBOk}, spans={spansB.length}, logs={logsB.length}, counters={countersB.length}"
  LlmOtel.Adapter.shutdown adapterB

  -- Throwing logger resolver on the worker.
  let tracerStateC ← Std.Mutex.new ({} : RecordingState)
  let meterStateC ← Std.Mutex.new ({} : RecordingMeterState)
  let adapterC ← LlmOtel.Adapter.create config
    { tracer := recordingTracer tracerStateC
      logger := throwingLogger loggerCanary
      meter := recordingMeter meterStateC }
  let hooksC := LlmOtel.Adapter.hooks adapterC
  let hooksCOk ← try
      let ingress ← hooksC.ingressStart (ingressFacts .client)
      let attempt ← hooksC.attemptStart
        (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress))
      hooksC.attemptEnd attempt observation
      hooksC.ingressEnd ingress { outcome := .completed, mode := some .stream }
      pure true
    catch _ =>
      pure false
  LlmOtel.Adapter.flush adapterC
  let statsC ← LlmOtel.Adapter.stats adapterC
  let spansC ← capturedSpans tracerStateC
  let countersC ← capturedCounters meterStateC
  let loggerOk :=
    hooksCOk
      && statsC.accepted == 1
      && statsC.failedBatches == 1
      && statsC.failedRecords == 1
      && statsC.exportedRecords == 0
      && spansC.length == 2
      && countersC.length == 1
  expect "a throwing logger resolver is contained by the worker with failed batch accounting"
    loggerOk
    s!"hookOk={hooksCOk}, stats={reprStr statsC}, spans={spansC.length}, counters={countersC.length}"
  LlmOtel.Adapter.shutdown adapterC

  -- Throwing meter counter record on the worker.
  let tracerStateD ← Std.Mutex.new ({} : RecordingState)
  let logStateD ← Std.Mutex.new ({} : RecordingLogState)
  let loggerD ← recordingLogger logStateD
  let adapterD ← LlmOtel.Adapter.create config
    { tracer := recordingTracer tracerStateD
      logger := loggerD
      meter := throwingRecordingMeter meterCanary }
  let hooksD := LlmOtel.Adapter.hooks adapterD
  let hooksDOk ← try
      let ingress ← hooksD.ingressStart (ingressFacts .client)
      let attempt ← hooksD.attemptStart
        (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress))
      hooksD.attemptEnd attempt observation
      hooksD.ingressEnd ingress { outcome := .completed, mode := some .stream }
      pure true
    catch _ =>
      pure false
  LlmOtel.Adapter.flush adapterD
  let statsD ← LlmOtel.Adapter.stats adapterD
  let spansD ← capturedSpans tracerStateD
  let logsD ← capturedLogs logStateD
  let meterOk :=
    hooksDOk
      && statsD.accepted == 1
      && statsD.failedBatches == 1
      && statsD.failedRecords == 1
      && statsD.exportedRecords == 0
      && spansD.length == 2
      && logsD.isEmpty
  expect "a throwing meter counter record is contained by the worker with failed batch accounting"
    meterOk
    s!"hookOk={hooksDOk}, stats={reprStr statsD}, spans={spansD.length}, logs={logsD.length}"
  LlmOtel.Adapter.shutdown adapterD

  -- Enqueue failure paths: overflow and shutdown drops return normally and end spans.
  let gateE ← newGate
  let tracerStateE ← Std.Mutex.new ({} : RecordingState)
  let logStateE ← Std.Mutex.new ({} : RecordingLogState)
  let meterStateE ← Std.Mutex.new ({} : RecordingMeterState)
  let loggerE ← recordingLogger logStateE
  let adapterE ← LlmOtel.Adapter.create configOne
    { tracer := recordingTracer tracerStateE
      logger := loggerE
      meter := gatedRecordingMeter meterStateE gateE }
  let hooksE := LlmOtel.Adapter.hooks adapterE
  let driveE : IO Bool := do
    try
      let ingress ← hooksE.ingressStart (ingressFacts .client)
      let attempt ← hooksE.attemptStart
        (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress))
      hooksE.attemptEnd attempt observation
      hooksE.ingressEnd ingress { outcome := .completed, mode := some .stream }
      pure true
    catch _ =>
      pure false
  let firstEOk ← driveE
  gateE.waitEntered 1
  let secondEOk ← driveE
  let statsE1 ← LlmOtel.Adapter.stats adapterE
  let spansE1 ← capturedSpans tracerStateE
  expect "attempt-end hooks return normally on an overflow drop and still end their spans"
    (firstEOk && secondEOk && statsE1.accepted == 1 && statsE1.overflowDrops == 1
      && statsE1.failedRecords == 0 && statsE1.shutdownDrops == 0
      && spansE1.length == 4
      && spansE1.all fun span => span.status.code == .ok)
    s!"firstOk={firstEOk}, secondOk={secondEOk}, stats={reprStr statsE1}, spans={spansE1.length}"
  gateE.release
  LlmOtel.Adapter.flush adapterE
  let statsE2 ← LlmOtel.Adapter.stats adapterE
  expect "flush after overflow drains the one accepted task"
    (statsE2.exportedRecords == 1 && statsE2.pendingRecords == 0
      && statsE2.inFlightRecords == 0 && statsE2.failedRecords == 0)
    s!"stats={reprStr statsE2}"
  LlmOtel.Adapter.shutdown adapterE
  let thirdEOk ← driveE
  let statsE3 ← LlmOtel.Adapter.stats adapterE
  let spansE ← capturedSpans tracerStateE
  let logsE ← capturedLogs logStateE
  let countersE ← capturedCounters meterStateE
  expect "attempt-end hooks return normally on a shutdown drop and still end their spans"
    (thirdEOk && statsE3.shutdownDrops == 1 && statsE3.accepted == 1
      && statsE3.exportedRecords == 1 && spansE.length == 6
      && spansE.all fun span => span.status.code == .ok)
    s!"thirdOk={thirdEOk}, stats={reprStr statsE3}, spans={spansE.length}"

  -- A later healthy adapter still emits spans, counters and logs.
  let healthyRun ← runTerminalExchange config
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner none)
    (buildObservation "requested-model" (some "dep-a") none .owner .success usage 1 false 10)
  expect "a later healthy adapter exchange still emits spans, logs and counters"
    (healthyRun.spans.length == 2 && healthyRun.logs.length == 1
      && healthyRun.counters.length == 1 && healthyRun.stats.accepted == 1
      && healthyRun.stats.exportedRecords == 1)
    s!"spans={healthyRun.spans.length}, logs={healthyRun.logs.length}, counters={healthyRun.counters.length}, stats={reprStr healthyRun.stats}"

  let allSpans :=
    spansA ++ spansB ++ spansC ++ spansD ++ spansE ++ healthyRun.spans
  let allLogs :=
    logsA ++ logsB ++ logsD ++ logsE ++ healthyRun.logs
  let allCounters :=
    countersA ++ countersB ++ countersC ++ countersE ++ healthyRun.counters

  let controlSpan : Otel.SpanData :=
    { ctx := Otel.SpanContext.invalid
      name := "control-span"
      startUnixNano := 0
      endUnixNano := 0
      attributes := [("control.attr", Otel.Value.string tracerCanary)]
      status := { code := .error, message := spanCanary } }
  let controlLog : Otel.LogRecord :=
    { timeUnixNano := 0
      observedTimeUnixNano := 0
      severityNumber := 0
      severityText := "INFO"
      body := Otel.Value.string loggerCanary
      attributes := [("control.attr", Otel.Value.string meterCanary)] }
  let controlCounter : CounterRecord :=
    { name := "control.counter"
      value := .int 1
      attributes := [("control.attr", Otel.Value.string loggerCanary)] }
  expect "the exception-text detector finds each canary in span, status, log, attribute and counter controls"
    (spansContain [controlSpan] tracerCanary && spansContain [controlSpan] spanCanary
      && logsContain [controlLog] loggerCanary && logsContain [controlLog] meterCanary
      && countersContain [controlCounter] loggerCanary)
    "a synthetic exception-text control was not detected"

  let allCanariesAbsent :=
    canaries.all fun canary =>
      !spansContain allSpans canary
        && !logsContain allLogs canary
        && !countersContain allCounters canary
  expect "no exception text from throwing tracer, span, logger or meter appears in any captured record"
    allCanariesAbsent
    s!"present={canaries.filter fun canary =>
      spansContain allSpans canary || logsContain allLogs canary
        || countersContain allCounters canary}"
  okRef.get

private def stripUrlSchemes (text : String) : String :=
  ((text.toLower.replace "https://" "").replace "http://" "")

private def dependencyTextForbidden (tokens : List String) (text : String) : Bool :=
  let normalized := stripUrlSchemes text
  tokens.any fun token => containsCanary normalized token

private def checkInferencePath : IO Bool := do
  let okRef ← IO.mkRef true
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS inference-path: {label}"
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL inference-path: {label}: {detail}"
    okRef.set false
  let expect (label : String) (condition : Bool) (detail : String) : IO Unit := do
    if condition then pass label else fail label detail

  let config ← makeConfig false
  let gate ← newGate
  let tracerState ← Std.Mutex.new ({} : RecordingState)
  let meterState ← Std.Mutex.new ({} : RecordingMeterState)
  let writerState ← Std.Mutex.new ({} : WriterState)
  let logger ← recordingDirectLogger writerState
  let adapter ← LlmOtel.Adapter.create config
    { tracer := recordingTracer tracerState
      logger := logger
      meter := gatedRecordingMeter meterState gate }
  let hooks := LlmOtel.Adapter.hooks adapter
  let usage : UsageReport := { availability := .complete, input := .known 7 }
  let observation :=
    buildObservation "requested-model" (some "dep-a") none .owner .success usage 2 false 90
  let hooksOk ← try
      let ingress ← hooks.ingressStart (ingressFacts .client)
      let attempt ← hooks.attemptStart
        (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingress))
      hooks.attemptEnd attempt observation
      hooks.ingressEnd ingress { outcome := .completed, mode := some .stream }
      pure true
    catch _ =>
      pure false
  gate.waitEntered 1
  let gateEntered ← gate.enteredCount
  let writerCallsBlocked ← writerState.atomically do pure (← get).calls
  let spansBlocked ← capturedSpans tracerState
  expect "inference hooks complete and no collector or sink writer is entered while the worker is blocked"
    (hooksOk && gateEntered == 1 && writerCallsBlocked == 0
      && spansBlocked.length == 2
      && spansBlocked.all fun span => span.status.code == .ok)
    s!"hooksOk={hooksOk}, gateEntered={gateEntered}, writerCalls={writerCallsBlocked}, spans={spansBlocked.length}"
  gate.release
  LlmOtel.Adapter.flush adapter
  let writerCallsAfter ← writerState.atomically do pure (← get).calls
  let writerRecords ← writerState.atomically do pure (← get).records
  let countersAfter ← capturedCounters meterState
  let statsAfter ← LlmOtel.Adapter.stats adapter
  let writerLogOk :=
    match writerRecords with
    | [record] => logBodyString record == some LlmOtel.terminalLogBody
    | _ => false
  expect "after release and flush the worker writes exactly one log record through the sink writer"
    (writerCallsAfter == 1 && writerLogOk && countersAfter.length == 1
      && statsAfter.accepted == 1 && statsAfter.exportedRecords == 1
      && statsAfter.failedRecords == 0)
    s!"writerCalls={writerCallsAfter}, logOk={writerLogOk}, counters={countersAfter.length}, stats={reprStr statsAfter}"

  let lakefilePath ← do
    if ← System.FilePath.pathExists "lakefile.lean" then
      pure "lakefile.lean"
    else
      pure "packages/otel-leanin/lakefile.lean"
  let manifestPath ← do
    if ← System.FilePath.pathExists "lake-manifest.json" then
      pure "lake-manifest.json"
    else
      pure "packages/otel-leanin/lake-manifest.json"
  let lakefileText ← IO.FS.readFile lakefilePath
  let manifestText ← IO.FS.readFile manifestPath
  let forbiddenTokens := ["exporter", "collector", "http", "otlp", "grpc", "curl"]
  let requireLines :=
    (lakefileText.splitOn "\n").filter fun line =>
      (line.trimAscii.toString).startsWith "require "
  let extractRequireName (line : String) : Option String :=
    let tokens := ((line.trimAscii.toString).splitOn " ").filter fun token => token != ""
    match tokens with
    | "require" :: name :: _ =>
        some (((name.replace "«" "").replace "»" ""))
    | _ => none
  let requireNames := requireLines.filterMap extractRequireName
  let allowedRequireNames := ["leanin-llm", "leanin-otel-api", "leanin"]
  let requireSetOk :=
    requireNames.length == 3
      && allowedRequireNames.all fun name => requireNames.contains name
  let lakefileDependencyText := String.intercalate "\n" requireLines
  let forbiddenAbsent :=
    !dependencyTextForbidden forbiddenTokens lakefileDependencyText
      && !dependencyTextForbidden forbiddenTokens manifestText
  expect "the package lakefile and manifest dependency set contains no exporter, collector or HTTP package"
    (requireSetOk && forbiddenAbsent)
    s!"requireNames={reprStr requireNames}, forbiddenAbsent={forbiddenAbsent}"

  let positiveDependencyText :=
    "require http from \"https://example.invalid/collector-exporter\""
  let negativeDependencyText :=
    "require «leanin-otel-api» from git \"https://github.com/scidonia/leanin-otel.git\"@\"v0.4.0\" / \"packages/api\""
  let dependencyDetectorOk :=
    dependencyTextForbidden forbiddenTokens positiveDependencyText
      && !dependencyTextForbidden forbiddenTokens negativeDependencyText
  expect "the dependency token detector fires on an HTTP/exporter package and not on the pinned OTel API requirement"
    dependencyDetectorOk
    s!"positive={dependencyTextForbidden forbiddenTokens positiveDependencyText}, negative={dependencyTextForbidden forbiddenTokens negativeDependencyText}"
  LlmOtel.Adapter.shutdown adapter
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
  | "queue-pressure" => checkQueuePressure
  | "containment" => checkContainment
  | "inference-path" => checkInferencePath
  | _ =>
      IO.println s!"FAIL {scenario}: unknown scenario"
      pure false

private def allScenarios : List String :=
  ["config", "spans", "http-spans", "terminal-usage", "terminal-labels",
    "terminal-privacy", "terminal-truncation", "queue-pressure", "containment",
    "inference-path"]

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
