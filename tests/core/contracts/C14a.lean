import Llm

open Llm
open Llm.Deployment
open Llm.Lifecycle
open Llm.Instrumentation
open Llm.Usage

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def render {α : Type} [Repr α] (x : α) : String :=
  toString (repr x)

def caughtErrorMessage? {α : Type} (act : IO α) : IO (Option String) := do
  try
    let _ ← act
    pure none
  catch e =>
    let msg := match e with
      | .userError m => m
      | _ => toString e
    pure (some msg)

def didNotThrowUnit (act : IO Unit) : IO Bool := do
  try
    act
    pure true
  catch _ => pure false

def expectSome {α : Type} (label : String) : Option α → IO α
  | some x => pure x
  | none => throw <| IO.userError s!"{label}: missing recorded value"

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

def expectMarker? (source : String) : Option String :=
  let markerPrefix := "-- expect:"
  let rec go (lines : List String) : Option String :=
    match lines with
    | [] => none
    | line :: rest =>
        let trimmed := trimStr line
        if trimmed.startsWith markerPrefix then
          some (trimStr (String.ofList
            (trimmed.toList.drop markerPrefix.toList.length)))
        else go rest
  go (source.splitOn "\n")

def writeProbe (dir : System.FilePath) (name src : String) : IO System.FilePath := do
  let path := System.FilePath.mk (dir.toString ++ "/" ++ name ++ ".lean")
  IO.FS.writeFile path src
  pure path

def runLean (dir : System.FilePath) (path : System.FilePath) : IO IO.Process.Output :=
  IO.Process.output {
    cmd := "lean"
    args := #[path.toString]
    cwd := some dir
    inheritEnv := true
  }

def secretPayloadMarker : String := "SECRET_PAYLOAD_MARKER"
def secretResponseMarker : String := "SECRET_RESPONSE_MARKER"
def secretCredentialMarker : String := "Bearer SECRET_CREDENTIAL_MARKER"
def secretExceptionMarker : String := "SECRET_EXCEPTION_MARKER"

def syntheticObservation : Observation := {
  provider := ProviderId.deepSeek
  operation := .chatCompletions
  requestedModel := "deepseek-chat"
  deploymentId := some "dep-primary"
  observedModel := some "deepseek-chat"
  usageRole := .owner
  outcome := .success
  usage := {
    availability := .complete
    input := .known 10
    output := .known 5
    totalReported := .known 15
  }
  cost := none
  sseEvents := 2
  trailingUsage := true
  responseBytes := 128
}

def outcomeLabel : IngressOutcome → String
  | .completed => "completed"
  | .refused => "refused"
  | .cancelled => "cancelled"
  | .deadline => "deadline"
  | .limitBreach => "limitBreach"
  | .closedEarly => "closedEarly"
  | .failed => "failed"

structure EventLog where
  events : IO.Ref (List String)
  ingressStarts : IO.Ref Nat
  ingressEnds : IO.Ref Nat
  attemptStarts : IO.Ref Nat
  attemptEnds : IO.Ref Nat
  ingressStartFacts : IO.Ref (Option IngressFacts)
  ingressStartHandle : IO.Ref (Option IngressHandle)
  ingressEndHandle : IO.Ref (Option IngressHandle)
  ingressEndFacts : IO.Ref (Option IngressEndFacts)
  attemptStartFacts : IO.Ref (Option AttemptFacts)
  attemptStartHandle : IO.Ref (Option AttemptHandle)
  attemptEndHandle : IO.Ref (Option AttemptHandle)
  attemptEndObservation : IO.Ref (Option Observation)
  rendered : IO.Ref (List String)

