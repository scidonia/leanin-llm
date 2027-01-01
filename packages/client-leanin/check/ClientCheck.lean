/-
  Behavior check for the direct LeanIn DeepSeek client (`client-check`).

  A LeanIn program with no HTTP server drives the public `LlmClientLeanin.Client` and
  `ExchangeHandle` boundary against a scripted loopback TLS stub. It constructs a synthetic
  deployment registry (origin `https://127.0.0.1:<port>`, requested model `deepseek-chat`,
  optional `apiVersion`, usage role `.owner`) and a synthetic credential store that counts
  lookups and returns `sk-synthetic-client-test`. Structured observations are printed as
  `name=value` lines; the process exits nonzero on any failed assertion.

  Usage: `client-check <scenario> <port> <caFile> <fixturesDir> <syncDir>`
-/
import LlmClientLeanin
import Llm
import Llm.Deployment
import Llm.DeepSeek
import Llm.DeepSeek.Plan
import Llm.Lifecycle
import Http.Client.Config
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import Std.Sync.Mutex

namespace ClientCheck

open LlmClientLeanin

abbrev CheckExecutor := LeanIn.Runtime.Executor 256

def emit (name value : String) : LeanIn.Task.Async Unit :=
  LeanIn.Task.Async.ofIO (IO.println s!"{name}={value}")

def noteFailure (failures : IO.Ref (Array String)) (label : String) : LeanIn.Task.Async Unit :=
  LeanIn.Task.Async.ofIO (failures.modify (fun current => current.push label))

def expect (failures : IO.Ref (Array String)) (label : String) (condition : Bool) :
    LeanIn.Task.Async Unit :=
  if condition then pure () else noteFailure failures label

def countText : Llm.Usage.Count → String
  | .missing => "missing"
  | .known value => toString value

def availabilityText : Llm.Usage.UsageAvailability → String
  | .unknown => "unknown"
  | .«partial» => "partial"
  | .complete => "complete"

def outcomeText : Llm.Lifecycle.AttemptOutcome → String
  | .success => "success"
  | .providerError (some status) none => s!"providerError:{status}"
  | .providerError (some status) (some code) => s!"providerError:{status}:{code}"
  | .providerError none (some code) => s!"providerError:none:{code}"
  | .providerError none none => "providerError:none"
  | .malformedStream => "malformedStream"
  | .truncated => "truncated"
  | .limitBreach _ => "limitBreach"
  | .transportFailure => "transportFailure"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .refused _ => "refused"

def exchangeErrorText : ExchangeError → String
  | .refused _ => "refused"
  | .credential _ => "credential"
  | .cancelled => "cancelled"
  | .deadline => "deadline"
  | .tlsFailure => "tlsFailure"
  | .transportFailure => "transportFailure"
  | .protocolFailure => "protocolFailure"
  | .bodyTooLarge _ => "bodyTooLarge"
  | .closed => "closed"
  | .wrongLane => "wrongLane"

def detailedExchangeErrorText : ExchangeError → String
  | .refused error => s!"refused:{error.code.wireName}"
  | .credential .missing => "credential:missing"
  | .credential .refused => "credential:refused"
  | .bodyTooLarge bytes => s!"bodyTooLarge:{bytes}"
  | error => exchangeErrorText error

def renderErrorText (error : ExchangeError) : String :=
  match error with
  | .refused inner =>
      reprStr error ++ "\n" ++ (Llm.Error.ErrorResponse.ofError inner).render
  | _ => reprStr error

def headResultText : Except ExchangeError ResponseHead → String
  | .ok head => s!"ok:{head.status}"
  | .error error => "error:" ++ exchangeErrorText error

def nextResultText : Except ExchangeError (Option ByteArray) → String
  | .ok none => "none"
  | .ok (some bytes) => s!"bytes:{bytes.size}"
  | .error error => "error:" ++ exchangeErrorText error

def detailedNextResultText : Except ExchangeError (Option ByteArray) → String
  | .ok none => "none"
  | .ok (some bytes) => s!"bytes:{bytes.size}"
  | .error error => "error:" ++ detailedExchangeErrorText error

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def headersText (headers : List (String × String)) : String :=
  String.intercalate ", " (headers.map fun (name, value) => s!"{name}: {value}")

def headerValue? (headers : List (String × String)) (wanted : String) : Option String :=
  match headers.find? (fun (name, _) => name.toLower == wanted.toLower) with
  | some (_, value) => some value
  | none => none

def prefixMatch (full chunk : ByteArray) : Bool :=
  decide (chunk.size > 0) && decide (chunk.size <= full.size) &&
    chunk.toList == full.toList.take chunk.size

def distinctObservations (first second : Llm.Lifecycle.Observation) : Nat :=
  if first == second then 1 else 2

def observationModel (observation : Llm.Lifecycle.Observation) : String :=
  match observation.observedModel with
  | some model => model
  | none => "none"

def requestInput (body : ByteArray) : Llm.Request.RequestInput :=
  {
    provider := Llm.Deployment.ProviderId.deepSeek
    operation := .chatCompletions
    body := body
    nativeHeaders := []
  }

def makeStore (scenario : String) (lookups : IO.Ref Nat) :
    Llm.Deployment.CredentialRef → IO (Except CredentialError Llm.DeepSeek.Credential) :=
  fun _ => do
    let current ← lookups.get
    let attempt := current + 1
    lookups.set attempt
    if scenario == "credential-refusal" then
      if attempt == 1 then pure (.error .missing) else pure (.error .refused)
    else
      match Llm.DeepSeek.Credential.ofSecret "sk-synthetic-client-test" with
      | .ok credential => pure (.ok credential)
      | .error _ => pure (.error .refused)

