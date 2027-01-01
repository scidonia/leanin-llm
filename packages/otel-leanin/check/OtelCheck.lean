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

Scenarios: config, spans, http-spans.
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
  okRef.get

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
  let (stateOn, tracerOn) ← freshRecording
  let adapterOn ← LlmOtel.Adapter.create configOn { tracer := tracerOn }
  let hooksOn := LlmOtel.Adapter.hooks adapterOn
  let ingressOn ← hooksOn.ingressStart (ingressFacts .client)
  let attemptOn ← hooksOn.attemptStart
    (attemptFacts (some "dep-a") .chatCompletions .stream .owner (some ingressOn))
  hooksOn.attemptEnd attemptOn (terminalObservation (some "dep-a") .success)
  hooksOn.ingressEnd ingressOn { outcome := .completed, mode := some .stream }
  let spansOn ← capturedSpans stateOn
  let startsOn ← capturedStarts stateOn
  expect "httpSpansEnabled=true starts zero spans and returns default handles"
    (spansOn.isEmpty && startsOn.isEmpty
      && ingressOn == IngressHandle.none && attemptOn == AttemptHandle.none
      && IngressHandle.token? ingressOn == none && AttemptHandle.token? attemptOn == none)
    s!"ended={spansOn.length}, starts={startsOn.length}"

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
  okRef.get

private def runScenario (scenario : String) : IO Bool := do
  match scenario with
  | "config" => checkConfig
  | "spans" => checkSpans
  | "http-spans" => checkHttpSpans
  | _ =>
      IO.println s!"FAIL {scenario}: unknown scenario"
      pure false

private def allScenarios : List String := ["config", "spans", "http-spans"]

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