def freshLog : IO EventLog := do
  let events ← IO.mkRef ([] : List String)
  let ingressStarts ← IO.mkRef (0 : Nat)
  let ingressEnds ← IO.mkRef (0 : Nat)
  let attemptStarts ← IO.mkRef (0 : Nat)
  let attemptEnds ← IO.mkRef (0 : Nat)
  let ingressStartFacts ← IO.mkRef (none : Option IngressFacts)
  let ingressStartHandle ← IO.mkRef (none : Option IngressHandle)
  let ingressEndHandle ← IO.mkRef (none : Option IngressHandle)
  let ingressEndFacts ← IO.mkRef (none : Option IngressEndFacts)
  let attemptStartFacts ← IO.mkRef (none : Option AttemptFacts)
  let attemptStartHandle ← IO.mkRef (none : Option AttemptHandle)
  let attemptEndHandle ← IO.mkRef (none : Option AttemptHandle)
  let attemptEndObservation ← IO.mkRef (none : Option Observation)
  let rendered ← IO.mkRef ([] : List String)
  pure {
    events := events
    ingressStarts := ingressStarts
    ingressEnds := ingressEnds
    attemptStarts := attemptStarts
    attemptEnds := attemptEnds
    ingressStartFacts := ingressStartFacts
    ingressStartHandle := ingressStartHandle
    ingressEndHandle := ingressEndHandle
    ingressEndFacts := ingressEndFacts
    attemptStartFacts := attemptStartFacts
    attemptStartHandle := attemptStartHandle
    attemptEndHandle := attemptEndHandle
    attemptEndObservation := attemptEndObservation
    rendered := rendered
  }

def recordingHooks (counter : IO.Ref USize) (log : EventLog) : Hooks :=
  {
    ingressStart := fun facts => do
      log.events.modify (· ++ ["ingressStart"])
      log.ingressStarts.modify (· + 1)
      log.ingressStartFacts.set (some facts)
      log.rendered.modify (· ++ [render facts])
      counter.modify (· + 1)
      let token ← counter.get
      let handle := IngressHandle.ofToken token
      log.ingressStartHandle.set (some handle)
      log.rendered.modify (· ++ [render handle])
      pure handle
    ingressEnd := fun handle facts => do
      log.events.modify (· ++ ["ingressEnd"])
      log.ingressEnds.modify (· + 1)
      log.ingressEndHandle.set (some handle)
      log.ingressEndFacts.set (some facts)
      log.rendered.modify (· ++ [render handle, render facts])
    attemptStart := fun facts => do
      log.events.modify (· ++ ["attemptStart"])
      log.attemptStarts.modify (· + 1)
      log.attemptStartFacts.set (some facts)
      log.rendered.modify (· ++ [render facts])
      counter.modify (· + 1)
      let token ← counter.get
      let handle := AttemptHandle.ofToken token
      log.attemptStartHandle.set (some handle)
      log.rendered.modify (· ++ [render handle])
      pure handle
    attemptEnd := fun handle observation => do
      log.events.modify (· ++ ["attemptEnd"])
      log.attemptEnds.modify (· + 1)
      log.attemptEndHandle.set (some handle)
      log.attemptEndObservation.set (some observation)
      log.rendered.modify (· ++ [render handle, render observation])
  }

def checkIngressCycle (label : String) (startFacts : IngressFacts)
    (endFacts : IngressEndFacts) : IO (List String) := do
  let counter ← IO.mkRef (0 : USize)
  let log ← freshLog
  let hooks := recordingHooks counter log
  let returned ← Llm.Instrumentation.Hooks.runIngressStart hooks startFacts
  let callbackHandle ← expectSome (label ++ ": ingressStart handle")
    (← log.ingressStartHandle.get)
  let seenStartFacts ← expectSome (label ++ ": ingressStart facts")
    (← log.ingressStartFacts.get)
  ensure (seenStartFacts == startFacts) s!"{label}: ingressStart facts changed"
  ensure (returned == callbackHandle)
    s!"{label}: runIngressStart returned a different handle"
  ensure (returned.token? == callbackHandle.token?)
    s!"{label}: returned handle token differs from allocated token"
  ensure (returned.token? == some (1 : USize))
    s!"{label}: returned token is not the allocated token: {repr returned.token?}"
  let startCount ← log.ingressStarts.get
  ensure (startCount == 1) s!"{label}: ingressStart count {startCount}"
  let endCountBefore ← log.ingressEnds.get
  ensure (endCountBefore == 0)
    s!"{label}: ingressEnd invoked before runIngressEnd: {endCountBefore}"
  let endOk ← didNotThrowUnit
    (Llm.Instrumentation.Hooks.runIngressEnd hooks returned endFacts)
  ensure endOk s!"{label}: runIngressEnd threw"
  let endCount ← log.ingressEnds.get
  ensure (endCount == 1) s!"{label}: ingressEnd count {endCount}"
  let seenEndHandle ← expectSome (label ++ ": ingressEnd handle")
    (← log.ingressEndHandle.get)
  let seenEndFacts ← expectSome (label ++ ": ingressEnd facts")
    (← log.ingressEndFacts.get)
  ensure (seenEndHandle == returned)
    s!"{label}: ingressEnd did not receive the returned handle"
  ensure (seenEndHandle.token? == returned.token?)
    s!"{label}: ingressEnd handle token mismatch"
  ensure (seenEndFacts == endFacts)
    s!"{label}: ingressEnd facts changed"
  ensure (seenEndFacts.outcome == endFacts.outcome)
    s!"{label}: ingressEnd outcome binding"
  ensure (seenEndFacts.mode == endFacts.mode)
    s!"{label}: ingressEnd mode binding"
  let evs ← log.events.get
  ensure (evs == ["ingressStart", "ingressEnd"])
    s!"{label}: event sequence {repr evs}"
  log.rendered.get