structure CheckInput where
  scenario : String
  port : Nat
  caFile : String
  fixtures : String
  syncDir : String
  finiteRequest : ByteArray
  streamRequest : ByteArray
  finiteResponse : ByteArray
  streamResponse : ByteArray
  errorResponse : ByteArray
  finiteNoUsageResponse : ByteArray
  finiteToolCallResponse : ByteArray
  finiteErrorObjectResponse : ByteArray
  finiteEmptyObjectResponse : ByteArray
  finiteInvalidResponse : ByteArray
  lookups : IO.Ref Nat

def baseMarkerEntries (port : Nat) (input : CheckInput) :
    List (String × String × String) :=
  let requestText := (String.fromUTF8? input.finiteRequest).getD ""
  let responseText := (String.fromUTF8? input.finiteResponse).getD ""
  let url := s!"https://127.0.0.1:{port}"
  [
    ("url", url, url),
    ("secret", "sk-synthetic-client-test", "Authorization: Bearer sk-synthetic-client-test"),
    ("request_body", "Synthetic finite client request.", requestText),
    ("response_payload", "chatcmpl-syn-finite-1", responseText),
    ("provider_prose", "Synthetic finite answer.", responseText)
  ]

def makeRegistry (port : Nat) : Except Llm.Error.Error Llm.Deployment.DeploymentRegistry := do
  let id ← Llm.Deployment.DeploymentId.ofString "deepseek-synthetic"
  let origin ← Llm.Deployment.Origin.ofString s!"https://127.0.0.1:{port}"
  let credentialRef ← Llm.Deployment.CredentialRef.ofString "synthetic-client"
  let deployment : Llm.Deployment.Deployment := {
    id := id
    provider := Llm.Deployment.ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := some "v-syn-2026-01"
    credentialRef := credentialRef
    usageRole := .owner }
  Llm.Deployment.DeploymentRegistry.ofList [deployment]

namespace Scenario

partial def waitForReport (clock : LeanIn.Runtime.Clock) (syncDir : String)
    (needle : String) (remaining : Nat) : LeanIn.Task.Async Bool := do
  let text? ← LeanIn.Task.Async.ofIO
    (try pure (some (← IO.FS.readFile (syncDir ++ "/stub.out")))
     catch _ => pure none)
  let found :=
    match text? with
    | some text => decide ((text.splitOn needle).length > 1)
    | none => false
  match found with
  | true => pure true
  | false =>
      if remaining == 0 then
        pure false
      else do
        let _ ← clock.sleep (Std.Time.Millisecond.Offset.ofNat 5)
        waitForReport clock syncDir needle (remaining - 1)

private partial def drain (handle : ExchangeHandle) (acc : ByteArray) :
    LeanIn.Task.Async (Except ExchangeError ByteArray) := do
  match ← ExchangeHandle.next handle with
  | .error error => pure (.error error)
  | .ok none => pure (.ok acc)
  | .ok (some bytes) => drain handle (acc ++ bytes)

/-- Open one exchange, await the head, drain the native body bytes, call `result` twice and read
the cleanup count. -/
private def inspect (client : Client 256) (input : Llm.Request.RequestInput) :
    LeanIn.Task.Async
      (Except ExchangeError
        (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
          Llm.Lifecycle.Observation × Nat)) := do
  match ← Client.openExchange client input with
  | .error error => pure (.error error)
  | .ok handle =>
      match ← ExchangeHandle.head handle with
      | .error error => pure (.error error)
      | .ok head =>
          match ← drain handle ByteArray.empty with
          | .error error => pure (.error error)
          | .ok body =>
              let first ← ExchangeHandle.result handle
              let second ← ExchangeHandle.result handle
              let cleanup ← ExchangeHandle.cleanupCount handle
              pure (.ok (head, body, first, second, cleanup))

def quiet (failures : IO.Ref (Array String)) (label : String) (condition : Bool) :
    LeanIn.Task.Async Unit :=
  expect failures label condition

def emitMarkerChecks (failures : IO.Ref (Array String)) (rendered : String)
    (entries : List (String × String × String)) : LeanIn.Task.Async Unit := do
  let checks := entries.map fun (label, marker, control) =>
    (label, !containsSubstr rendered marker, containsSubstr control marker)
  for (label, absent, controlFound) in checks do
    emit s!"error_text_{label}_absent" (toString absent)
    emit s!"control_{label}_detector" (toString controlFound)
    quiet failures s!"error_text_{label}_absent" absent
    quiet failures s!"control_{label}_detector" controlFound
  emit "prose_markers_absent" (toString (checks.all fun (_, absent, _) => absent))
  emit "prose_marker_controls" (toString (checks.all fun (_, _, controlFound) => controlFound))
  quiet failures "prose_markers_absent"
    (checks.all fun (_, absent, _) => absent)
  quiet failures "prose_marker_controls"
    (checks.all fun (_, _, controlFound) => controlFound)

def runFiniteScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← inspect client (requestInput input.finiteRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"finite exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.finiteResponse))
      emit "observation_outcome" (outcomeText first.outcome)
      emit "usage_availability" (availabilityText first.usage.availability)
      emit "usage_input" (countText first.usage.input)
      emit "usage_output" (countText first.usage.output)
      emit "usage_total" (countText first.usage.totalReported)
      emit "usage_cache_read" (countText first.usage.cacheRead)
      emit "usage_reasoning" (countText first.usage.reasoning)
      emit "observed_model" (observationModel first)
      emit "sse_events" (toString first.sseEvents)
      emit "trailing_usage" (toString first.trailingUsage)
      emit "response_bytes" (toString first.responseBytes)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "head_status=200" (head.status == 200)
      quiet failures "body_match" (body == input.finiteResponse)
      quiet failures "observation_outcome=success" (first.outcome == .success)
      quiet failures "usage_availability=complete" (first.usage.availability == .complete)
      quiet failures "usage_input=10" (first.usage.input == .known 10)
      quiet failures "usage_output=5" (first.usage.output == .known 5)
      quiet failures "usage_total=15" (first.usage.totalReported == .known 15)
      quiet failures "usage_cache_read=4" (first.usage.cacheRead == .known 4)
      quiet failures "usage_reasoning=2" (first.usage.reasoning == .known 2)
      quiet failures "observed_model=deepseek-chat" (first.observedModel == some "deepseek-chat")
      quiet failures "sse_events=0" (first.sseEvents == 0)
      quiet failures "trailing_usage=false" (!first.trailingUsage)
      quiet failures "response_bytes matches fixture" (first.responseBytes == input.finiteResponse.size)
      quiet failures "terminal_observations=1" (distinctObservations first second == 1)
      quiet failures "cleanup_count=1" (cleanup == 1)
      quiet failures "credential_lookup_count=1" ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)

def finiteClassificationBody (input : CheckInput) : ByteArray :=
  match input.scenario with
  | "finite-no-usage" => input.finiteNoUsageResponse
  | "finite-tool-call-no-text" => input.finiteToolCallResponse
  | "finite-error-object" => input.finiteErrorObjectResponse
  | "finite-malformed-empty" => input.finiteEmptyObjectResponse
  | "finite-malformed-invalid" => input.finiteInvalidResponse
  | "finite-non-200-error" => input.finiteErrorObjectResponse
  | _ => input.finiteResponse

def finiteClassificationExpectedOutcome (scenario : String) : String :=
  match scenario with
  | "finite-no-usage" => "success"
  | "finite-tool-call-no-text" => "success"
  | "finite-error-object" => "providerError:none:synthetic_finite_error"
  | "finite-malformed-empty" => "malformedStream"
  | "finite-malformed-invalid" => "malformedStream"
  | "finite-non-200-error" => "providerError:503"
  | _ => "success"

def finiteClassificationExpectedStatus (scenario : String) : Nat :=
  if scenario == "finite-non-200-error" then 503 else 200

def finiteClassificationExpectedModel (scenario : String) : Option String :=
  match scenario with
  | "finite-no-usage" | "finite-tool-call-no-text" => some "deepseek-chat"
  | _ => none

def finiteClassificationMarker? (scenario : String) : Option (String × String) :=
  match scenario with
  | "finite-no-usage" =>
      some ("response_marker", "Synthetic finite no-usage answer.")
  | "finite-tool-call-no-text" =>
      some ("response_marker", "call_synthetic_finite_1")
  | "finite-error-object" | "finite-non-200-error" =>
      some ("provider_message", "Synthetic finite provider error prose.")
  | _ => none

def runFiniteClassificationScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let expectedBody := finiteClassificationBody input
  let expectedOutcome := finiteClassificationExpectedOutcome input.scenario
  let expectedStatus := finiteClassificationExpectedStatus input.scenario
  let expectedModel := finiteClassificationExpectedModel input.scenario
  match ← inspect client (requestInput input.finiteRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"{input.scenario} exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == expectedBody))
      emit "observation_outcome" (outcomeText first.outcome)
      emit "usage_availability" (availabilityText first.usage.availability)
      emit "usage_input" (countText first.usage.input)
      emit "usage_output" (countText first.usage.output)
      emit "usage_total" (countText first.usage.totalReported)
      emit "usage_cache_read" (countText first.usage.cacheRead)
      emit "usage_reasoning" (countText first.usage.reasoning)
      emit "observed_model" (observationModel first)
      emit "sse_events" (toString first.sseEvents)
      emit "trailing_usage" (toString first.trailingUsage)
      emit "response_bytes" (toString first.responseBytes)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures s!"{input.scenario} head_status={expectedStatus}"
        (head.status == expectedStatus)
      quiet failures s!"{input.scenario} body_match" (body == expectedBody)
      quiet failures s!"{input.scenario} observation_outcome={expectedOutcome}"
        (outcomeText first.outcome == expectedOutcome)
      quiet failures s!"{input.scenario} usage_availability=unknown"
        (first.usage.availability == .unknown)
      quiet failures s!"{input.scenario} usage input missing"
        (first.usage.input == .missing)
      quiet failures s!"{input.scenario} usage output missing"
        (first.usage.output == .missing)
      quiet failures s!"{input.scenario} usage total missing"
        (first.usage.totalReported == .missing)
      quiet failures s!"{input.scenario} usage cacheRead missing"
        (first.usage.cacheRead == .missing)
      quiet failures s!"{input.scenario} usage reasoning missing"
        (first.usage.reasoning == .missing)
      quiet failures s!"{input.scenario} observed_model"
        (first.observedModel == expectedModel)
      quiet failures s!"{input.scenario} sse_events=0" (first.sseEvents == 0)
      quiet failures s!"{input.scenario} trailing_usage=false" (!first.trailingUsage)
      quiet failures s!"{input.scenario} response_bytes=body.size"
        (first.responseBytes == expectedBody.size)
      quiet failures s!"{input.scenario} terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures s!"{input.scenario} cleanup_count=1" (cleanup == 1)
      quiet failures s!"{input.scenario} credential_lookup_count=1"
        ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)
      match finiteClassificationMarker? input.scenario with
      | some (label, marker) =>
          let raw := (String.fromUTF8? expectedBody).getD ""
          let rendered :=
            outcomeText first.outcome ++ "\n" ++ reprStr first ++ "\n" ++ reprStr second
          emitMarkerChecks failures rendered [(label, marker, raw)]
      | none => pure ()

def runStreamPairScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.runFinite client (requestInput input.finiteRequest) with
  | .error error =>
      emit "first_finite_outcome" "error"
      noteFailure failures s!"first finite exchange error: {reprStr error}"
  | .ok result =>
      emit "first_finite_outcome" (outcomeText result.observation.outcome)
      emit "first_finite_body_match" (toString (result.body == input.finiteResponse))
      quiet failures "first_finite_outcome=success" (result.observation.outcome == .success)
      quiet failures "first_finite_body_match" (result.body == input.finiteResponse)
  match ← inspect client (requestInput input.streamRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"stream exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.streamResponse))
      emit "observation_outcome" (outcomeText first.outcome)
      emit "usage_availability" (availabilityText first.usage.availability)
      emit "usage_input" (countText first.usage.input)
      emit "usage_output" (countText first.usage.output)
      emit "usage_total" (countText first.usage.totalReported)
      emit "usage_cache_read" (countText first.usage.cacheRead)
      emit "usage_reasoning" (countText first.usage.reasoning)
      emit "observed_model" (observationModel first)
      emit "sse_events" (toString first.sseEvents)
      emit "trailing_usage" (toString first.trailingUsage)
      emit "response_bytes" (toString first.responseBytes)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "head_status=200" (head.status == 200)
      quiet failures "body_match" (body == input.streamResponse)
      quiet failures "observation_outcome=success" (first.outcome == .success)
      quiet failures "usage_availability=complete" (first.usage.availability == .complete)
      quiet failures "usage_input=11" (first.usage.input == .known 11)
      quiet failures "usage_output=7" (first.usage.output == .known 7)
      quiet failures "usage_total=18" (first.usage.totalReported == .known 18)
      quiet failures "usage_cache_read=3" (first.usage.cacheRead == .known 3)
      quiet failures "usage_reasoning=2" (first.usage.reasoning == .known 2)
      quiet failures "observed_model=deepseek-chat" (first.observedModel == some "deepseek-chat")
      quiet failures "sse_events=3" (first.sseEvents == 3)
      quiet failures "trailing_usage=true" first.trailingUsage
      quiet failures "response_bytes matches fixture" (first.responseBytes == input.streamResponse.size)
      quiet failures "terminal_observations=1" (distinctObservations first second == 1)
      quiet failures "cleanup_count=1" (cleanup == 1)
      quiet failures "credential_lookup_count=2" ((← LeanIn.Task.Async.ofIO input.lookups.get) == 2)

def runTrustedOrApiVersionScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  if input.scenario == "api-version" then
    emit "deployment_api_version" "v-syn-2026-01"
  match ← inspect client (requestInput input.finiteRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"{input.scenario} exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.finiteResponse))
      emit "observation_outcome" (outcomeText first.outcome)
      emit "usage_availability" (availabilityText first.usage.availability)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "head_status=200" (head.status == 200)
      quiet failures "body_match" (body == input.finiteResponse)
      quiet failures "observation_outcome=success" (first.outcome == .success)
      quiet failures "cleanup_count=1" (cleanup == 1)
      quiet failures "credential_lookup_count=1" ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)

def runTlsRefusalScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.finiteRequest) with
  | .error error =>
      emit "head_result" ("openError:" ++ exchangeErrorText error)
      noteFailure failures s!"tls exchange open error: {reprStr error}"
  | .ok handle =>
      let headResult ← ExchangeHandle.head handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      emit "head_result" (headResultText headResult)
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      emit "success_observations"
        (toString ((if first.outcome == .success then 1 else 0) +
          (if second.outcome == .success then 1 else 0)))
      quiet failures "head error is tlsFailure"
        (match headResult with | .error .tlsFailure => true | _ => false)
      quiet failures "observation_outcome=transportFailure"
        (first.outcome == .transportFailure)
      quiet failures "no success observation"
        (first.outcome != .success && second.outcome != .success)
      quiet failures "terminal_observations=1" (distinctObservations first second == 1)
      quiet failures "cleanup_count=1" (cleanup == 1)
      quiet failures "credential_lookup_count=1"
        ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)

def runCancelOpeningScenario (client : Client 256) (input : CheckInput)
    (clock : LeanIn.Runtime.Clock) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.finiteRequest) with
  | .error error =>
      noteFailure failures s!"cancel-opening open error: {reprStr error}"
  | .ok handle =>
      let sawRequest ← waitForReport clock input.syncDir "request_count=1" 400
      emit "observed_request" (toString sawRequest)
      quiet failures "stub observed opening request" sawRequest
      let _ ← ExchangeHandle.cancel handle
      let _ ← ExchangeHandle.cancel handle
      let headResult ← ExchangeHandle.head handle
      let nextResult ← ExchangeHandle.next handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      let cleanupAgain ← ExchangeHandle.cleanupCount handle
      emit "cancel_calls" "2"
      emit "head_result" (headResultText headResult)
      emit "next_result" (nextResultText nextResult)
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "cleanup_count_repeat" (toString cleanupAgain)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "cancel-opening head error cancelled"
        (match headResult with | .error .cancelled => true | _ => false)
      quiet failures "cancel-opening next error cancelled"
        (match nextResult with | .error .cancelled => true | _ => false)
      quiet failures "cancel-opening observation cancelled" (first.outcome == .cancelled)
      quiet failures "cancel-opening terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "cancel-opening cleanup_count=1" (cleanup == 1)
      quiet failures "cancel-opening cleanup_count_repeat=1" (cleanupAgain == 1)
      quiet failures "cancel-opening credential_lookup_count=1"
        ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)

