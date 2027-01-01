import Llm

open Llm.Error
open Llm.Limits
open Llm.Usage
open Llm.Pricing
open Llm.Deployment
open Llm.Request
open Llm.Lifecycle

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def hasSubstring (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

def initialAttempt : AttemptState := { phase := .admitted, cleanedUp := false }

def observeStream (limits : StreamLimits) (stream : String) : Llm.DeepSeek.ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

/-- Every later finish must return the existing terminal state and outcome unchanged with
`accepted := false`. -/
def expectFirstWins (first : AttemptOutcome) (later : List AttemptOutcome) : IO Unit := do
  let start : AttemptState := { phase := .observing, cleanedUp := false }
  let firstResult := start.finish first
  ensure firstResult.accepted "first finish accepted"
  ensure (firstResult.outcome == first) "first finish outcome"
  ensure (firstResult.state.phase == .terminal first) "first finish phase"
  ensure (firstResult.state.outcome? == some first) "first finish outcome?"
  ensure firstResult.state.isTerminal "first finish terminal"
  let mut state := firstResult.state
  for other in later do
    let late := state.finish other
    ensure (!late.accepted) s!"late finish {repr other} not accepted"
    ensure (late.outcome == first) s!"late finish outcome {repr late.outcome} kept {repr first}"
    ensure (late.state == state) s!"late finish {repr other} left state unchanged"
    ensure (late.state.phase == .terminal first) "late finish phase unchanged"
    state := late.state
  ensure (state.outcome? == some first) "outcome? after later finishes"

/-- Deterministically classify a snapshot and map the outcome through a finish on an admitted
attempt. -/
def checkClassified (label : String) (snapshot : Llm.DeepSeek.ObserveSnapshot)
    (expected : AttemptOutcome) : IO Unit := do
  let outcome : AttemptOutcome := Llm.DeepSeek.classifyCleanEnd snapshot
  ensure (outcome == expected) s!"{label}: classified {repr outcome}, expected {repr expected}"
  let result := initialAttempt.finish outcome
  ensure result.accepted s!"{label}: finish accepted"
  ensure (result.outcome == expected) s!"{label}: finish outcome"
  ensure (result.state.outcome? == some expected) s!"{label}: state outcome?"
  ensure result.state.isTerminal s!"{label}: terminal"

def main : IO Unit := do
  -- Admitted request summary with a payload marker; the summary carries only counts.
  let payloadMarker := "SECRET_PAYLOAD_MARKER"
  let credentialMarker := "Bearer SECRET_CREDENTIAL_MARKER"
  let body :=
    ("{\"model\":\"deepseek-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"" ++
      payloadMarker ++ "\"}],\"stream\":true}").toUTF8
  let requestInput : RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body
  }
  let admitted ←
    match admit RequestLimits.default requestInput with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"admission failed: {repr error}"
  let requestSummary := summary admitted
  ensure (requestSummary.bodyBytesCount == body.size) "summary body byte count"
  ensure (requestSummary.nativeHeaderCount == 0) "summary no native headers"
  ensure (requestSummary.requestedModel == "deepseek-chat") "summary requested model"
  ensure (requestSummary.provider == ProviderId.deepSeek) "summary provider"
  ensure (requestSummary.operation == .chatCompletions) "summary operation"
  ensure (requestSummary.mode == .stream) "summary mode"

  -- Phase transitions and accessors before any terminal outcome.
  let admittedState := initialAttempt
  ensure (!admittedState.isTerminal) "admitted not terminal"
  ensure (admittedState.outcome? == none) "admitted no outcome"
  ensure (admittedState.phase == .admitted) "admitted phase"
  ensure (!admittedState.cleanedUp) "admitted not cleaned up"
  let observingState := admittedState.startObserving
  ensure (observingState.phase == .observing) "startObserving admitted -> observing"
  ensure (!observingState.cleanedUp) "startObserving keeps cleanedUp"
  ensure (observingState.startObserving == observingState) "startObserving observing idempotent"
  ensure (!observingState.isTerminal) "observing not terminal"
  ensure (observingState.outcome? == none) "observing no outcome"

  -- First wins over every competing terminal outcome.
  expectFirstWins .success
    [.providerError (some 500) (some "server_error"), .malformedStream, .truncated,
     .limitBreach (.responseBytes 4 3), .transportFailure, .deadline, .cancelled,
     .refused { code := .deploymentNotFound, param := some "deployment" }]
  expectFirstWins (.providerError (some 429) (some "rate_limit"))
    [.success, .truncated, .deadline, .cancelled]
  expectFirstWins (.limitBreach (.pendingEventBytes 11 10))
    [.success, .malformedStream, .transportFailure]
  expectFirstWins (.refused { code := .invalidBody })
    [.success, .providerError none none]
  expectFirstWins .cancelled [.success, .deadline]

  -- Finish directly on admitted before observation (cancellation or refusal).
  let admittedFinish := admittedState.finish .cancelled
  ensure admittedFinish.accepted "admitted finish accepted"
  ensure (admittedFinish.outcome == .cancelled) "admitted finish outcome"
  ensure (admittedFinish.state.phase == .terminal .cancelled) "admitted finish phase"
  ensure (admittedFinish.state.outcome? == some .cancelled) "admitted finish outcome?"
  ensure admittedFinish.state.isTerminal "admitted finish terminal"
  ensure (!admittedFinish.state.cleanedUp) "admitted finish does not clean up"
  let admittedLate := admittedFinish.state.finish .success
  ensure (!admittedLate.accepted) "admitted late finish rejected"
  ensure (admittedLate.outcome == .cancelled) "admitted late finish outcome"
  ensure (admittedLate.state == admittedFinish.state) "admitted late finish state unchanged"
  ensure (admittedFinish.state.startObserving == admittedFinish.state)
    "startObserving terminal unchanged"

  -- Finish then cleanup, and cleanup then finish, each perform cleanup exactly once.
  let observingFinish := observingState.finish .success
  ensure observingFinish.accepted "observing finish accepted"
  ensure (observingFinish.state.phase == .terminal .success) "observing finish terminal"
  ensure (observingFinish.state.cleanedUp == false) "finish leaves cleanup pending"
  let cleanupAfterFinish := observingFinish.state.cleanupOnce
  ensure cleanupAfterFinish.performed "cleanup after finish performed"
  ensure cleanupAfterFinish.state.cleanedUp "cleanup after finish sets cleanedUp"
  ensure (cleanupAfterFinish.state.phase == .terminal .success) "cleanup keeps terminal phase"
  ensure (cleanupAfterFinish.state.outcome? == some .success) "cleanup keeps outcome"
  let cleanupAfterFinishAgain := cleanupAfterFinish.state.cleanupOnce
  ensure (!cleanupAfterFinishAgain.performed) "second cleanup after finish not performed"
  ensure (cleanupAfterFinishAgain.state == cleanupAfterFinish.state)
    "second cleanup after finish state unchanged"
  ensure (cleanupAfterFinishAgain.state.outcome? == some .success)
    "cleanup after finish keeps outcome?"

  -- Cleanup on admitted before observing, then startObserving, then finish.
  let cleanupAdmitted := admittedState.cleanupOnce
  ensure cleanupAdmitted.performed "cleanup on admitted performed"
  ensure cleanupAdmitted.state.cleanedUp "cleanup on admitted sets cleanedUp"
  ensure (cleanupAdmitted.state.phase == .admitted) "cleanup on admitted keeps phase"
  let cleanupAdmittedAgain := cleanupAdmitted.state.cleanupOnce
  ensure (!cleanupAdmittedAgain.performed) "second cleanup on admitted not performed"
  ensure (cleanupAdmittedAgain.state == cleanupAdmitted.state)
    "second cleanup on admitted unchanged"
  let observingAfterCleanup := cleanupAdmitted.state.startObserving
  ensure (observingAfterCleanup.phase == .observing) "startObserving after cleanup"
  ensure observingAfterCleanup.cleanedUp "startObserving preserves cleanedUp"
  let finishAfterCleanup := observingAfterCleanup.finish .success
  ensure finishAfterCleanup.accepted "finish after cleanup accepted"
  ensure (finishAfterCleanup.outcome == .success) "finish after cleanup outcome"
  ensure finishAfterCleanup.state.cleanedUp "finish after cleanup preserves cleanedUp"
  ensure (finishAfterCleanup.state.phase == .terminal .success)
    "finish after cleanup terminal"
  let lateAfterCleanup := finishAfterCleanup.state.finish .truncated
  ensure (!lateAfterCleanup.accepted) "finish after cleanup first wins"
  ensure (lateAfterCleanup.outcome == .success) "finish after cleanup keeps first outcome"
  let cleanupAfterBoth := finishAfterCleanup.state.cleanupOnce
  ensure (!cleanupAfterBoth.performed) "cleanup after cleanup and finish not performed"
  ensure (cleanupAfterBoth.state == finishAfterCleanup.state)
    "cleanup after cleanup and finish unchanged"

  -- Cleanup on observing without finish, twice, and with cleanup after observing.
  let cleanupObserving := observingState.cleanupOnce
  ensure cleanupObserving.performed "cleanup on observing performed"
  ensure (cleanupObserving.state.phase == .observing) "cleanup on observing keeps phase"
  ensure cleanupObserving.state.cleanedUp "cleanup on observing sets cleanedUp"
  let cleanupObservingAgain := cleanupObserving.state.cleanupOnce
  ensure (!cleanupObservingAgain.performed) "second cleanup on observing not performed"
  ensure (cleanupObservingAgain.state == cleanupObserving.state)
    "second cleanup on observing unchanged"
  let observingLateFinish := (cleanupObserving.state.finish .deadline).state.finish .success
  ensure (!observingLateFinish.accepted) "late finish after cleanup rejected"
  ensure (observingLateFinish.outcome == .deadline) "late finish keeps deadline"

  -- Cleanup works without any finish and finish after cleanup still wins once.
  let noFinishCleanup := initialAttempt.cleanupOnce
  ensure noFinishCleanup.performed "cleanup without finish performed"
  ensure noFinishCleanup.state.cleanedUp "cleanup without finish sets cleanedUp"
  ensure (noFinishCleanup.state.phase == .admitted) "cleanup without finish keeps phase"
  ensure (noFinishCleanup.state.outcome? == none) "cleanup without finish no outcome"
  let noFinishCleanupAgain := noFinishCleanup.state.cleanupOnce
  ensure (!noFinishCleanupAgain.performed) "cleanup without finish only once"
  ensure (noFinishCleanupAgain.state == noFinishCleanup.state)
    "cleanup without finish idempotent"
  let finishAfterNoObserve := noFinishCleanup.state.finish .transportFailure
  ensure finishAfterNoObserve.accepted "finish after cleanup without observe accepted"
  ensure (finishAfterNoObserve.state.phase == .terminal .transportFailure)
    "finish after cleanup without observe terminal"

  -- classifyCleanEnd outputs map into AttemptOutcome and settle attempts.
  let cleanStream :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
    "data: [DONE]\n\n"
  let cleanSnapshot := observeStream StreamLimits.default cleanStream
  checkClassified "clean" cleanSnapshot .success
  let truncatedSnapshot := observeStream StreamLimits.default
    "data: {\"model\":\"deepseek-chat\"}\n\n"
  ensure (!truncatedSnapshot.done) "truncated fixture not done"
  checkClassified "truncated" truncatedSnapshot .truncated
  let malformedSnapshot := observeStream StreamLimits.default
    "data: not json\n\ndata: [DONE]\n\n"
  ensure (malformedSnapshot.invalidEventCount == 1) "malformed fixture counts invalid event"
  checkClassified "malformed" malformedSnapshot .malformedStream
  let errorBodyMarker := "SECRET_PROVIDER_BODY"
  let errorSnapshot := observeStream StreamLimits.default
    ("data: {\"error\":{\"code\":\"overloaded\",\"message\":\"" ++ errorBodyMarker ++
      "\"}}\n\ndata: [DONE]\n\n")
  checkClassified "provider error" errorSnapshot (.providerError none (some "overloaded"))
  let observationLimits : StreamLimits := {
    maxResponseBytes := some 3
    maxPendingEventBytes := 100
  }
  let observationSnapshot := observeStream observationLimits "data: ok\n\n"
  ensure (observationSnapshot.breach == none) "observation fixture breach is not none"
  ensure observationSnapshot.observationTruncated "observation fixture truncation is false"
  ensure (observationSnapshot.observedBytes == 3) "observation fixture observed bytes"
  checkClassified "observation bound" observationSnapshot .truncated
  let pendingBreachLimits : StreamLimits := {
    maxPendingEventBytes := 4
  }
  let pendingBreachSnapshot := observeStream pendingBreachLimits "data: ok\n\n"
  ensure (pendingBreachSnapshot.breach == some (.pendingEventBytes 5 4))
    "pending breach fixture breach"
  ensure (!pendingBreachSnapshot.observationTruncated)
    "pending breach fixture truncation is true"
  checkClassified "pending breach" pendingBreachSnapshot
    (.limitBreach (.pendingEventBytes 5 4))

  -- Observation.ofAttempt carries every retained fact and no payload/credential.
  let usd ←
    match Currency.ofString "USD" with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"currency: {repr error}"
  let depId ←
    match DeploymentId.ofString "dep-primary" with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"deployment id: {repr error}"
  let table : RateTable := {
    version := "v1"
    currency := usd
    unit := .perToken
    rounding := .floor
    input := some 1
    output := some 2
    cacheRead := some 1
    cacheWrite := none
    reasoning := none
  }
  let estimate := estimate table cleanSnapshot.usage
  match estimate with
  | .known amountMinor _ _ _ _ _ =>
      ensure (amountMinor == 20) s!"estimate amount {amountMinor}, expected 20"
  | .unknown reason =>
      throw <| IO.userError s!"expected known estimate, got {repr reason}"
  let cleanOutcome := Llm.DeepSeek.classifyCleanEnd cleanSnapshot
  ensure (cleanOutcome == .success) "clean observation outcome"
  let observation := Observation.ofAttempt requestSummary (some depId) .relay
    cleanOutcome cleanSnapshot (some estimate)
  ensure (observation.provider == ProviderId.deepSeek) "observation provider"
  ensure (observation.operation == .chatCompletions) "observation operation"
  ensure (observation.requestedModel == "deepseek-chat") "observation requested model"
  ensure (observation.deploymentId == some "dep-primary") "observation deployment id"
  ensure (observation.observedModel == some "deepseek-chat") "observation observed model"
  ensure (observation.usageRole == .relay) "observation usage role"
  ensure (observation.outcome == .success) "observation outcome"
  ensure (observation.usage == cleanSnapshot.usage) "observation usage retained"
  ensure (observation.usage.availability == .complete) "observation usage complete"
  ensure (observation.usage.input == .known 10) "observation usage input"
  ensure (observation.usage.output == .known 5) "observation usage output"
  ensure (observation.usage.totalReported == .known 15) "observation usage total"
  ensure (observation.usage.cacheRead == .known 4) "observation usage cache read"
  ensure (observation.usage.reasoning == .known 2) "observation usage reasoning"
  ensure (observation.cost == some estimate) "observation cost"
  ensure (observation.sseEvents == cleanSnapshot.eventCount) "observation event count"
  ensure (observation.sseEvents == 3) s!"observation sse events {observation.sseEvents}"
  ensure observation.trailingUsage "observation trailing usage"
  ensure (observation.responseBytes == cleanSnapshot.observedBytes)
    "observation response bytes"
  ensure (observation.responseBytes == cleanStream.toUTF8.size)
    "observation response bytes match stream size"
  ensure (observation.observationTruncated == cleanSnapshot.observationTruncated)
    "observation truncation flag differs from snapshot"
  ensure (!observation.observationTruncated) "clean observation truncation is true"
  let renderedObservation := s!"{repr observation}"
  ensure (!hasSubstring renderedObservation payloadMarker)
    "observation repr does not carry request payload marker"
  ensure (!hasSubstring renderedObservation credentialMarker)
    "observation repr does not carry credential marker"
  ensure (!hasSubstring renderedObservation "Authorization")
    "observation repr does not carry authorization header"
  ensure (!hasSubstring renderedObservation "SECRET")
    "observation repr carries no secret marker"

  -- Optional deployment and cost: absent deployment id and cost stay absent; role still explicit.
  let observationMinimal := Observation.ofAttempt requestSummary none .owner
    (Llm.DeepSeek.classifyCleanEnd errorSnapshot) errorSnapshot none
  ensure (observationMinimal.deploymentId == none) "minimal observation no deployment id"
  ensure (observationMinimal.cost == none) "minimal observation no cost"
  ensure (observationMinimal.usageRole == .owner) "minimal observation usage role"
  ensure (observationMinimal.outcome == .providerError none (some "overloaded"))
    "minimal observation provider error outcome"
  ensure (observationMinimal.observedModel == none) "minimal observation no model"
  ensure (!observationMinimal.trailingUsage) "minimal observation not trailing usage"
  let renderedMinimal := s!"{repr observationMinimal}"
  ensure (!hasSubstring renderedMinimal errorBodyMarker)
    "minimal observation repr does not carry provider body"
  ensure (!hasSubstring renderedMinimal payloadMarker)
    "minimal observation repr does not carry request payload"

  let truncatedObservation := Observation.ofAttempt requestSummary (some depId) .relay
    (Llm.DeepSeek.classifyCleanEnd observationSnapshot) observationSnapshot none
  ensure truncatedObservation.observationTruncated
    "truncated observation truncation flag is false"
  ensure (truncatedObservation.outcome == .truncated)
    s!"truncated observation outcome {repr truncatedObservation.outcome}"
  ensure (truncatedObservation.responseBytes == observationSnapshot.observedBytes)
    "truncated observation response bytes differ from snapshot observed bytes"

  -- A refused outcome keeps its safe error and maps into an observation.
  let refusal : AttemptOutcome :=
    .refused { code := .routingOverrideForbidden, param := some "base_url" }
  let refusalResult := observingState.finish refusal
  ensure refusalResult.accepted "refusal accepted"
  ensure (refusalResult.outcome == refusal) "refusal outcome"
  let refusalObservation := Observation.ofAttempt requestSummary (some depId) .owner
    refusalResult.outcome cleanSnapshot none
  ensure (refusalObservation.outcome == refusal) "refusal observation outcome"
  ensure (refusalObservation.cost == none) "refusal observation no cost"

  IO.println "lifecycle_check: PASS"