def checkAttemptCycle (label : String) (facts : AttemptFacts)
    (observation : Observation) : IO (List String) := do
  let counter ← IO.mkRef (0 : USize)
  let log ← freshLog
  let hooks := recordingHooks counter log
  let returned ← Llm.Instrumentation.Hooks.runAttemptStart hooks facts
  let callbackHandle ← expectSome (label ++ ": attemptStart handle")
    (← log.attemptStartHandle.get)
  let seenStartFacts ← expectSome (label ++ ": attemptStart facts")
    (← log.attemptStartFacts.get)
  ensure (seenStartFacts == facts) s!"{label}: attemptStart facts changed"
  ensure (seenStartFacts.provider == facts.provider)
    s!"{label}: attemptStart provider binding"
  ensure (seenStartFacts.operation == facts.operation)
    s!"{label}: attemptStart operation binding"
  ensure (seenStartFacts.mode == facts.mode)
    s!"{label}: attemptStart mode binding"
  ensure (seenStartFacts.usageRole == facts.usageRole)
    s!"{label}: attemptStart usageRole binding"
  ensure (seenStartFacts.deploymentId == facts.deploymentId)
    s!"{label}: attemptStart deploymentId binding"
  ensure (seenStartFacts.parent == facts.parent)
    s!"{label}: attemptStart parent binding"
  ensure (returned == callbackHandle)
    s!"{label}: runAttemptStart returned a different handle"
  ensure (returned.token? == callbackHandle.token?)
    s!"{label}: returned attempt handle token differs from allocated token"
  ensure (returned.token? == some (1 : USize))
    s!"{label}: returned attempt token is not the allocated token: {repr returned.token?}"
  let startCount ← log.attemptStarts.get
  ensure (startCount == 1) s!"{label}: attemptStart count {startCount}"
  let endCountBefore ← log.attemptEnds.get
  ensure (endCountBefore == 0)
    s!"{label}: attemptEnd invoked before runAttemptEnd: {endCountBefore}"
  let endOk ← didNotThrowUnit
    (Llm.Instrumentation.Hooks.runAttemptEnd hooks returned observation)
  ensure endOk s!"{label}: runAttemptEnd threw"
  let endCount ← log.attemptEnds.get
  ensure (endCount == 1) s!"{label}: attemptEnd count {endCount}"
  let seenEndHandle ← expectSome (label ++ ": attemptEnd handle")
    (← log.attemptEndHandle.get)
  let seenEndObservation ← expectSome (label ++ ": attemptEnd observation")
    (← log.attemptEndObservation.get)
  ensure (seenEndHandle == returned)
    s!"{label}: attemptEnd did not receive the returned handle"
  ensure (seenEndHandle.token? == returned.token?)
    s!"{label}: attemptEnd handle token mismatch"
  ensure (seenEndObservation == observation)
    s!"{label}: attemptEnd observation changed"
  ensure (seenEndObservation.provider == observation.provider)
    s!"{label}: attemptEnd observation provider binding"
  ensure (seenEndObservation.outcome == observation.outcome)
    s!"{label}: attemptEnd observation outcome binding"
  ensure (seenEndObservation.deploymentId == observation.deploymentId)
    s!"{label}: attemptEnd observation deploymentId binding"
  let evs ← log.events.get
  ensure (evs == ["attemptStart", "attemptEnd"])
    s!"{label}: event sequence {repr evs}"
  log.rendered.get