def runCancelPendingHeadScenario (client : Client 256) (input : CheckInput)
    (clock : LeanIn.Runtime.Clock) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.streamRequest) with
  | .error error =>
      noteFailure failures s!"cancel-pending-head open error: {reprStr error}"
  | .ok handle =>
      let sawHead ← waitForReport clock input.syncDir "head_sent=true" 400
      emit "observed_head_sent" (toString sawHead)
      quiet failures "stub observed head sent" sawHead
      let _ ← ExchangeHandle.cancel handle
      let _ ← ExchangeHandle.cancel handle
      let headResult ← ExchangeHandle.head handle
      let nextResult ← ExchangeHandle.next handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      emit "cancel_calls" "2"
      emit "head_result" (headResultText headResult)
      emit "next_result" (nextResultText nextResult)
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "cancel-pending-head head error cancelled"
        (match headResult with | .error .cancelled => true | _ => false)
      quiet failures "cancel-pending-head next error cancelled"
        (match nextResult with | .error .cancelled => true | _ => false)
      quiet failures "cancel-pending-head observation cancelled" (first.outcome == .cancelled)
      quiet failures "cancel-pending-head terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "cancel-pending-head cleanup_count=1" (cleanup == 1)
      quiet failures "cancel-pending-head credential_lookup_count=1"
        ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)

def runEarlyScopeExitScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let handleRef ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option ExchangeHandle))
  let headRef ← LeanIn.Task.Async.ofIO (IO.mkRef ("" : String))
  let nextRef ← LeanIn.Task.Async.ofIO (IO.mkRef ("" : String))
  let chunkRef ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option ByteArray))
  let callbackResult ← Client.withExchange client (requestInput input.streamRequest) {}
      fun handle => do
    LeanIn.Task.Async.ofIO (handleRef.set (some handle))
    match ← ExchangeHandle.head handle with
    | .error error =>
        LeanIn.Task.Async.ofIO (headRef.set ("error:" ++ exchangeErrorText error))
        pure (.ok "early-return")
    | .ok head =>
        LeanIn.Task.Async.ofIO (headRef.set s!"ok:{head.status}")
        match ← ExchangeHandle.next handle with
        | .error error =>
            LeanIn.Task.Async.ofIO (nextRef.set ("error:" ++ exchangeErrorText error))
            pure (.ok "early-return")
        | .ok none =>
            LeanIn.Task.Async.ofIO (nextRef.set "none")
            pure (.ok "early-return")
        | .ok (some bytes) =>
            LeanIn.Task.Async.ofIO do
              nextRef.set s!"bytes:{bytes.size}"
              chunkRef.set (some bytes)
            pure (.ok "early-return")
  match callbackResult with
  | .error error =>
      emit "callback_result" ("error:" ++ exchangeErrorText error)
      noteFailure failures s!"early-scope-exit callback error: {reprStr error}"
  | .ok value =>
      emit "callback_result" value
      quiet failures "early-scope-exit callback result" (value == "early-return")
  emit "head_result" (← LeanIn.Task.Async.ofIO headRef.get)
  emit "next_result" (← LeanIn.Task.Async.ofIO nextRef.get)
  quiet failures "early-scope-exit head ok:200"
    ((← LeanIn.Task.Async.ofIO headRef.get) == "ok:200")
  let chunk? ← LeanIn.Task.Async.ofIO chunkRef.get
  let nonEmpty :=
    match chunk? with
    | some bytes => decide (bytes.size > 0)
    | none => false
  let prefixOk :=
    match chunk? with
    | some bytes => prefixMatch input.streamResponse bytes
    | none => false
  emit "first_chunk_nonempty" (toString nonEmpty)
  emit "first_chunk_prefix" (toString prefixOk)
  quiet failures "early-scope-exit first chunk nonempty" nonEmpty
  quiet failures "early-scope-exit first chunk prefix" prefixOk
  match ← LeanIn.Task.Async.ofIO handleRef.get with
  | none => noteFailure failures "early-scope-exit handle captured"
  | some handle =>
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "early-scope-exit observation cancelled" (first.outcome == .cancelled)
      quiet failures "early-scope-exit terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "early-scope-exit cleanup_count=1" (cleanup == 1)
      quiet failures "early-scope-exit credential_lookup_count=1"
        ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)