def callbackSignatureProbe : String :=
  r#"import Llm

open Llm.Instrumentation

def bindIngressStart (h : Hooks) : IngressFacts → IO IngressHandle := h.ingressStart
def bindIngressEnd (h : Hooks) : IngressHandle → IngressEndFacts → IO Unit := h.ingressEnd
def bindAttemptStart (h : Hooks) : AttemptFacts → IO AttemptHandle := h.attemptStart
def bindAttemptEnd (h : Hooks) : AttemptHandle → Llm.Lifecycle.Observation → IO Unit := h.attemptEnd

def bindRunIngressStart (h : Hooks) : IngressFacts → IO IngressHandle := Hooks.runIngressStart h
def bindRunIngressEnd (h : Hooks) : IngressHandle → IngressEndFacts → IO Unit := Hooks.runIngressEnd h
def bindRunAttemptStart (h : Hooks) : AttemptFacts → IO AttemptHandle := Hooks.runAttemptStart h
def bindRunAttemptEnd (h : Hooks) : AttemptHandle → Llm.Lifecycle.Observation → IO Unit := Hooks.runAttemptEnd h

def bindIngressFacts (f : IngressFacts) : Surface := f.surface

def bindIngressEndFacts (f : IngressEndFacts) : IngressOutcome × Option Llm.Deployment.Mode :=
  (f.outcome, f.mode)

def bindAttemptFacts (f : AttemptFacts) :
    Llm.Deployment.ProviderId × Llm.Deployment.Operation × Llm.Deployment.Mode ×
      Llm.Deployment.UsageRole × Option String × Option IngressHandle :=
  (f.provider, f.operation, f.mode, f.usageRole, f.deploymentId, f.parent)
"#

def handlePositiveProbe : String :=
  r#"import Llm

def ingressProbe : Llm.Instrumentation.IngressHandle :=
  Llm.Instrumentation.IngressHandle.ofToken 1

def attemptProbe : Llm.Instrumentation.AttemptHandle :=
  Llm.Instrumentation.AttemptHandle.ofToken 1
"#

def main : IO Unit := do
  let ingressFactsClient : IngressFacts := { surface := .client }
  let ingressFactsGateway : IngressFacts := { surface := .gateway }
  let ingressEndDefault : IngressEndFacts := { outcome := .completed }
  ensure (ingressEndDefault.mode == none)
    "default IngressEndFacts mode is not none"
  let ingressEndStream : IngressEndFacts := { outcome := .cancelled, mode := some .stream }
  let ingressEndFinite : IngressEndFacts := { outcome := .failed, mode := some .finite }

  -- 1. No-op default.
  let noopCandidates : List (String × Hooks) :=
    [("Hooks.noop", Llm.Instrumentation.Hooks.noop), ("default", ({} : Hooks))]
  let ingressFactCases : List (String × IngressFacts) :=
    [("client", ingressFactsClient), ("gateway", ingressFactsGateway)]
  let ingressEndCases : List (String × IngressEndFacts) :=
    [("none-default", ingressEndDefault), ("stream", ingressEndStream),
     ("finite", ingressEndFinite)]
  let modeCases : List (String × Mode) :=
    [(".finite", Mode.finite), (".stream", Mode.stream)]
  let attemptFactsBase : AttemptFacts := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    mode := .finite
    usageRole := .owner
    deploymentId := some "dep-primary"
  }
  for (hookName, hooks) in noopCandidates do
    for (surfaceName, facts) in ingressFactCases do
      let h ← Llm.Instrumentation.Hooks.runIngressStart hooks facts
      ensure (h == IngressHandle.none)
        s!"{hookName}: no-op runIngressStart {surfaceName} did not return none"
      ensure (h.token? == none)
        s!"{hookName}: no-op runIngressStart {surfaceName} token not none"
    for (modeName, facts) in ingressEndCases do
      let ok ← didNotThrowUnit
        (Llm.Instrumentation.Hooks.runIngressEnd hooks IngressHandle.none facts)
      ensure ok s!"{hookName}: no-op runIngressEnd {modeName} threw"
    for (modeName, mode) in modeCases do
      let facts : AttemptFacts := { attemptFactsBase with mode := mode }
      let h ← Llm.Instrumentation.Hooks.runAttemptStart hooks facts
      ensure (h == AttemptHandle.none)
        s!"{hookName}: no-op runAttemptStart {modeName} did not return none"
      ensure (h.token? == none)
        s!"{hookName}: no-op runAttemptStart {modeName} token not none"
      let ok ← didNotThrowUnit
        (Llm.Instrumentation.Hooks.runAttemptEnd hooks h syntheticObservation)
      ensure ok s!"{hookName}: no-op runAttemptEnd {modeName} threw"

  -- 2. Recording start and matching end with opaque handles.
  let renderedIngressDefault ←
    checkIngressCycle "ingress default mode" ingressFactsClient ingressEndDefault
  let renderedIngressStream ←
    checkIngressCycle "ingress stream mode" ingressFactsGateway ingressEndStream

  let parentIngress := IngressHandle.ofToken 7
  let attemptFactsFull : AttemptFacts := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    mode := .stream
    usageRole := .relay
    deploymentId := some "dep-primary"
    parent := some parentIngress
  }
  let attemptFactsDefaultParent : AttemptFacts := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    mode := .finite
    usageRole := .owner
    deploymentId := none
  }
  ensure (attemptFactsDefaultParent.parent == none)
    "AttemptFacts parent default is not none"
  let renderedAttemptParent ←
    checkAttemptCycle "attempt parent some" attemptFactsFull syntheticObservation
  let renderedAttemptDefault ←
    checkAttemptCycle "attempt parent default none" attemptFactsDefaultParent syntheticObservation

  -- 4. Exception containment for start and end.
  -- 4a. Throwing ingressStart.
  let throwingIngressEndCount ← IO.mkRef (0 : Nat)
  let throwingIngressEndHandle ← IO.mkRef (none : Option IngressHandle)
  let throwingIngressEndFacts ← IO.mkRef (none : Option IngressEndFacts)
  let throwingIngressStart : Hooks := {
    ingressStart := fun _ => throw (IO.userError secretExceptionMarker)
    ingressEnd := fun handle facts => do
      throwingIngressEndCount.modify (· + 1)
      throwingIngressEndHandle.set (some handle)
      throwingIngressEndFacts.set (some facts)
  }
  let rawStart? ← caughtErrorMessage? (throwingIngressStart.ingressStart ingressFactsClient)
  ensure (match rawStart? with
      | some msg => containsSubstr msg secretExceptionMarker
      | none => false)
    s!"ingressStart raw control did not throw with marker: {repr rawStart?}"
  let returnedStart ←
    Llm.Instrumentation.Hooks.runIngressStart throwingIngressStart ingressFactsClient
  ensure (returnedStart == IngressHandle.none)
    "contained throwing ingressStart did not return none"
  ensure (returnedStart.token? == none)
    "contained throwing ingressStart handle token not none"
  let okEndA ← didNotThrowUnit
    (Llm.Instrumentation.Hooks.runIngressEnd throwingIngressStart returnedStart ingressEndDefault)
  ensure okEndA "runIngressEnd threw after contained ingressStart failure"
  let endCountA ← throwingIngressEndCount.get
  ensure (endCountA == 1) s!"matching ingressEnd count after throwing start: {endCountA}"
  let endHandleA ← throwingIngressEndHandle.get
  let endFactsA ← throwingIngressEndFacts.get
  ensure (endHandleA == some IngressHandle.none)
    s!"matching ingressEnd did not receive start result none: {repr endHandleA}"
  ensure (endFactsA == some ingressEndDefault)
    "matching ingressEnd facts after contained start failure changed"

  -- 4b. Non-throwing ingressStart followed by throwing ingressEnd.
  let throwingIngressEndInvoked ← IO.mkRef (0 : Nat)
  let throwingIngressEndHooks : Hooks := {
    ingressStart := fun _ => pure (IngressHandle.ofToken 9)
    ingressEnd := fun _ _ => do
      throwingIngressEndInvoked.modify (· + 1)
      throw (IO.userError secretExceptionMarker)
  }
  let rawEnd? ← caughtErrorMessage?
    (throwingIngressEndHooks.ingressEnd (IngressHandle.ofToken 1) ingressEndDefault)
  ensure (match rawEnd? with
      | some msg => containsSubstr msg secretExceptionMarker
      | none => false)
    s!"ingressEnd raw control did not throw with marker: {repr rawEnd?}"
  let startedIngress ←
    Llm.Instrumentation.Hooks.runIngressStart throwingIngressEndHooks ingressFactsClient
  ensure (startedIngress.token? == some (9 : USize))
    "non-throwing ingressStart token mismatch"
  throwingIngressEndInvoked.set 0
  let okEndB ← didNotThrowUnit
    (Llm.Instrumentation.Hooks.runIngressEnd throwingIngressEndHooks startedIngress
      ingressEndDefault)
  ensure okEndB "runIngressEnd propagated throwing ingressEnd"
  let invokedB ← throwingIngressEndInvoked.get
  ensure (invokedB == 1) s!"throwing ingressEnd not invoked once: {invokedB}"

  -- 4c. Throwing attemptStart.
  let throwingAttemptEndCount ← IO.mkRef (0 : Nat)
  let throwingAttemptEndHandle ← IO.mkRef (none : Option AttemptHandle)
  let throwingAttemptEndObservation ← IO.mkRef (none : Option Observation)
  let throwingAttemptStart : Hooks := {
    attemptStart := fun _ => throw (IO.userError secretExceptionMarker)
    attemptEnd := fun handle observation => do
      throwingAttemptEndCount.modify (· + 1)
      throwingAttemptEndHandle.set (some handle)
      throwingAttemptEndObservation.set (some observation)
  }
  let rawAttemptStart? ←
    caughtErrorMessage? (throwingAttemptStart.attemptStart attemptFactsFull)
  ensure (match rawAttemptStart? with
      | some msg => containsSubstr msg secretExceptionMarker
      | none => false)
    s!"attemptStart raw control did not throw with marker: {repr rawAttemptStart?}"
  let returnedAttempt ←
    Llm.Instrumentation.Hooks.runAttemptStart throwingAttemptStart attemptFactsFull
  ensure (returnedAttempt == AttemptHandle.none)
    "contained throwing attemptStart did not return none"
  ensure (returnedAttempt.token? == none)
    "contained throwing attemptStart token not none"
  let okAttemptEndC ← didNotThrowUnit
    (Llm.Instrumentation.Hooks.runAttemptEnd throwingAttemptStart returnedAttempt
      syntheticObservation)
  ensure okAttemptEndC "runAttemptEnd threw after contained attemptStart failure"
  let attemptEndCountC ← throwingAttemptEndCount.get
  ensure (attemptEndCountC == 1)
    s!"matching attemptEnd count after throwing start: {attemptEndCountC}"
  let endHandleC ← throwingAttemptEndHandle.get
  let endObservationC ← throwingAttemptEndObservation.get
  ensure (endHandleC == some AttemptHandle.none)
    "matching attemptEnd did not receive start result none"
  ensure (endObservationC == some syntheticObservation)
    "matching attemptEnd observation mismatch"

  -- 4d. Non-throwing attemptStart followed by throwing attemptEnd.
  let throwingAttemptEndInvoked ← IO.mkRef (0 : Nat)
  let throwingAttemptEndHooks : Hooks := {
    attemptStart := fun _ => pure (AttemptHandle.ofToken 11)
    attemptEnd := fun _ _ => do
      throwingAttemptEndInvoked.modify (· + 1)
      throw (IO.userError secretExceptionMarker)
  }
  let rawAttemptEnd? ← caughtErrorMessage?
    (throwingAttemptEndHooks.attemptEnd (AttemptHandle.ofToken 1) syntheticObservation)
  ensure (match rawAttemptEnd? with
      | some msg => containsSubstr msg secretExceptionMarker
      | none => false)
    s!"attemptEnd raw control did not throw with marker: {repr rawAttemptEnd?}"
  let startedAttempt ←
    Llm.Instrumentation.Hooks.runAttemptStart throwingAttemptEndHooks attemptFactsFull
  ensure (startedAttempt.token? == some (11 : USize))
    "non-throwing attemptStart token mismatch"
  throwingAttemptEndInvoked.set 0
  let okAttemptEndD ← didNotThrowUnit
    (Llm.Instrumentation.Hooks.runAttemptEnd throwingAttemptEndHooks startedAttempt
      syntheticObservation)
  ensure okAttemptEndD "runAttemptEnd propagated throwing attemptEnd"
  let invokedD ← throwingAttemptEndInvoked.get
  ensure (invokedD == 1) s!"throwing attemptEnd not invoked once: {invokedD}"

  -- A contained throwing call does not prevent subsequent valid calls.
  let renderedPostIngress ←
    checkIngressCycle "post-containment ingress" ingressFactsClient ingressEndStream
  let renderedPostAttempt ←
    checkAttemptCycle "post-containment attempt" attemptFactsFull syntheticObservation

  -- 3. Payload-free facts and outcomes with affirmative detector controls.
  let outcomes : List (String × IngressOutcome) := [
    ("completed", .completed),
    ("refused", .refused),
    ("cancelled", .cancelled),
    ("deadline", .deadline),
    ("limitBreach", .limitBreach),
    ("closedEarly", .closedEarly),
    ("failed", .failed)]
  for (name, outcome) in outcomes do
    ensure (outcomeLabel outcome == name) s!"outcome label mismatch for {name}"
    let rendering := render outcome
    ensure (!rendering.isEmpty) s!"{name}: empty outcome rendering"
    ensure (containsSubstr rendering name)
      s!"{name}: outcome rendering missing constructor name: {rendering}"
    let endFacts : IngressEndFacts := { outcome := outcome }
    let endRendering := render endFacts
    ensure (containsSubstr endRendering name)
      s!"{name}: IngressEndFacts rendering missing outcome: {endRendering}"
  let surfaces : List (String × Surface) :=
    [("client", .client), ("gateway", .gateway)]
  for (name, surface) in surfaces do
    let rendering := render surface
    ensure (!rendering.isEmpty) s!"{name}: empty surface rendering"
    ensure (containsSubstr rendering name)
      s!"{name}: surface rendering missing constructor name: {rendering}"

  let factRenderings : List String := [
    render ingressFactsClient,
    render ingressFactsGateway,
    render ingressEndDefault,
    render ingressEndStream,
    render ingressEndFinite,
    render attemptFactsFull,
    render attemptFactsDefaultParent,
    render syntheticObservation,
    render (IngressHandle.ofToken 1),
    render IngressHandle.none,
    render (AttemptHandle.ofToken 1),
    render AttemptHandle.none]
  let outcomeRenderings :=
    outcomes.map (fun (_, outcome) => render outcome) ++
    outcomes.map (fun (_, outcome) => render ({ outcome := outcome } : IngressEndFacts))
  let surfaceRenderings := surfaces.map (fun (_, surface) => render surface)
  let renderedAll := String.join
    (renderedIngressDefault ++ renderedIngressStream ++
     renderedAttemptParent ++ renderedAttemptDefault ++
     renderedPostIngress ++ renderedPostAttempt ++
     factRenderings ++ outcomeRenderings ++ surfaceRenderings)

  let presentTokens : List String :=
    ["dep-primary", "deepseek", "chatCompletions", "stream", "relay", "completed",
     "client", "gateway"]
  for token in presentTokens do
    ensure (containsSubstr renderedAll token)
      s!"affirmative detector control token {repr token} not found in rendered facts"

  let absentMarkers : List String := [
    secretPayloadMarker,
    secretResponseMarker,
    "https://synthetic.example",
    secretCredentialMarker,
    secretExceptionMarker,
    "Authorization"]
  for marker in absentMarkers do
    ensure (containsSubstr ("detector control " ++ marker ++ " detector control") marker)
      s!"detector control failed for marker {repr marker}"
    ensure (!containsSubstr renderedAll marker)
      s!"payload marker leaked into rendered facts or records: {repr marker}"

  -- 5. Handle distinctness and opacity.
  ensure (IngressHandle.none.token? == none) "IngressHandle.none token is not none"
  ensure (AttemptHandle.none.token? == none) "AttemptHandle.none token is not none"
  ensure (IngressHandle.ofToken 1 != IngressHandle.ofToken 2)
    "IngressHandle.ofToken 1 equals ofToken 2"
  ensure (IngressHandle.ofToken 1 == IngressHandle.ofToken 1)
    "IngressHandle.ofToken 1 does not equal itself"
  ensure (IngressHandle.ofToken 0 != IngressHandle.none)
    "IngressHandle.ofToken 0 equals none"
  ensure ((IngressHandle.ofToken 1).token? == some (1 : USize))
    "IngressHandle.ofToken 1 token? round-trip failed"
  ensure ((IngressHandle.ofToken 0).token? == some (0 : USize))
    "IngressHandle.ofToken 0 token? round-trip failed"
  ensure (AttemptHandle.ofToken 1 != AttemptHandle.ofToken 2)
    "AttemptHandle.ofToken 1 equals ofToken 2"
  ensure (AttemptHandle.ofToken 1 == AttemptHandle.ofToken 1)
    "AttemptHandle.ofToken 1 does not equal itself"
  ensure (AttemptHandle.ofToken 0 != AttemptHandle.none)
    "AttemptHandle.ofToken 0 equals none"
  ensure ((AttemptHandle.ofToken 1).token? == some (1 : USize))
    "AttemptHandle.ofToken 1 token? round-trip failed"
  ensure ((AttemptHandle.ofToken 0).token? == some (0 : USize))
    "AttemptHandle.ofToken 0 token? round-trip failed"
  let ingressRepr := render (IngressHandle.ofToken 1)
  let attemptRepr := render (AttemptHandle.ofToken 1)
  let ingressNoneRepr := render IngressHandle.none
  let attemptNoneRepr := render AttemptHandle.none
  ensure (!ingressRepr.isEmpty && !attemptRepr.isEmpty &&
      !ingressNoneRepr.isEmpty && !attemptNoneRepr.isEmpty)
    "handle Repr rendering is empty"

  -- External compile probes and tracked negative probes.
  let repoRoot ← IO.currentDir
  let repoRootS := (← IO.FS.realPath repoRoot).toString
  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside the repository {repoRootS}"

    let signaturePath ← writeProbe tmp "callback_signatures_probe" callbackSignatureProbe
    let signatureOut ← runLean tmp signaturePath
    ensure (signatureOut.exitCode == 0)
      s!"callback signature positive probe failed with exit {signatureOut.exitCode}\nstdout:\n{signatureOut.stdout}\nstderr:\n{signatureOut.stderr}"

    let handlePath ← writeProbe tmp "handle_positive_probe" handlePositiveProbe
    let handleOut ← runLean tmp handlePath
    ensure (handleOut.exitCode == 0)
      s!"handle positive probe failed with exit {handleOut.exitCode}\nstdout:\n{handleOut.stdout}\nstderr:\n{handleOut.stderr}"

    for (name, trackedPath, expected) in [
        ("instrumentation_ingress_as_attempt",
         "tests/core/opaque/negative/instrumentation_ingress_as_attempt.lean",
         "AttemptHandle"),
        ("instrumentation_attempt_as_ingress",
         "tests/core/opaque/negative/instrumentation_attempt_as_ingress.lean",
         "IngressHandle"),
        ("instrumentation_handle_field_access",
         "tests/core/opaque/negative/instrumentation_handle_field_access.lean",
         "tokenValue"),
        ("instrumentation_ingress_token_string",
         "tests/core/opaque/negative/instrumentation_ingress_token_string.lean",
         "USize")] do
      ensure (← System.FilePath.pathExists trackedPath)
        s!"tracked probe {trackedPath} is missing"
      let source ← IO.FS.readFile trackedPath
      let marker := expectMarker? source
      ensure (marker == some expected)
        s!"tracked probe {trackedPath} first expect marker: got {repr marker}, expected {expected}"
      let copyPath ← writeProbe tmp ("tracked_" ++ name) source
      let out ← runLean tmp copyPath
      let diag := out.stderr ++ out.stdout
      ensure (out.exitCode != 0)
        s!"tracked probe {trackedPath} compiled with exit 0\ndiagnostic:\n{diag}"
      ensure (containsSubstr diag expected)
        s!"tracked probe {trackedPath} diagnostic did not name {expected}\ndiagnostic:\n{diag}"
      ensure (!containsSubstr diag "unknown module" && !containsSubstr diag "Unknown module")
        s!"tracked probe {trackedPath} reported an unknown module\ndiagnostic:\n{diag}"
      for root in ["Unknown identifier `Llm.Request`", "Unknown identifier `Llm.DeepSeek`",
          "Unknown identifier `Llm.Deployment`", "Unknown identifier `Llm`"] do
        ensure (!containsSubstr diag root)
          s!"tracked probe {trackedPath} reported {root}\ndiagnostic:\n{diag}"
  finally
    IO.FS.removeDirAll tmp

  IO.println "C14a: PASS"