def runDeadlineRaceScenario (client : Client 256) (input : CheckInput)
    (clock : LeanIn.Runtime.Clock) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.finiteRequest)
      { deadlineMs := some 150 } with
  | .error error =>
      noteFailure failures s!"deadline exchange open error: {reprStr error}"
  | .ok handle =>
      let headResult ← ExchangeHandle.head handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      let signalled :=
        match headResult with
        | .error .deadline => true
        | _ => first.outcome == .deadline
      emit "deadline_head_result" (headResultText headResult)
      emit "deadline_observation_outcome" (outcomeText first.outcome)
      emit "deadline_terminal_observations" (toString (distinctObservations first second))
      emit "deadline_result_calls" "2"
      emit "deadline_cleanup_count" (toString cleanup)
      emit "deadline_signalled" (toString signalled)
      quiet failures "deadline head error deadline"
        (match headResult with | .error .deadline => true | _ => false)
      quiet failures "deadline observation outcome deadline" (first.outcome == .deadline)
      quiet failures "deadline terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "deadline cleanup_count=1" (cleanup == 1)
      quiet failures "deadline_signalled" signalled
  match ← Client.openExchange client (requestInput input.finiteRequest)
      { deadlineMs := some 5000 } with
  | .error error =>
      noteFailure failures s!"deadline control open error: {reprStr error}"
  | .ok handle =>
      match ← ExchangeHandle.head handle with
      | .error error =>
          emit "control_head_result" ("error:" ++ exchangeErrorText error)
          noteFailure failures s!"deadline control head error: {reprStr error}"
      | .ok head =>
          emit "control_head_status" (toString head.status)
          match ← drain handle ByteArray.empty with
          | .error error =>
              noteFailure failures s!"deadline control drain error: {reprStr error}"
          | .ok body =>
              let first ← ExchangeHandle.result handle
              let _ ← clock.sleep (Std.Time.Millisecond.Offset.ofNat 100)
              let later ← ExchangeHandle.result handle
              let cleanup ← ExchangeHandle.cleanupCount handle
              emit "control_body_match" (toString (body == input.finiteResponse))
              emit "control_observation_outcome" (outcomeText first.outcome)
              emit "control_later_outcome" (outcomeText later.outcome)
              emit "control_terminal_observations"
                (toString (distinctObservations first later))
              emit "control_cleanup_count" (toString cleanup)
              quiet failures "control head_status=200" (head.status == 200)
              quiet failures "control body match" (body == input.finiteResponse)
              quiet failures "control observation success"
                (first.outcome == .success)
              quiet failures "control later observation same"
                (later.outcome == .success && distinctObservations first later == 1)
              quiet failures "control cleanup_count=1" (cleanup == 1)
  emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
  quiet failures "deadline credential_lookup_count=2"
    ((← LeanIn.Task.Async.ofIO input.lookups.get) == 2)

def runOnePostScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← inspect client (requestInput input.finiteRequest) with
  | .error error =>
      noteFailure failures s!"one-post first exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emit "head_status_1" (toString head.status)
      emit "body_match_1" (toString (body == input.errorResponse))
      emit "observation_outcome_1" (outcomeText first.outcome)
      emit "terminal_observations_1" (toString (distinctObservations first second))
      emit "cleanup_count_1" (toString cleanup)
      quiet failures "one-post first head_status=503" (head.status == 503)
      quiet failures "one-post first body matches error fixture"
        (body == input.errorResponse)
      quiet failures "one-post first outcome providerError:503"
        (first.outcome == .providerError (some 503) none)
      quiet failures "one-post first terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "one-post first cleanup_count=1" (cleanup == 1)
  match ← inspect client (requestInput input.finiteRequest) with
  | .error error =>
      noteFailure failures s!"one-post second exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emit "head_status_2" (toString head.status)
      emit "body_match_2" (toString (body == input.errorResponse))
      emit "observation_outcome_2" (outcomeText first.outcome)
      emit "terminal_observations_2" (toString (distinctObservations first second))
      emit "cleanup_count_2" (toString cleanup)
      quiet failures "one-post second head_status=302" (head.status == 302)
      quiet failures "one-post second body matches error fixture"
        (body == input.errorResponse)
      quiet failures "one-post second outcome providerError:302"
        (first.outcome == .providerError (some 302) none)
      quiet failures "one-post second terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "one-post second cleanup_count=1" (cleanup == 1)
  emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
  quiet failures "one-post credential_lookup_count=2"
    ((← LeanIn.Task.Async.ofIO input.lookups.get) == 2)

def runCleanupOnceScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.streamRequest) with
  | .error error =>
      noteFailure failures s!"cleanup-once open error: {reprStr error}"
  | .ok handle =>
      let headResult ← ExchangeHandle.head handle
      emit "head_result" (headResultText headResult)
      quiet failures "cleanup-once head ok:200"
        (match headResult with | .ok head => head.status == 200 | _ => false)
      match ← ExchangeHandle.next handle with
      | .error error =>
          emit "next_result" ("error:" ++ exchangeErrorText error)
          noteFailure failures s!"cleanup-once first next error: {reprStr error}"
      | .ok none =>
          emit "next_result" "none"
          noteFailure failures "cleanup-once first next returned end"
      | .ok (some chunk) =>
          emit "next_result" s!"bytes:{chunk.size}"
          let nonEmpty := decide (chunk.size > 0)
          let prefixOk := prefixMatch input.streamResponse chunk
          emit "first_chunk_nonempty" (toString nonEmpty)
          emit "first_chunk_prefix" (toString prefixOk)
          quiet failures "cleanup-once first chunk nonempty" nonEmpty
          quiet failures "cleanup-once first chunk prefix" prefixOk
      let _ ← ExchangeHandle.cancel handle
      let _ ← ExchangeHandle.cancel handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      let cleanupAgain ← ExchangeHandle.cleanupCount handle
      emit "cancel_calls" "2"
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "cleanup_count_repeat" (toString cleanupAgain)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "cleanup-once observation cancelled" (first.outcome == .cancelled)
      quiet failures "cleanup-once terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "cleanup-once cleanup_count=1" (cleanup == 1)
      quiet failures "cleanup-once cleanup_count_repeat=1" (cleanupAgain == 1)
      quiet failures "cleanup-once credential_lookup_count=1"
        ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)

def runCredentialRefusalScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let inputValue := requestInput input.finiteRequest
  let firstResult ← Client.openExchange client inputValue
  let lookupsAfterFirst ← LeanIn.Task.Async.ofIO input.lookups.get
  emit "credential_lookup_count_1" (toString lookupsAfterFirst)
  emit "handle_obtained_1" (toString (match firstResult with | .ok _ => true | .error _ => false))
  let firstText :=
    match firstResult with
    | .ok _ => "ok:handle"
    | .error error => "error:" ++ detailedExchangeErrorText error
  emit "open_result_1" firstText
  quiet failures "credential-refusal attempt 1 returns credential:missing"
    (firstText == "error:credential:missing")
  quiet failures "credential-refusal lookup count after attempt 1"
    (lookupsAfterFirst == 1)
  let secondResult ← Client.openExchange client inputValue
  let lookupsAfterSecond ← LeanIn.Task.Async.ofIO input.lookups.get
  emit "credential_lookup_count_2" (toString lookupsAfterSecond)
  emit "handle_obtained_2" (toString (match secondResult with | .ok _ => true | .error _ => false))
  let secondText :=
    match secondResult with
    | .ok _ => "ok:handle"
    | .error error => "error:" ++ detailedExchangeErrorText error
  emit "open_result_2" secondText
  quiet failures "credential-refusal attempt 2 returns credential:refused"
    (secondText == "error:credential:refused")
  quiet failures "credential-refusal lookup count after attempt 2"
    (lookupsAfterSecond == 2)
  emit "result_calls" "0"
  emit "handle_count" "0"
  emit "cleanup_count" "0"
  emit "credential_lookup_count" (toString lookupsAfterSecond)
  quiet failures "credential-refusal credential_lookup_count=2"
    (lookupsAfterSecond == 2)
  let rendered :=
    (match firstResult with
     | .ok _ => ""
     | .error error => renderErrorText error) ++ "\n" ++
    (match secondResult with
     | .ok _ => ""
     | .error error => renderErrorText error)
  emitMarkerChecks failures rendered (baseMarkerEntries input.port input)

def runFiniteLimitScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let limit := 32
  emit "finite_max_response_bytes" (toString limit)
  match ← Client.openExchange client (requestInput input.finiteRequest) with
  | .error error =>
      emit "open_result" ("error:" ++ detailedExchangeErrorText error)
      noteFailure failures s!"finite-limit open error: {reprStr error}"
  | .ok handle =>
      emit "open_result" "ok:handle"
      match ← ExchangeHandle.head handle with
      | .error error =>
          emit "head_result" ("error:" ++ detailedExchangeErrorText error)
          noteFailure failures s!"finite-limit head error: {reprStr error}"
      | .ok head =>
          emit "head_status" (toString head.status)
          emit "head_headers" (headersText head.headers)
          emit "head_content_type" ((headerValue? head.headers "content-type").getD "none")
          emit "head_content_length" ((headerValue? head.headers "content-length").getD "none")
          quiet failures "finite-limit head_status=200" (head.status == 200)
          quiet failures "finite-limit head content-type"
            (headerValue? head.headers "content-type" == some "application/json")
          quiet failures "finite-limit head content-length"
            (headerValue? head.headers "content-length" == some (toString input.finiteResponse.size))
          match ← drain handle ByteArray.empty with
          | .ok _ =>
              emit "next_result" "none"
              noteFailure failures "finite-limit next did not cross the bound"
          | .error error =>
              let nextText := "error:" ++ detailedExchangeErrorText error
              emit "next_result" nextText
              quiet failures "finite-limit next error bodyTooLarge (limit+1)"
                (nextText == "error:bodyTooLarge:33")
              let first ← ExchangeHandle.result handle
              let second ← ExchangeHandle.result handle
              let cleanup ← ExchangeHandle.cleanupCount handle
              emit "observation_outcome" (outcomeText first.outcome)
              emit "response_bytes" (toString first.responseBytes)
              emit "terminal_observations" (toString (distinctObservations first second))
              emit "result_calls" "2"
              emit "cleanup_count" (toString cleanup)
              emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
              quiet failures "finite-limit observation_outcome=limitBreach"
                (outcomeText first.outcome == "limitBreach")
              quiet failures "finite-limit response_bytes=limit+1"
                (first.responseBytes == limit + 1)
              quiet failures "finite-limit terminal_observations=1"
                (distinctObservations first second == 1)
              quiet failures "finite-limit cleanup_count=1" (cleanup == 1)
              quiet failures "finite-limit credential_lookup_count=1"
                ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)
              let rendered := renderErrorText error ++ "\n" ++ reprStr first ++ "\n" ++
                reprStr second
              emitMarkerChecks failures rendered (baseMarkerEntries input.port input)

def runRefusedAdmissionScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let beforeOpen ← LeanIn.Task.Async.ofIO input.lookups.get
  emit "credential_lookup_count_before_open" (toString beforeOpen)
  quiet failures "refused-admission lookup count before open=0" (beforeOpen == 0)
  let refusedInput : Llm.Request.RequestInput := {
    provider := Llm.Deployment.ProviderId.deepSeek
    operation := .chatCompletions
    body := input.finiteRequest
    nativeHeaders := [("X-Synthetic-Caller", "synthetic-header-value")]
  }
  match ← Client.openExchange client refusedInput with
  | .ok _ =>
      emit "open_result" "ok:handle"
      emit "handle_count" "1"
      noteFailure failures "refused-admission open returned a handle"
  | .error error =>
      emit "open_result" ("error:" ++ detailedExchangeErrorText error)
      let closedCode :=
        match error with
        | .refused inner => some inner.code.wireName
        | _ => none
      let closedParam :=
        match error with
        | .refused inner =>
            match inner.param with
            | some value => value
            | none => "none"
        | _ => "none"
      emit "refused_error_code" (closedCode.getD "none")
      emit "refused_error_param" closedParam
      emit "handle_count" "0"
      quiet failures "refused-admission returns refused with closed code"
        (match error with
         | .refused inner =>
             inner.code == .unsupportedHeader && inner.param == none
         | _ => false)
      emit "cleanup_count" "0"
      emit "credential_lookup_count"
        (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "refused-admission lookup count stays 0"
        ((← LeanIn.Task.Async.ofIO input.lookups.get) == 0)
      let entries := baseMarkerEntries input.port input ++ [
        ("header_name", "X-Synthetic-Caller",
          "X-Synthetic-Caller: synthetic-header-value"),
        ("header_value", "synthetic-header-value",
          "X-Synthetic-Caller: synthetic-header-value")
      ]
      emitMarkerChecks failures (renderErrorText error) entries

end Scenario

def readBytes (path : String) : IO ByteArray :=
  IO.FS.readBinFile path

def runScenario (input : CheckInput) : IO UInt32 := do
  match makeRegistry input.port with
  | .error error =>
      IO.eprintln s!"deployment registry refused: {reprStr error}"
      pure 2
  | .ok deployments =>
      let hooks ← LeanIn.Runtime.Hooks.new
      let clock := LeanIn.Runtime.Clock.live hooks
      let config : ClientConfig := {
        deployments := deployments
        requestLimits := {}
        streamLimits := {}
        finiteMaxResponseBytes :=
          if input.scenario == "finite-limit" then 32 else 1048576
        maxResponseBytes := 1048576
        credentialStore := makeStore input.scenario input.lookups
        hooks := hooks
        clock := clock
        caFile := some input.caFile
        serverName := none
        connectTimeout := Std.Time.Millisecond.Offset.ofNat 10000
        drainDeadlineMs := 250 }
      let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
      let client := Client.new executor config
      let failures ← IO.mkRef (#[] : Array String)
      let driver : LeanIn.Task.Async Unit := do
        emit "scenario" input.scenario
        match input.scenario with
        | "finite" => Scenario.runFiniteScenario client input failures
        | "finite-no-usage" | "finite-tool-call-no-text" | "finite-error-object" |
            "finite-malformed-empty" | "finite-malformed-invalid" | "finite-non-200-error" =>
            Scenario.runFiniteClassificationScenario client input failures
        | "stream-pair" => Scenario.runStreamPairScenario client input failures
        | "tls-trusted" => Scenario.runTrustedOrApiVersionScenario client input failures
        | "api-version" => Scenario.runTrustedOrApiVersionScenario client input failures
        | "tls-unknown-ca" => Scenario.runTlsRefusalScenario client input failures
        | "tls-wrong-host" => Scenario.runTlsRefusalScenario client input failures
        | "cancel-opening" =>
            Scenario.runCancelOpeningScenario client input clock failures
        | "cancel-pending-head" =>
            Scenario.runCancelPendingHeadScenario client input clock failures
        | "early-scope-exit" =>
            Scenario.runEarlyScopeExitScenario client input failures
        | "deadline-race" =>
            Scenario.runDeadlineRaceScenario client input clock failures
        | "one-post" => Scenario.runOnePostScenario client input failures
        | "cleanup-once" =>
            Scenario.runCleanupOnceScenario client input failures
        | "credential-refusal" =>
            Scenario.runCredentialRefusalScenario client input failures
        | "finite-limit" =>
            Scenario.runFiniteLimitScenario client input failures
        | "refused-admission" =>
            Scenario.runRefusedAdmissionScenario client input failures
        | _ => noteFailure failures s!"unknown scenario {input.scenario}"
      let _ ← LeanIn.Runtime.runCarriers executor 1 driver
      let failed ← failures.get
      for failure in failed do
        IO.println s!"failure={failure}"
      (← IO.getStdout).flush
      pure (if failed.isEmpty then 0 else 1)

def main (args : List String) : IO UInt32 := do
  match args with
  | [scenario, portText, caFile, fixtures, syncDir] =>
      match portText.toNat? with
      | none =>
          IO.eprintln s!"invalid port: {portText}"
          pure 2
      | some port =>
          let fixturesDir := fixtures
          try
            let finiteRequest ← readBytes (fixturesDir ++ "/requests/finite.json")
            let finiteResponse ← readBytes (fixturesDir ++ "/responses/finite.json")
            let streamRequest ← readBytes (fixturesDir ++ "/requests/stream.json")
            let streamResponse ← readBytes (fixturesDir ++ "/responses/stream_usage.sse")
            let errorResponse ← readBytes (fixturesDir ++ "/responses/error.json")
            let finiteNoUsageResponse ← readBytes
              (fixturesDir ++ "/responses/finite_no_usage.json")
            let finiteToolCallResponse ← readBytes
              (fixturesDir ++ "/responses/finite_tool_call.json")
            let finiteErrorObjectResponse ← readBytes
              (fixturesDir ++ "/responses/finite_error_object.json")
            let finiteEmptyObjectResponse ← readBytes
              (fixturesDir ++ "/responses/finite_empty_object.json")
            let finiteInvalidResponse ← readBytes
              (fixturesDir ++ "/responses/finite_invalid.json")
            let lookups ← IO.mkRef (0 : Nat)
            runScenario {
              scenario := scenario
              port := port
              caFile := caFile
              fixtures := fixturesDir
              syncDir := syncDir
              finiteRequest := finiteRequest
              streamRequest := streamRequest
              finiteResponse := finiteResponse
              streamResponse := streamResponse
              errorResponse := errorResponse
              finiteNoUsageResponse := finiteNoUsageResponse
              finiteToolCallResponse := finiteToolCallResponse
              finiteErrorObjectResponse := finiteErrorObjectResponse
              finiteEmptyObjectResponse := finiteEmptyObjectResponse
              finiteInvalidResponse := finiteInvalidResponse
              lookups := lookups }
          catch error =>
            IO.eprintln s!"fixture read failed: {error}"
            pure 2
  | _ =>
      IO.eprintln "usage: client-check <scenario> <port> <caFile> <fixturesDir> <syncDir>"
      pure 2

end ClientCheck

def main (args : List String) : IO UInt32 := ClientCheck.main args
