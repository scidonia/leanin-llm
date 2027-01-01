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

def outcomeBreachText : Llm.Lifecycle.AttemptOutcome → String
  | .limitBreach (.responseBytes observed limit) =>
      s!"responseBytes:{observed}:{limit}"
  | .limitBreach (.pendingEventBytes observed limit) =>
      s!"pendingEventBytes:{observed}:{limit}"
  | _ => "none"

def expectedPendingBreachRepr (observed limit : Nat) : String :=
  s!"LlmClientLeanin.ExchangeError.limitBreach (Llm.Limits.LimitBreach.pendingEventBytes {observed} {limit})"

def errorReprOfResult : Except ExchangeError (Option ByteArray) → String
  | .error error => reprStr error
  | .ok _ => "ok"

def pendingStreamLimit : Nat := 160

def observationCapLimit : Nat := 520

def streamUsageEventText : String :=
  "data: {\"model\":\"deepseek-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":7,\"total_tokens\":18}}\n\n"

def streamExactPendingText : String :=
  "data: " ++ String.ofList (List.replicate (pendingStreamLimit - 6) 'x')

def hardBreachValidPrefix : ByteArray :=
  streamUsageEventText.toUTF8 ++ streamExactPendingText.toUTF8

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
  | error => reprStr error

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

private partial def readUntilLength (handle : ExchangeHandle) (target : Nat)
    (remaining : Nat) (acc : ByteArray) :
    LeanIn.Task.Async (ByteArray × Option ExchangeError) := do
  if acc.size >= target || remaining == 0 then
    pure (acc, none)
  else
    match ← ExchangeHandle.next handle with
    | .error error => pure (acc, some error)
    | .ok none => pure (acc, none)
    | .ok (some bytes) =>
        readUntilLength handle target (remaining - 1) (acc ++ bytes)

private partial def drainUntilError (handle : ExchangeHandle) (remaining : Nat)
    (acc : ByteArray) :
    LeanIn.Task.Async (ByteArray × Option ExchangeError) := do
  match remaining with
  | 0 => pure (acc, some .protocolFailure)
  | n + 1 =>
      match ← ExchangeHandle.next handle with
      | .error error => pure (acc, some error)
      | .ok none => pure (acc, none)
      | .ok (some bytes) => drainUntilError handle n (acc ++ bytes)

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
    else if scenario == "record-refused-predispatch" then
      pure (.error .missing)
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

def optionalErrorDetailedText : Option ExchangeError → String
  | none => "none"
  | some error => "error:" ++ exchangeErrorText error

def optionalErrorRepr : Option ExchangeError → String
  | none => "ok"
  | some error => reprStr error

def runPendingLimitExactPlusOneScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let limit := pendingStreamLimit
  let expectedPrefix := hardBreachValidPrefix
  match ← Client.openExchange client (requestInput input.streamRequest)
      { deadlineMs := some 2000 } with
  | .error error =>
      emit "open_result" ("error:" ++ detailedExchangeErrorText error)
      noteFailure failures s!"exact-plus-one open error: {reprStr error}"
  | .ok handle =>
      emit "open_result" "ok:handle"
      match ← ExchangeHandle.head handle with
      | .error error =>
          emit "head_result" ("error:" ++ detailedExchangeErrorText error)
          noteFailure failures s!"exact-plus-one head error: {reprStr error}"
      | .ok head =>
          emit "head_status" (toString head.status)
          let (preBytes, preError?) ← readUntilLength handle expectedPrefix.size 64 ByteArray.empty
          let preCleanup ← ExchangeHandle.cleanupCount handle
          emit "pre_breach_delivered_bytes" (toString preBytes.size)
          emit "pre_breach_prefix_match" (toString (preBytes == expectedPrefix))
          emit "pre_breach_next_error" (toString preError?.isSome)
          emit "live_after_exact"
            (toString (preCleanup == 0 && preError?.isNone && preBytes.size == expectedPrefix.size))
          quiet failures "exact-plus-one head_status=200" (head.status == 200)
          quiet failures "exact-plus-one pre-breach valid prefix delivered"
            (preBytes == expectedPrefix)
          quiet failures "exact-plus-one no pre-breach error" preError?.isNone
          quiet failures "exact-plus-one live after exact limit" (preCleanup == 0)
          LeanIn.Task.Async.ofIO (IO.FS.writeFile (input.syncDir ++ "/breach") "go\n")
          let breachNext ← ExchangeHandle.next handle
          emit "breach_next_result" (detailedNextResultText breachNext)
          emit "breach_next_repr" (errorReprOfResult breachNext)
          emit "breach_next_matches_pending"
            (toString (errorReprOfResult breachNext ==
              expectedPendingBreachRepr (limit + 1) limit))
          let subsequentNext ← ExchangeHandle.next handle
          emit "subsequent_next_result" (detailedNextResultText subsequentNext)
          emit "subsequent_next_matches_pending"
            (toString (errorReprOfResult subsequentNext ==
              expectedPendingBreachRepr (limit + 1) limit))
          quiet failures "exact-plus-one breach next error is limitBreach pendingEventBytes(limit+1, limit)"
            (errorReprOfResult breachNext == expectedPendingBreachRepr (limit + 1) limit)
          quiet failures "exact-plus-one subsequent next repeats terminal limitBreach"
            (errorReprOfResult subsequentNext ==
              expectedPendingBreachRepr (limit + 1) limit)
          match breachNext with
          | .ok _ => do
              let _ ← ExchangeHandle.cancel handle
              pure ()
          | .error _ => pure ()
          let first ← ExchangeHandle.result handle
          let second ← ExchangeHandle.result handle
          let _ ← ExchangeHandle.cancel handle
          let _ ← ExchangeHandle.cancel handle
          let afterCancel ← ExchangeHandle.result handle
          let cleanup ← ExchangeHandle.cleanupCount handle
          let lookupsAfter ← LeanIn.Task.Async.ofIO input.lookups.get
          emit "delivered_bytes" (toString preBytes.size)
          emit "delivered_matches_prefix" (toString (preBytes == expectedPrefix))
          emit "observation_outcome" (outcomeText first.outcome)
          emit "outcome_breach" (outcomeBreachText first.outcome)
          emit "observation_response_bytes" (toString first.responseBytes)
          emit "usage_availability" (availabilityText first.usage.availability)
          emit "usage_input" (countText first.usage.input)
          emit "usage_output" (countText first.usage.output)
          emit "usage_total" (countText first.usage.totalReported)
          emit "usage_cache_read" (countText first.usage.cacheRead)
          emit "usage_reasoning" (countText first.usage.reasoning)
          emit "observed_model" (observationModel first)
          emit "sse_events" (toString first.sseEvents)
          emit "trailing_usage" (toString first.trailingUsage)
          emit "terminal_observations" (toString (distinctObservations first second))
          emit "result_calls" "2"
          emit "late_cancel_calls" "2"
          emit "late_cancel_preserved" (toString (afterCancel == first && cleanup == 1))
          emit "cleanup_count" (toString cleanup)
          emit "credential_lookup_count" (toString lookupsAfter)
          quiet failures "exact-plus-one outcome limitBreach pendingEventBytes(limit+1, limit)"
            (first.outcome == .limitBreach (.pendingEventBytes (limit + 1) limit))
          quiet failures "exact-plus-one outcome_breach"
            (outcomeBreachText first.outcome ==
              s!"pendingEventBytes:{limit + 1}:{limit}")
          quiet failures "exact-plus-one responseBytes equals valid prefix size"
            (first.responseBytes == expectedPrefix.size)
          quiet failures "exact-plus-one usage availability partial"
            (first.usage.availability == .partial)
          quiet failures "exact-plus-one usage input=11"
            (first.usage.input == .known 11)
          quiet failures "exact-plus-one usage output=7"
            (first.usage.output == .known 7)
          quiet failures "exact-plus-one usage total=18"
            (first.usage.totalReported == .known 18)
          quiet failures "exact-plus-one observed_model deepseek-chat"
            (first.observedModel == some "deepseek-chat")
          quiet failures "exact-plus-one sse_events=1" (first.sseEvents == 1)
          quiet failures "exact-plus-one trailing_usage=true" first.trailingUsage
          quiet failures "exact-plus-one terminal_observations=1"
            (distinctObservations first second == 1)
          quiet failures "exact-plus-one late cancel preserves outcome"
            (afterCancel == first && cleanup == 1)
          quiet failures "exact-plus-one cleanup_count=1" (cleanup == 1)
          quiet failures "exact-plus-one credential_lookup_count=1" (lookupsAfter == 1)

def runPendingLimitCrossingChunkScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let limit := pendingStreamLimit
  let usageBytes := streamUsageEventText.toUTF8
  let expectedPrefix := hardBreachValidPrefix
  let expectedBreach := expectedPendingBreachRepr (limit + 1) limit
  -- Part 1: breach inside a single chunk with a valid leading prefix delivered first.
  match ← Client.openExchange client (requestInput input.streamRequest)
      { deadlineMs := some 2000 } with
  | .error error =>
      emit "open_result" ("error:" ++ detailedExchangeErrorText error)
      noteFailure failures s!"crossing-chunk part 1 open error: {reprStr error}"
  | .ok handle =>
      emit "open_result" "ok:handle"
      match ← ExchangeHandle.head handle with
      | .error error =>
          emit "head_result" ("error:" ++ detailedExchangeErrorText error)
          noteFailure failures s!"crossing-chunk part 1 head error: {reprStr error}"
      | .ok head =>
          emit "head_status" (toString head.status)
          quiet failures "crossing-chunk part 1 head_status=200" (head.status == 200)
          let (pre, preError?) ← readUntilLength handle usageBytes.size 64 ByteArray.empty
          quiet failures "crossing-chunk part 1 usage event delivered"
            (pre == usageBytes && preError?.isNone)
          LeanIn.Task.Async.ofIO (IO.FS.writeFile (input.syncDir ++ "/cross1") "go\n")
          let (post, terminalError?) ← drainUntilError handle 64 ByteArray.empty
          let delivered := pre ++ post
          emit "delivered_bytes" (toString delivered.size)
          emit "delivered_matches_prefix" (toString (delivered == expectedPrefix))
          emit "terminal_next_result" (optionalErrorDetailedText terminalError?)
          emit "terminal_next_repr" (optionalErrorRepr terminalError?)
          emit "terminal_next_matches_pending"
            (toString (optionalErrorRepr terminalError? == expectedBreach))
          quiet failures "crossing-chunk part 1 delivered exactly valid prefix"
            (delivered == expectedPrefix)
          quiet failures "crossing-chunk part 1 terminal error is limitBreach pendingEventBytes(limit+1, limit)"
            (optionalErrorRepr terminalError? == expectedBreach)
          let subsequent ← ExchangeHandle.next handle
          emit "subsequent_next_result" (detailedNextResultText subsequent)
          emit "subsequent_next_matches_pending"
            (toString (errorReprOfResult subsequent == expectedBreach))
          quiet failures "crossing-chunk part 1 subsequent next repeats terminal error"
            (errorReprOfResult subsequent == expectedBreach)
          let first ← ExchangeHandle.result handle
          let second ← ExchangeHandle.result handle
          let _ ← ExchangeHandle.cancel handle
          let _ ← ExchangeHandle.cancel handle
          let afterCancel ← ExchangeHandle.result handle
          let cleanup ← ExchangeHandle.cleanupCount handle
          emit "observation_outcome" (outcomeText first.outcome)
          emit "outcome_breach" (outcomeBreachText first.outcome)
          emit "observation_response_bytes" (toString first.responseBytes)
          emit "usage_availability" (availabilityText first.usage.availability)
          emit "usage_input" (countText first.usage.input)
          emit "usage_output" (countText first.usage.output)
          emit "usage_total" (countText first.usage.totalReported)
          emit "observed_model" (observationModel first)
          emit "sse_events" (toString first.sseEvents)
          emit "trailing_usage" (toString first.trailingUsage)
          emit "terminal_observations" (toString (distinctObservations first second))
          emit "result_calls" "2"
          emit "late_cancel_calls" "2"
          emit "late_cancel_preserved" (toString (afterCancel == first && cleanup == 1))
          emit "cleanup_count" (toString cleanup)
          quiet failures "crossing-chunk part 1 outcome limitBreach pendingEventBytes(limit+1, limit)"
            (first.outcome == .limitBreach (.pendingEventBytes (limit + 1) limit))
          quiet failures "crossing-chunk part 1 outcome_breach"
            (outcomeBreachText first.outcome ==
              s!"pendingEventBytes:{limit + 1}:{limit}")
          quiet failures "crossing-chunk part 1 responseBytes equals valid prefix size"
            (first.responseBytes == expectedPrefix.size)
          quiet failures "crossing-chunk part 1 usage availability partial"
            (first.usage.availability == .partial)
          quiet failures "crossing-chunk part 1 usage input=11"
            (first.usage.input == .known 11)
          quiet failures "crossing-chunk part 1 usage output=7"
            (first.usage.output == .known 7)
          quiet failures "crossing-chunk part 1 usage total=18"
            (first.usage.totalReported == .known 18)
          quiet failures "crossing-chunk part 1 observed_model deepseek-chat"
            (first.observedModel == some "deepseek-chat")
          quiet failures "crossing-chunk part 1 sse_events=1" (first.sseEvents == 1)
          quiet failures "crossing-chunk part 1 trailing_usage=true" first.trailingUsage
          quiet failures "crossing-chunk part 1 terminal_observations=1"
            (distinctObservations first second == 1)
          quiet failures "crossing-chunk part 1 late cancel preserves outcome"
            (afterCancel == first && cleanup == 1)
          quiet failures "crossing-chunk part 1 cleanup_count=1" (cleanup == 1)
  -- Part 2: across chunks, the second chunk starts with the offending byte.
  match ← Client.openExchange client (requestInput input.streamRequest)
      { deadlineMs := some 2000 } with
  | .error error =>
      emit "open_result_2" ("error:" ++ detailedExchangeErrorText error)
      noteFailure failures s!"crossing-chunk part 2 open error: {reprStr error}"
  | .ok handle =>
      emit "open_result_2" "ok:handle"
      match ← ExchangeHandle.head handle with
      | .error error =>
          emit "head_result_2" ("error:" ++ detailedExchangeErrorText error)
          noteFailure failures s!"crossing-chunk part 2 head error: {reprStr error}"
      | .ok head =>
          emit "head_status_2" (toString head.status)
          quiet failures "crossing-chunk part 2 head_status=200" (head.status == 200)
          let (pre1, pre1Error?) ← readUntilLength handle usageBytes.size 64 ByteArray.empty
          quiet failures "crossing-chunk part 2 usage event delivered"
            (pre1 == usageBytes && pre1Error?.isNone)
          LeanIn.Task.Async.ofIO (IO.FS.writeFile (input.syncDir ++ "/cross2a") "go\n")
          let (pre2, pre2Error?) ←
            readUntilLength handle expectedPrefix.size 64 pre1
          emit "pre_breach_delivered_bytes_2" (toString pre2.size)
          emit "pre_breach_prefix_match_2" (toString (pre2 == expectedPrefix))
          emit "live_after_exact_2"
            (toString (pre2Error?.isNone && pre2.size == expectedPrefix.size))
          quiet failures "crossing-chunk part 2 exact pending bytes delivered without breach"
            (pre2 == expectedPrefix && pre2Error?.isNone)
          LeanIn.Task.Async.ofIO (IO.FS.writeFile (input.syncDir ++ "/cross2b") "go\n")
          let breachNext ← ExchangeHandle.next handle
          emit "breach_next_result_2" (detailedNextResultText breachNext)
          emit "breach_next_repr_2" (errorReprOfResult breachNext)
          emit "breach_next_matches_pending_2"
            (toString (errorReprOfResult breachNext == expectedBreach))
          let subsequent ← ExchangeHandle.next handle
          emit "subsequent_next_result_2" (detailedNextResultText subsequent)
          emit "subsequent_next_matches_pending_2"
            (toString (errorReprOfResult subsequent == expectedBreach))
          quiet failures "crossing-chunk part 2 breaching next with empty prefix returns terminal error"
            (errorReprOfResult breachNext == expectedBreach)
          quiet failures "crossing-chunk part 2 subsequent next repeats terminal error"
            (errorReprOfResult subsequent == expectedBreach)
          match breachNext with
          | .ok _ => do
              let _ ← ExchangeHandle.cancel handle
              pure ()
          | .error _ => pure ()
          let first ← ExchangeHandle.result handle
          let second ← ExchangeHandle.result handle
          let _ ← ExchangeHandle.cancel handle
          let _ ← ExchangeHandle.cancel handle
          let afterCancel ← ExchangeHandle.result handle
          let cleanup ← ExchangeHandle.cleanupCount handle
          let lookupsAfter ← LeanIn.Task.Async.ofIO input.lookups.get
          emit "delivered_bytes_2" (toString pre2.size)
          emit "delivered_matches_prefix_2" (toString (pre2 == expectedPrefix))
          emit "observation_outcome_2" (outcomeText first.outcome)
          emit "outcome_breach_2" (outcomeBreachText first.outcome)
          emit "observation_response_bytes_2" (toString first.responseBytes)
          emit "usage_availability_2" (availabilityText first.usage.availability)
          emit "usage_input_2" (countText first.usage.input)
          emit "usage_output_2" (countText first.usage.output)
          emit "usage_total_2" (countText first.usage.totalReported)
          emit "observed_model_2" (observationModel first)
          emit "sse_events_2" (toString first.sseEvents)
          emit "trailing_usage_2" (toString first.trailingUsage)
          emit "terminal_observations_2" (toString (distinctObservations first second))
          emit "result_calls_2" "2"
          emit "late_cancel_calls_2" "2"
          emit "late_cancel_preserved_2" (toString (afterCancel == first && cleanup == 1))
          emit "cleanup_count_2" (toString cleanup)
          emit "credential_lookup_count" (toString lookupsAfter)
          quiet failures "crossing-chunk part 2 outcome limitBreach pendingEventBytes(limit+1, limit)"
            (first.outcome == .limitBreach (.pendingEventBytes (limit + 1) limit))
          quiet failures "crossing-chunk part 2 outcome_breach"
            (outcomeBreachText first.outcome ==
              s!"pendingEventBytes:{limit + 1}:{limit}")
          quiet failures "crossing-chunk part 2 responseBytes equals valid prefix size"
            (first.responseBytes == expectedPrefix.size)
          quiet failures "crossing-chunk part 2 usage availability partial"
            (first.usage.availability == .partial)
          quiet failures "crossing-chunk part 2 usage input=11"
            (first.usage.input == .known 11)
          quiet failures "crossing-chunk part 2 usage output=7"
            (first.usage.output == .known 7)
          quiet failures "crossing-chunk part 2 usage total=18"
            (first.usage.totalReported == .known 18)
          quiet failures "crossing-chunk part 2 observed_model deepseek-chat"
            (first.observedModel == some "deepseek-chat")
          quiet failures "crossing-chunk part 2 sse_events=1" (first.sseEvents == 1)
          quiet failures "crossing-chunk part 2 trailing_usage=true" first.trailingUsage
          quiet failures "crossing-chunk part 2 terminal_observations=1"
            (distinctObservations first second == 1)
          quiet failures "crossing-chunk part 2 late cancel preserves outcome"
            (afterCancel == first && cleanup == 1)
          quiet failures "crossing-chunk part 2 cleanup_count=1" (cleanup == 1)
          quiet failures "crossing-chunk credential_lookup_count=2" (lookupsAfter == 2)

def runStreamObservationCapScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let limit := observationCapLimit
  match ← inspect client (requestInput input.streamRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"stream-observation-cap exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.streamResponse))
      emit "delivered_bytes" (toString body.size)
      emit "observation_outcome" (outcomeText first.outcome)
      emit "outcome_breach" (outcomeBreachText first.outcome)
      emit "observation_response_bytes" (toString first.responseBytes)
      emit "usage_availability" (availabilityText first.usage.availability)
      emit "usage_input" (countText first.usage.input)
      emit "usage_output" (countText first.usage.output)
      emit "usage_total" (countText first.usage.totalReported)
      emit "observed_model" (observationModel first)
      emit "sse_events" (toString first.sseEvents)
      emit "trailing_usage" (toString first.trailingUsage)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString (← LeanIn.Task.Async.ofIO input.lookups.get))
      quiet failures "stream-observation-cap head_status=200" (head.status == 200)
      quiet failures "stream-observation-cap full native body delivered unchanged"
        (body == input.streamResponse)
      quiet failures "stream-observation-cap outcome limitBreach responseBytes(limit+1, limit)"
        (first.outcome == .limitBreach (.responseBytes (limit + 1) limit))
      quiet failures "stream-observation-cap outcome_breach"
        (outcomeBreachText first.outcome == s!"responseBytes:{limit + 1}:{limit}")
      quiet failures "stream-observation-cap observation responseBytes=limit"
        (first.responseBytes == limit)
      quiet failures "stream-observation-cap usage availability partial"
        (first.usage.availability == .partial)
      quiet failures "stream-observation-cap usage input=11"
        (first.usage.input == .known 11)
      quiet failures "stream-observation-cap usage output=7"
        (first.usage.output == .known 7)
      quiet failures "stream-observation-cap usage total=18"
        (first.usage.totalReported == .known 18)
      quiet failures "stream-observation-cap observed_model deepseek-chat"
        (first.observedModel == some "deepseek-chat")
      quiet failures "stream-observation-cap sse_events=2" (first.sseEvents == 2)
      quiet failures "stream-observation-cap trailing_usage=true" first.trailingUsage
      quiet failures "stream-observation-cap terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "stream-observation-cap cleanup_count=1" (cleanup == 1)
      quiet failures "stream-observation-cap credential_lookup_count=1"
        ((← LeanIn.Task.Async.ofIO input.lookups.get) == 1)

structure HookLog where
  events : Array String := #[]
  ingressStarts : Array (Llm.Instrumentation.IngressFacts × Llm.Instrumentation.IngressHandle) := #[]
  attemptStarts : Array (Llm.Instrumentation.AttemptFacts × Llm.Instrumentation.AttemptHandle) := #[]
  attemptEnds : Array (Llm.Instrumentation.AttemptHandle × Llm.Lifecycle.Observation) := #[]
  ingressEnds : Array (Llm.Instrumentation.IngressHandle × Llm.Instrumentation.IngressEndFacts) := #[]
  rendered : Array String := #[]

structure HookRecorder where
  log : IO.Ref HookLog
  ingressCounter : IO.Ref USize
  attemptCounter : IO.Ref USize

def newHookRecorder : IO HookRecorder := do
  let log ← IO.mkRef ({} : HookLog)
  let ingressCounter ← IO.mkRef (1000 : USize)
  let attemptCounter ← IO.mkRef (2000 : USize)
  pure { log := log, ingressCounter := ingressCounter, attemptCounter := attemptCounter }

def recordingHooks (rec : HookRecorder) : Llm.Instrumentation.Hooks :=
  {
    ingressStart := fun facts => do
      rec.ingressCounter.modify (· + 1)
      let token ← rec.ingressCounter.get
      let handle := Llm.Instrumentation.IngressHandle.ofToken token
      rec.log.modify fun state => { state with
        events := state.events.push "ingressStart"
        ingressStarts := state.ingressStarts.push (facts, handle)
        rendered := ((state.rendered.push (reprStr facts)).push (reprStr handle)) }
      pure handle
    ingressEnd := fun handle facts => do
      rec.log.modify fun state => { state with
        events := state.events.push "ingressEnd"
        ingressEnds := state.ingressEnds.push (handle, facts)
        rendered := ((state.rendered.push (reprStr handle)).push (reprStr facts)) }
    attemptStart := fun facts => do
      rec.attemptCounter.modify (· + 1)
      let token ← rec.attemptCounter.get
      let handle := Llm.Instrumentation.AttemptHandle.ofToken token
      rec.log.modify fun state => { state with
        events := state.events.push "attemptStart"
        attemptStarts := state.attemptStarts.push (facts, handle)
        rendered := ((state.rendered.push (reprStr facts)).push (reprStr handle)) }
      pure handle
    attemptEnd := fun handle observation => do
      rec.log.modify fun state => { state with
        events := state.events.push "attemptEnd"
        attemptEnds := state.attemptEnds.push (handle, observation)
        rendered := ((state.rendered.push (reprStr handle)).push (reprStr observation)) }
  }

structure ThrowFlags where
  ingressStart : Bool := false
  ingressEnd : Bool := false
  attemptStart : Bool := false
  attemptEnd : Bool := false

def secretIngressStartMarker : String := "SECRET_INGRESS_START_EXCEPTION"

def secretIngressEndMarker : String := "SECRET_INGRESS_END_EXCEPTION"

def secretAttemptStartMarker : String := "SECRET_ATTEMPT_START_EXCEPTION"

def secretAttemptEndMarker : String := "SECRET_ATTEMPT_END_EXCEPTION"

def throwingHooks (rec : HookRecorder) (flags : ThrowFlags) : Llm.Instrumentation.Hooks :=
  let base := recordingHooks rec
  {
    ingressStart := fun facts => do
      let handle ← base.ingressStart facts
      if flags.ingressStart then
        throw (IO.userError secretIngressStartMarker)
      else
        pure handle
    ingressEnd := fun handle facts => do
      base.ingressEnd handle facts
      if flags.ingressEnd then
        throw (IO.userError secretIngressEndMarker)
      else
        pure ()
    attemptStart := fun facts => do
      let handle ← base.attemptStart facts
      if flags.attemptStart then
        throw (IO.userError secretAttemptStartMarker)
      else
        pure handle
    attemptEnd := fun handle observation => do
      base.attemptEnd handle observation
      if flags.attemptEnd then
        throw (IO.userError secretAttemptEndMarker)
      else
        pure ()
  }

def payloadMarkerEntries (input : CheckInput) :
    List (String × String × String) :=
  let requestText := (String.fromUTF8? input.finiteRequest).getD ""
  let streamRequestText := (String.fromUTF8? input.streamRequest).getD ""
  let responseText := (String.fromUTF8? input.finiteResponse).getD ""
  let streamText := (String.fromUTF8? input.streamResponse).getD ""
  let url := s!"https://127.0.0.1:{input.port}"
  [
    ("url", "https://", url),
    ("loopback", "127.0.0.1", url),
    ("path", "/chat/completions", url ++ "/chat/completions"),
    ("secret", "sk-synthetic-client-test",
      "Authorization: Bearer sk-synthetic-client-test"),
    ("bearer", "Bearer", "Authorization: Bearer sk-synthetic-client-test"),
    ("authorization", "Authorization", "Authorization: Bearer sk-synthetic-client-test"),
    ("request_body", "Synthetic finite client request.", requestText),
    ("stream_request_body", "Synthetic streaming client request.", streamRequestText),
    ("response_payload", "chatcmpl-syn-finite-1", responseText),
    ("provider_prose", "Synthetic finite answer.", responseText),
    ("stream_payload", "chatcmpl-syn-stream-1", streamText),
    ("stream_choices", "\"choices\"", streamText),
    ("stream_usage", "\"usage\":{", streamText),
    ("stream_content", "Synthetic ✓ stream", streamText),
    ("header_name", "X-Synthetic-Caller", "X-Synthetic-Caller: synthetic-header-value"),
    ("header_value", "synthetic-header-value", "X-Synthetic-Caller: synthetic-header-value"),
    ("exception_ingress_start", secretIngressStartMarker, secretIngressStartMarker),
    ("exception_ingress_end", secretIngressEndMarker, secretIngressEndMarker),
    ("exception_attempt_start", secretAttemptStartMarker, secretAttemptStartMarker),
    ("exception_attempt_end", secretAttemptEndMarker, secretAttemptEndMarker)
  ]

def markerAbsence (entries : List (String × String × String)) (text : String) : Bool :=
  entries.all fun (_, marker, _) => !containsSubstr text marker

def markerControls (entries : List (String × String × String)) : Bool :=
  entries.all fun (_, marker, control) => containsSubstr control marker

def surfaceText : Llm.Instrumentation.Surface → String
  | .client => "client"
  | .gateway => "gateway"

def ingressOutcomeText : Llm.Instrumentation.IngressOutcome → String
  | .completed => "completed"
  | .refused => "refused"
  | .cancelled => "cancelled"
  | .deadline => "deadline"
  | .limitBreach => "limitBreach"
  | .closedEarly => "closedEarly"
  | .failed => "failed"

def modeText : Llm.Deployment.Mode → String
  | .finite => "finite"
  | .stream => "stream"

def optionalModeText : Option Llm.Deployment.Mode → String
  | none => "none"
  | some mode => modeText mode

def operationText : Llm.Deployment.Operation → String
  | .chatCompletions => "chatCompletions"
  | .responses => "responses"
  | .messages => "messages"

def roleText : Llm.Deployment.UsageRole → String
  | .owner => "owner"
  | .relay => "relay"

def providerText (provider : Llm.Deployment.ProviderId) : String := provider.value

def deploymentIdText : Option String → String
  | none => "none"
  | some value => value

def parentTokenText : Option Llm.Instrumentation.IngressHandle → String
  | none => "none"
  | some handle =>
      match handle.token? with
      | some token => s!"{token}"
      | none => "none"

def emitExpect (failures : IO.Ref (Array String)) (name value expected : String) :
    LeanIn.Task.Async Unit := do
  emit name value
  quiet failures s!"{name}={expected}" (value == expected)

def emitBool (failures : IO.Ref (Array String)) (name : String) (condition : Bool) :
    LeanIn.Task.Async Unit := do
  emit name (toString condition)
  quiet failures name condition

def listGet? {α : Type} (xs : Array α) (index : Nat) : Option α := xs.toList[index]?

def defaultAttemptFacts : Llm.Instrumentation.AttemptFacts := {
  provider := Llm.Deployment.ProviderId.deepSeek
  operation := .chatCompletions
  mode := .finite
  usageRole := .owner
  deploymentId := none
  parent := none }

def syntheticObservation : Llm.Lifecycle.Observation := {
  provider := Llm.Deployment.ProviderId.deepSeek
  operation := .chatCompletions
  requestedModel := "deepseek-chat"
  deploymentId := some "deepseek-synthetic"
  observedModel := some "deepseek-chat"
  usageRole := .owner
  outcome := .success
  usage := {
    availability := .complete
    input := .known 10
    output := .known 5
    totalReported := .known 15 }
  cost := none
  sseEvents := 0
  trailingUsage := false
  responseBytes := 0 }

def ingressStartAt (log : HookLog) (index : Nat) :
    Llm.Instrumentation.IngressFacts × Llm.Instrumentation.IngressHandle :=
  match listGet? log.ingressStarts index with
  | some entry => entry
  | none => ({ surface := .client }, Llm.Instrumentation.IngressHandle.none)

def ingressEndAt (log : HookLog) (index : Nat) :
    Llm.Instrumentation.IngressHandle × Llm.Instrumentation.IngressEndFacts :=
  match listGet? log.ingressEnds index with
  | some entry => entry
  | none => (Llm.Instrumentation.IngressHandle.none,
      ({ outcome := .completed, mode := none } : Llm.Instrumentation.IngressEndFacts))

def attemptStartAt (log : HookLog) (index : Nat) :
    Llm.Instrumentation.AttemptFacts × Llm.Instrumentation.AttemptHandle :=
  match listGet? log.attemptStarts index with
  | some entry => entry
  | none => (defaultAttemptFacts, Llm.Instrumentation.AttemptHandle.none)

def attemptEndAt (log : HookLog) (index : Nat) :
    Llm.Instrumentation.AttemptHandle × Llm.Lifecycle.Observation :=
  match listGet? log.attemptEnds index with
  | some entry => entry
  | none => (Llm.Instrumentation.AttemptHandle.none, syntheticObservation)

def hookCounts (rec : HookRecorder) : IO (Nat × Nat × Nat × Nat) := do
  let log ← rec.log.get
  pure (log.ingressStarts.size, log.attemptStarts.size,
    log.attemptEnds.size, log.ingressEnds.size)

def countInList {α : Type} [DecidableEq α] (xs : List α) (target : α) : Nat :=
  xs.foldl (fun count x => if x = target then count + 1 else count) 0

def countIf {α : Type} (xs : List α) (predicate : α → Bool) : Nat :=
  xs.foldl (fun count x => if predicate x then count + 1 else count) 0

def bijectionList {α : Type} [DecidableEq α] (starts ends : List α) : Bool :=
  starts.all (fun start => countInList ends start == 1) &&
  ends.all (fun finish => countInList starts finish == 1)

def tokensDistinct (tokens : List USize) : Bool :=
  tokens.all (fun token => countInList tokens token == 1)

def caughtErrorMessage? {α : Type} (act : IO α) : IO (Option String) := do
  try
    let _ ← act
    pure none
  catch error =>
    match error with
    | .userError message => pure (some message)
    | other => pure (some (toString other))

def emitOwnedCycle (rec : HookRecorder)
    (observed : Llm.Lifecycle.Observation)
    (expectedMode : Llm.Deployment.Mode)
    (expectedOutcome : Llm.Lifecycle.AttemptOutcome)
    (expectedIngress : Llm.Instrumentation.IngressOutcome)
    (lateUnchanged : Bool)
    (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let log ← LeanIn.Task.Async.ofIO rec.log.get
  let (istartFacts, istartHandle) := ingressStartAt log 0
  let (astartFacts, astartHandle) := attemptStartAt log 0
  let (iendHandle, iendFacts) := ingressEndAt log 0
  let (aendHandle, aendObs) := attemptEndAt log 0
  emitExpect failures "ingress_start_count" (toString log.ingressStarts.size) "1"
  emitExpect failures "ingress_surface" (surfaceText istartFacts.surface) "client"
  emitBool failures "ingress_start_handle_some" istartHandle.token?.isSome
  emitExpect failures "attempt_start_count" (toString log.attemptStarts.size) "1"
  emitExpect failures "attempt_end_count" (toString log.attemptEnds.size) "1"
  emitExpect failures "ingress_end_count" (toString log.ingressEnds.size) "1"
  emitExpect failures "attempt_provider" (providerText astartFacts.provider) "deepseek"
  quiet failures "attempt provider is deepSeek"
    (astartFacts.provider == Llm.Deployment.ProviderId.deepSeek)
  emitExpect failures "attempt_operation" (operationText astartFacts.operation)
    "chatCompletions"
  emitExpect failures "attempt_mode" (modeText astartFacts.mode) (modeText expectedMode)
  quiet failures "attempt mode exact" (astartFacts.mode == expectedMode)
  emitExpect failures "attempt_usage_role" (roleText astartFacts.usageRole) "owner"
  emitExpect failures "attempt_deployment_id" (deploymentIdText astartFacts.deploymentId)
    "deepseek-synthetic"
  emitBool failures "attempt_parent_matches_ingress" (astartFacts.parent == some istartHandle)
  emitBool failures "attempt_start_handle_some" astartHandle.token?.isSome
  emitBool failures "attempt_end_handle_matches_start" (aendHandle == astartHandle)
  emitBool failures "attempt_end_observation_equals_result" (aendObs == observed)
  emitBool failures "ingress_end_matches_start" (iendHandle == istartHandle)
  emitBool failures "ingress_end_token_matches"
    (iendHandle.token? == istartHandle.token? && istartHandle.token?.isSome)
  emitExpect failures "ingress_end_outcome" (ingressOutcomeText iendFacts.outcome)
    (ingressOutcomeText expectedIngress)
  quiet failures "ingress outcome exact" (iendFacts.outcome == expectedIngress)
  emitExpect failures "ingress_end_mode" (optionalModeText iendFacts.mode)
    (modeText expectedMode)
  quiet failures "ingress end mode exact" (iendFacts.mode == some expectedMode)
  emitExpect failures "event_order" (String.intercalate "," log.events.toList)
    "ingressStart,attemptStart,attemptEnd,ingressEnd"
  emitBool failures "late_hook_counts_unchanged" lateUnchanged
  let rendered := String.intercalate "\n" log.rendered.toList
  let entries := payloadMarkerEntries input
  emitBool failures "hook_records_payload_absent" (markerAbsence entries rendered)
  emitBool failures "hook_records_marker_controls" (markerControls entries)
  emitBool failures "hook_benign_control_present" (containsSubstr rendered "deepseek-synthetic")
  emitExpect failures "observation_outcome" (outcomeText observed.outcome)
    (outcomeText expectedOutcome)
  quiet failures "observation outcome exact" (observed.outcome == expectedOutcome)

def buildClientWith (input : CheckInput) (executor : LeanIn.Runtime.Executor 256)
    (lifecycleHooks? : Option Llm.Instrumentation.Hooks)
    (streamLimits : Llm.Limits.StreamLimits := {}) : IO (Client 256) := do
  match makeRegistry input.port with
  | .error error => throw (IO.userError s!"client registry refused: {reprStr error}")
  | .ok deployments =>
      let hooks ← LeanIn.Runtime.Hooks.new
      let clock := LeanIn.Runtime.Clock.live hooks
      let base : ClientConfig := {
        deployments := deployments
        requestLimits := {}
        streamLimits := streamLimits
        finiteMaxResponseBytes := 1048576
        maxResponseBytes := 1048576
        credentialStore := makeStore input.scenario input.lookups
        hooks := hooks
        clock := clock
        caFile := some input.caFile
        serverName := none
        connectTimeout := Std.Time.Millisecond.Offset.ofNat 10000
        drainDeadlineMs := 250 }
      let config :=
        match lifecycleHooks? with
        | none => base
        | some lifecycleHooks => { base with lifecycleHooks := lifecycleHooks }
      pure (Client.new executor config)

def runRecordFinite (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.finiteRequest) with
  | .error error =>
      noteFailure failures s!"record-finite open error: {reprStr error}"
  | .ok handle =>
      match ← ExchangeHandle.head handle with
      | .error error =>
          noteFailure failures s!"record-finite head error: {reprStr error}"
      | .ok head =>
          match ← drain handle ByteArray.empty with
          | .error error =>
              noteFailure failures s!"record-finite drain error: {reprStr error}"
          | .ok body =>
              let first ← ExchangeHandle.result handle
              let second ← ExchangeHandle.result handle
              let countsBefore ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let _ ← ExchangeHandle.cancel handle
              let cleanup ← ExchangeHandle.cleanupCount handle
              let cleanupAgain ← ExchangeHandle.cleanupCount handle
              let countsAfter ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let lateUnchanged :=
                countsBefore == countsAfter &&
                  countsAfter == ((1, 1, 1, 1) : Nat × Nat × Nat × Nat)
              emitExpect failures "head_status" (toString head.status) "200"
              emitBool failures "body_match" (body == input.finiteResponse)
              emitOwnedCycle rec first .finite .success .completed lateUnchanged input failures
              emitExpect failures "observed_model" (observationModel first) "deepseek-chat"
              emitExpect failures "usage_input" (countText first.usage.input) "10"
              emitExpect failures "usage_output" (countText first.usage.output) "5"
              emitExpect failures "usage_total" (countText first.usage.totalReported) "15"
              emitExpect failures "usage_cache_read" (countText first.usage.cacheRead) "4"
              emitExpect failures "usage_reasoning" (countText first.usage.reasoning) "2"
              emitExpect failures "sse_events" (toString first.sseEvents) "0"
              emitExpect failures "terminal_observations"
                (toString (distinctObservations first second)) "1"
              emit "result_calls" "2"
              emitExpect failures "cleanup_count" (toString cleanup) "1"
              emitExpect failures "cleanup_count_repeat" (toString cleanupAgain) "1"
              emitExpect failures "credential_lookup_count"
                (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "1"

def runRecordStream (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.streamRequest) with
  | .error error =>
      noteFailure failures s!"record-stream open error: {reprStr error}"
  | .ok handle =>
      match ← ExchangeHandle.head handle with
      | .error error =>
          noteFailure failures s!"record-stream head error: {reprStr error}"
      | .ok head =>
          match ← drain handle ByteArray.empty with
          | .error error =>
              noteFailure failures s!"record-stream drain error: {reprStr error}"
          | .ok body =>
              let first ← ExchangeHandle.result handle
              let second ← ExchangeHandle.result handle
              let countsBefore ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let _ ← ExchangeHandle.cancel handle
              let cleanup ← ExchangeHandle.cleanupCount handle
              let countsAfter ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let lateUnchanged :=
                countsBefore == countsAfter &&
                  countsAfter == ((1, 1, 1, 1) : Nat × Nat × Nat × Nat)
              emitExpect failures "head_status" (toString head.status) "200"
              emitBool failures "body_match" (body == input.streamResponse)
              emitOwnedCycle rec first .stream .success .completed lateUnchanged input failures
              emitExpect failures "observed_model" (observationModel first) "deepseek-chat"
              emitExpect failures "usage_input" (countText first.usage.input) "11"
              emitExpect failures "usage_output" (countText first.usage.output) "7"
              emitExpect failures "usage_total" (countText first.usage.totalReported) "18"
              emitExpect failures "usage_cache_read" (countText first.usage.cacheRead) "3"
              emitExpect failures "usage_reasoning" (countText first.usage.reasoning) "2"
              emitExpect failures "sse_events" (toString first.sseEvents) "3"
              emitExpect failures "terminal_observations"
                (toString (distinctObservations first second)) "1"
              emit "result_calls" "2"
              emitExpect failures "cleanup_count" (toString cleanup) "1"
              emitExpect failures "credential_lookup_count"
                (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "1"

def runRecordCancelOpening (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (clock : LeanIn.Runtime.Clock) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.finiteRequest) with
  | .error error =>
      noteFailure failures s!"record-cancel-opening open error: {reprStr error}"
  | .ok handle =>
      let sawRequest ← waitForReport clock input.syncDir "request_count=1" 400
      emitBool failures "observed_request" sawRequest
      let _ ← ExchangeHandle.cancel handle
      let _ ← ExchangeHandle.cancel handle
      let headResult ← ExchangeHandle.head handle
      let nextResult ← ExchangeHandle.next handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let countsBefore ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let _ ← ExchangeHandle.cancel handle
      let _ ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      let cleanupAgain ← ExchangeHandle.cleanupCount handle
      let countsAfter ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let lateUnchanged :=
        countsBefore == countsAfter &&
          countsAfter == ((1, 1, 1, 1) : Nat × Nat × Nat × Nat)
      emit "cancel_calls" "2"
      emitExpect failures "head_result" (headResultText headResult) "error:cancelled"
      quiet failures "head error cancelled"
        (match headResult with | .error .cancelled => true | _ => false)
      emitExpect failures "next_result" (nextResultText nextResult) "error:cancelled"
      quiet failures "next error cancelled"
        (match nextResult with | .error .cancelled => true | _ => false)
      emitOwnedCycle rec first .finite .cancelled .cancelled lateUnchanged input failures
      emitExpect failures "terminal_observations"
        (toString (distinctObservations first second)) "1"
      emit "result_calls" "2"
      emitExpect failures "cleanup_count" (toString cleanup) "1"
      emitExpect failures "cleanup_count_repeat" (toString cleanupAgain) "1"
      emitExpect failures "credential_lookup_count"
        (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "1"

def runRecordEarlyScopeExit (client : Client 256) (input : CheckInput) (rec : HookRecorder)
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
      noteFailure failures s!"record-early-scope-exit callback error: {reprStr error}"
  | .ok value =>
      emitExpect failures "callback_result" value "early-return"
  emitExpect failures "head_result" (← LeanIn.Task.Async.ofIO headRef.get) "ok:200"
  let chunk? ← LeanIn.Task.Async.ofIO chunkRef.get
  let nonEmpty :=
    match chunk? with
    | some bytes => decide (bytes.size > 0)
    | none => false
  let prefixOk :=
    match chunk? with
    | some bytes => prefixMatch input.streamResponse bytes
    | none => false
  emitBool failures "first_chunk_nonempty" nonEmpty
  emitBool failures "first_chunk_prefix" prefixOk
  match ← LeanIn.Task.Async.ofIO handleRef.get with
  | none => noteFailure failures "record-early-scope-exit handle captured"
  | some handle =>
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let countsBefore ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let _ ← ExchangeHandle.cancel handle
      let _ ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      let _ ← ExchangeHandle.cleanupCount handle
      let countsAfter ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let lateUnchanged :=
        countsBefore == countsAfter &&
          countsAfter == ((1, 1, 1, 1) : Nat × Nat × Nat × Nat)
      emitOwnedCycle rec first .stream .cancelled .cancelled lateUnchanged input failures
      emitExpect failures "terminal_observations"
        (toString (distinctObservations first second)) "1"
      emit "result_calls" "2"
      emitExpect failures "cleanup_count" (toString cleanup) "1"
      emitExpect failures "credential_lookup_count"
        (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "1"

def runRecordDeadline (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.finiteRequest)
      { deadlineMs := some 150 } with
  | .error error =>
      noteFailure failures s!"record-deadline open error: {reprStr error}"
  | .ok handle =>
      let headResult ← ExchangeHandle.head handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let countsBefore ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let _ ← ExchangeHandle.cancel handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      let cleanupAgain ← ExchangeHandle.cleanupCount handle
      let countsAfter ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let lateUnchanged :=
        countsBefore == countsAfter &&
          countsAfter == ((1, 1, 1, 1) : Nat × Nat × Nat × Nat)
      emitExpect failures "head_result" (headResultText headResult) "error:deadline"
      quiet failures "head error deadline"
        (match headResult with | .error .deadline => true | _ => false)
      emitOwnedCycle rec first .finite .deadline .deadline lateUnchanged input failures
      emitExpect failures "terminal_observations"
        (toString (distinctObservations first second)) "1"
      emit "result_calls" "2"
      emitExpect failures "cleanup_count" (toString cleanup) "1"
      emitExpect failures "cleanup_count_repeat" (toString cleanupAgain) "1"
      emitExpect failures "credential_lookup_count"
        (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "1"

def runRecordTlsFailure (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.finiteRequest) with
  | .error error =>
      noteFailure failures s!"record-tls-failure open error: {reprStr error}"
  | .ok handle =>
      let headResult ← ExchangeHandle.head handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let countsBefore ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let _ ← ExchangeHandle.cancel handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      let countsAfter ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let lateUnchanged :=
        countsBefore == countsAfter &&
          countsAfter == ((1, 1, 1, 1) : Nat × Nat × Nat × Nat)
      emitExpect failures "head_result" (headResultText headResult) "error:tlsFailure"
      quiet failures "head error tlsFailure"
        (match headResult with | .error .tlsFailure => true | _ => false)
      emitExpect failures "success_observations"
        (toString ((if first.outcome == .success then 1 else 0) +
          (if second.outcome == .success then 1 else 0))) "0"
      emitOwnedCycle rec first .finite .transportFailure .failed lateUnchanged input failures
      emitExpect failures "terminal_observations"
        (toString (distinctObservations first second)) "1"
      emit "result_calls" "2"
      emitExpect failures "cleanup_count" (toString cleanup) "1"
      emitExpect failures "credential_lookup_count"
        (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "1"

def runRecordMalformedFailure (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.finiteRequest) with
  | .error error =>
      noteFailure failures s!"record-malformed-failure open error: {reprStr error}"
  | .ok handle =>
      match ← ExchangeHandle.head handle with
      | .error error =>
          noteFailure failures s!"record-malformed-failure head error: {reprStr error}"
      | .ok head =>
          match ← drain handle ByteArray.empty with
          | .error error =>
              noteFailure failures s!"record-malformed-failure drain error: {reprStr error}"
          | .ok body =>
              let first ← ExchangeHandle.result handle
              let second ← ExchangeHandle.result handle
              let countsBefore ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let _ ← ExchangeHandle.cancel handle
              let cleanup ← ExchangeHandle.cleanupCount handle
              let countsAfter ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let lateUnchanged :=
                countsBefore == countsAfter &&
                  countsAfter == ((1, 1, 1, 1) : Nat × Nat × Nat × Nat)
              emitExpect failures "head_status" (toString head.status) "200"
              emitBool failures "body_match" (body == input.finiteInvalidResponse)
              emitOwnedCycle rec first .finite .malformedStream .failed lateUnchanged input failures
              emitExpect failures "terminal_observations"
                (toString (distinctObservations first second)) "1"
              emit "result_calls" "2"
              emitExpect failures "cleanup_count" (toString cleanup) "1"
              emitExpect failures "credential_lookup_count"
                (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "1"

def runRecordLimitBreach (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client (requestInput input.streamRequest) with
  | .error error =>
      noteFailure failures s!"record-limit-breach open error: {reprStr error}"
  | .ok handle =>
      match ← ExchangeHandle.head handle with
      | .error error =>
          noteFailure failures s!"record-limit-breach head error: {reprStr error}"
      | .ok head =>
          match ← drain handle ByteArray.empty with
          | .error error =>
              noteFailure failures s!"record-limit-breach drain error: {reprStr error}"
          | .ok body =>
              let first ← ExchangeHandle.result handle
              let second ← ExchangeHandle.result handle
              let countsBefore ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let _ ← ExchangeHandle.cancel handle
              let cleanup ← ExchangeHandle.cleanupCount handle
              let countsAfter ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let lateUnchanged :=
                countsBefore == countsAfter &&
                  countsAfter == ((1, 1, 1, 1) : Nat × Nat × Nat × Nat)
              emitExpect failures "head_status" (toString head.status) "200"
              emitBool failures "body_match" (body == input.streamResponse)
              emitExpect failures "delivered_bytes" (toString body.size) "526"
              emitExpect failures "outcome_breach" (outcomeBreachText first.outcome)
                "responseBytes:521:520"
              emitExpect failures "observation_response_bytes" (toString first.responseBytes)
                "520"
              emitOwnedCycle rec first .stream
                (.limitBreach (.responseBytes 521 520)) .limitBreach lateUnchanged input failures
              emitExpect failures "terminal_observations"
                (toString (distinctObservations first second)) "1"
              emit "result_calls" "2"
              emitExpect failures "cleanup_count" (toString cleanup) "1"
              emitExpect failures "credential_lookup_count"
                (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "1"

def runRecordRefusedPredispatch (client : Client 256) (input : CheckInput)
    (rec : HookRecorder) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  let refusedInput : Llm.Request.RequestInput := {
    provider := Llm.Deployment.ProviderId.deepSeek
    operation := .chatCompletions
    body := input.finiteRequest
    nativeHeaders := [("X-Synthetic-Caller", "synthetic-header-value")] }
  let result1 ← Client.openExchange client refusedInput
  let log1 ← LeanIn.Task.Async.ofIO rec.log.get
  let lookups1 ← LeanIn.Task.Async.ofIO input.lookups.get
  let result2 ← Client.openExchange client (requestInput input.finiteRequest)
  let log2 ← LeanIn.Task.Async.ofIO rec.log.get
  let lookups2 ← LeanIn.Task.Async.ofIO input.lookups.get
  let openText1 :=
    match result1 with
    | .ok _ => "ok:handle"
    | .error error => "error:" ++ detailedExchangeErrorText error
  let openText2 :=
    match result2 with
    | .ok _ => "ok:handle"
    | .error error => "error:" ++ detailedExchangeErrorText error
  let handleCount :=
    (match result1 with | .ok _ => 1 | .error _ => 0) +
    (match result2 with | .ok _ => 1 | .error _ => 0)
  let (if1, ih1) := ingressStartAt log2 0
  let (eh1, ef1) := ingressEndAt log2 0
  let (if2, ih2) := ingressStartAt log2 1
  let (eh2, ef2) := ingressEndAt log2 1
  emitExpect failures "open_result_1" openText1 "error:refused:unsupported_header"
  emitExpect failures "open_result_2" openText2 "error:credential:missing"
  emitExpect failures "ingress_start_count_1" (toString log1.ingressStarts.size) "1"
  emitExpect failures "ingress_surface_1" (surfaceText if1.surface) "client"
  emitBool failures "ingress_start_handle_some_1" ih1.token?.isSome
  emitExpect failures "ingress_end_count_1" (toString log1.ingressEnds.size) "1"
  emitBool failures "ingress_end_matches_start_1" (eh1 == ih1)
  emitExpect failures "ingress_end_outcome_1" (ingressOutcomeText ef1.outcome) "refused"
  emitExpect failures "ingress_end_mode_1" (optionalModeText ef1.mode) "none"
  emitExpect failures "attempt_start_count_1" (toString log1.attemptStarts.size) "0"
  emitExpect failures "attempt_end_count_1" (toString log1.attemptEnds.size) "0"
  emitExpect failures "credential_lookup_count_1" (toString lookups1) "0"
  emitExpect failures "ingress_start_count_2"
    (toString (log2.ingressStarts.size - log1.ingressStarts.size)) "1"
  emitExpect failures "ingress_surface_2" (surfaceText if2.surface) "client"
  emitBool failures "ingress_start_handle_some_2" ih2.token?.isSome
  emitExpect failures "ingress_end_count_2"
    (toString (log2.ingressEnds.size - log1.ingressEnds.size)) "1"
  emitBool failures "ingress_end_matches_start_2" (eh2 == ih2)
  emitExpect failures "ingress_end_outcome_2" (ingressOutcomeText ef2.outcome) "refused"
  emitExpect failures "ingress_end_mode_2" (optionalModeText ef2.mode) "none"
  emitExpect failures "attempt_start_count_2"
    (toString (log2.attemptStarts.size - log1.attemptStarts.size)) "0"
  emitExpect failures "attempt_end_count_2"
    (toString (log2.attemptEnds.size - log1.attemptEnds.size)) "0"
  emitExpect failures "credential_lookup_count_2" (toString lookups2) "1"
  emitExpect failures "ingress_start_total" (toString log2.ingressStarts.size) "2"
  emitExpect failures "ingress_end_total" (toString log2.ingressEnds.size) "2"
  emitExpect failures "attempt_start_total" (toString log2.attemptStarts.size) "0"
  emitExpect failures "attempt_end_total" (toString log2.attemptEnds.size) "0"
  emitExpect failures "event_order" (String.intercalate "," log2.events.toList)
    "ingressStart,ingressEnd,ingressStart,ingressEnd"
  emitExpect failures "handle_count" (toString handleCount) "0"
  emitExpect failures "credential_lookup_count" (toString lookups2) "1"
  let rendered := String.intercalate "\n" log2.rendered.toList
  let emittedText := String.intercalate "\n" [
    openText1, openText2, surfaceText if1.surface, surfaceText if2.surface,
    ingressOutcomeText ef1.outcome, ingressOutcomeText ef2.outcome,
    optionalModeText ef1.mode, optionalModeText ef2.mode,
    String.intercalate "," log2.events.toList ]
  let entries := payloadMarkerEntries input
  let detectedText := rendered ++ "\n" ++ emittedText
  emitBool failures "hook_records_payload_absent" (markerAbsence entries detectedText)
  emitBool failures "hook_records_marker_controls" (markerControls entries)
  emitBool failures "hook_benign_control_present"
    (containsSubstr rendered "client" && containsSubstr rendered "refused")

def runRecordParentIngress (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let parent1 := Llm.Instrumentation.IngressHandle.ofToken 4242
  let parent2 := Llm.Instrumentation.IngressHandle.ofToken 4243
  match ← Client.openExchange client (requestInput input.finiteRequest)
      { parentIngress := some parent1 } with
  | .error error =>
      noteFailure failures s!"record-parent-ingress first open error: {reprStr error}"
  | .ok handle1 =>
      match ← ExchangeHandle.head handle1 with
      | .error error =>
          noteFailure failures s!"record-parent-ingress first head error: {reprStr error}"
      | .ok head1 =>
          match ← drain handle1 ByteArray.empty with
          | .error error =>
              noteFailure failures s!"record-parent-ingress first drain error: {reprStr error}"
          | .ok body1 =>
              let first1 ← ExchangeHandle.result handle1
              let second1 ← ExchangeHandle.result handle1
              let countsBefore1 ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let _ ← ExchangeHandle.cancel handle1
              let cleanup1 ← ExchangeHandle.cleanupCount handle1
              let _ ← ExchangeHandle.cleanupCount handle1
              let countsAfter1 ← LeanIn.Task.Async.ofIO (hookCounts rec)
              let lookups1 ← LeanIn.Task.Async.ofIO input.lookups.get
              match ← Client.openExchange client (requestInput input.streamRequest)
                  { parentIngress := some parent2 } with
              | .error error =>
                  noteFailure failures
                    s!"record-parent-ingress second open error: {reprStr error}"
              | .ok handle2 =>
                  match ← ExchangeHandle.head handle2 with
                  | .error error =>
                      noteFailure failures
                        s!"record-parent-ingress second head error: {reprStr error}"
                  | .ok head2 =>
                      match ← drain handle2 ByteArray.empty with
                      | .error error =>
                          noteFailure failures
                            s!"record-parent-ingress second drain error: {reprStr error}"
                      | .ok body2 =>
                          let first2 ← ExchangeHandle.result handle2
                          let second2 ← ExchangeHandle.result handle2
                          let countsBefore2 ← LeanIn.Task.Async.ofIO (hookCounts rec)
                          let _ ← ExchangeHandle.cancel handle2
                          let cleanup2 ← ExchangeHandle.cleanupCount handle2
                          let _ ← ExchangeHandle.cleanupCount handle2
                          let countsAfter2 ← LeanIn.Task.Async.ofIO (hookCounts rec)
                          let lookups2 ← LeanIn.Task.Async.ofIO input.lookups.get
                          let log ← LeanIn.Task.Async.ofIO rec.log.get
                          let (af1, ah1) := attemptStartAt log 0
                          let (aeh1, aeo1) := attemptEndAt log 0
                          let (af2, ah2) := attemptStartAt log 1
                          let (aeh2, aeo2) := attemptEndAt log 1
                          let lateUnchanged :=
                            countsBefore1 == countsAfter1 &&
                            countsBefore2 == countsAfter2 &&
                            countsAfter2 == ((0, 2, 2, 0) : Nat × Nat × Nat × Nat)
                          emitExpect failures "ingress_start_count"
                            (toString log.ingressStarts.size) "0"
                          emitExpect failures "ingress_end_count"
                            (toString log.ingressEnds.size) "0"
                          emitExpect failures "attempt_start_count"
                            (toString log.attemptStarts.size) "2"
                          emitExpect failures "attempt_end_count"
                            (toString log.attemptEnds.size) "2"
                          emitExpect failures "event_order"
                            (String.intercalate "," log.events.toList)
                            "attemptStart,attemptEnd,attemptStart,attemptEnd"
                          emitBool failures "late_hook_counts_unchanged" lateUnchanged
                          emitExpect failures "head_status_1" (toString head1.status) "200"
                          emitBool failures "body_match_1" (body1 == input.finiteResponse)
                          emitExpect failures "attempt_parent_matches_supplied_1"
                            (toString (af1.parent == some parent1)) "true"
                          emitExpect failures "attempt_parent_token_1"
                            (parentTokenText af1.parent) "4242"
                          emitExpect failures "attempt_mode_1" (modeText af1.mode) "finite"
                          emitExpect failures "attempt_provider_1"
                            (providerText af1.provider) "deepseek"
                          emitExpect failures "attempt_operation_1"
                            (operationText af1.operation) "chatCompletions"
                          emitExpect failures "attempt_usage_role_1"
                            (roleText af1.usageRole) "owner"
                          emitExpect failures "attempt_deployment_id_1"
                            (deploymentIdText af1.deploymentId) "deepseek-synthetic"
                          emitBool failures "attempt_start_handle_some_1" ah1.token?.isSome
                          emitBool failures "attempt_end_handle_matches_start_1" (aeh1 == ah1)
                          emitBool failures "attempt_end_observation_equals_result_1"
                            (aeo1 == first1)
                          emitExpect failures "observation_outcome_1"
                            (outcomeText first1.outcome) "success"
                          quiet failures "observation outcome exact 1"
                            (first1.outcome == .success)
                          emitExpect failures "observed_model_1"
                            (observationModel first1) "deepseek-chat"
                          emitExpect failures "usage_availability_1"
                            (availabilityText first1.usage.availability) "complete"
                          emitExpect failures "usage_input_1"
                            (countText first1.usage.input) "10"
                          emitExpect failures "usage_output_1"
                            (countText first1.usage.output) "5"
                          emitExpect failures "usage_total_1"
                            (countText first1.usage.totalReported) "15"
                          emitExpect failures "usage_cache_read_1"
                            (countText first1.usage.cacheRead) "4"
                          emitExpect failures "usage_reasoning_1"
                            (countText first1.usage.reasoning) "2"
                          emitExpect failures "sse_events_1" (toString first1.sseEvents) "0"
                          emitExpect failures "trailing_usage_1"
                            (toString first1.trailingUsage) "false"
                          emitExpect failures "terminal_observations_1"
                            (toString (distinctObservations first1 second1)) "1"
                          emit "result_calls_1" "2"
                          emitExpect failures "cleanup_count_1" (toString cleanup1) "1"
                          emitExpect failures "credential_lookup_count_1"
                            (toString lookups1) "1"
                          emitExpect failures "head_status_2" (toString head2.status) "200"
                          emitBool failures "body_match_2" (body2 == input.streamResponse)
                          emitExpect failures "attempt_parent_matches_supplied_2"
                            (toString (af2.parent == some parent2)) "true"
                          emitExpect failures "attempt_parent_token_2"
                            (parentTokenText af2.parent) "4243"
                          emitExpect failures "attempt_mode_2" (modeText af2.mode) "stream"
                          emitExpect failures "attempt_provider_2"
                            (providerText af2.provider) "deepseek"
                          emitExpect failures "attempt_operation_2"
                            (operationText af2.operation) "chatCompletions"
                          emitExpect failures "attempt_usage_role_2"
                            (roleText af2.usageRole) "owner"
                          emitExpect failures "attempt_deployment_id_2"
                            (deploymentIdText af2.deploymentId) "deepseek-synthetic"
                          emitBool failures "attempt_start_handle_some_2" ah2.token?.isSome
                          emitBool failures "attempt_end_handle_matches_start_2" (aeh2 == ah2)
                          emitBool failures "attempt_end_observation_equals_result_2"
                            (aeo2 == first2)
                          emitExpect failures "observation_outcome_2"
                            (outcomeText first2.outcome) "success"
                          quiet failures "observation outcome exact 2"
                            (first2.outcome == .success)
                          emitExpect failures "observed_model_2"
                            (observationModel first2) "deepseek-chat"
                          emitExpect failures "usage_availability_2"
                            (availabilityText first2.usage.availability) "complete"
                          emitExpect failures "usage_input_2"
                            (countText first2.usage.input) "11"
                          emitExpect failures "usage_output_2"
                            (countText first2.usage.output) "7"
                          emitExpect failures "usage_total_2"
                            (countText first2.usage.totalReported) "18"
                          emitExpect failures "usage_cache_read_2"
                            (countText first2.usage.cacheRead) "3"
                          emitExpect failures "usage_reasoning_2"
                            (countText first2.usage.reasoning) "2"
                          emitExpect failures "sse_events_2" (toString first2.sseEvents) "3"
                          emitExpect failures "trailing_usage_2"
                            (toString first2.trailingUsage) "true"
                          emitExpect failures "terminal_observations_2"
                            (toString (distinctObservations first2 second2)) "1"
                          emit "result_calls_2" "2"
                          emitExpect failures "cleanup_count_2" (toString cleanup2) "1"
                          emitExpect failures "credential_lookup_count_2"
                            (toString lookups2) "2"
                          emitExpect failures "credential_lookup_count"
                            (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "2"

structure ConcurrentOutcome where
  headStatus : Nat
  body : ByteArray
  first : Llm.Lifecycle.Observation
  second : Llm.Lifecycle.Observation
  cleanup : Nat

def drainConcurrent (handle : ExchangeHandle) :
    LeanIn.Task.Async (Except ExchangeError ConcurrentOutcome) := do
  match ← ExchangeHandle.head handle with
  | .error error => pure (.error error)
  | .ok head =>
      match ← drain handle ByteArray.empty with
      | .error error => pure (.error error)
      | .ok body =>
          let first ← ExchangeHandle.result handle
          let second ← ExchangeHandle.result handle
          let _ ← ExchangeHandle.cancel handle
          let _ ← ExchangeHandle.cancel handle
          let cleanup ← ExchangeHandle.cleanupCount handle
          pure (.ok {
            headStatus := head.status
            body := body
            first := first
            second := second
            cleanup := cleanup })

def runRecordConcurrent (client : Client 256) (input : CheckInput) (rec : HookRecorder)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let options : ExchangeOptions := { deadlineMs := some 2000 }
  let openTaskFinite ← LeanIn.Task.Async.spawn
    (Client.openExchange client (requestInput input.finiteRequest) options)
  let openTaskStream ← LeanIn.Task.Async.spawn
    (Client.openExchange client (requestInput input.streamRequest) options)
  let openFinite ← LeanIn.Task.Async.await openTaskFinite
  let openStream ← LeanIn.Task.Async.await openTaskStream
  match openFinite, openStream with
  | .ok finiteHandle, .ok streamHandle =>
      let countsAfterOpen ← LeanIn.Task.Async.ofIO (hookCounts rec)
      let drainTaskFinite ← LeanIn.Task.Async.spawn (drainConcurrent finiteHandle)
      let drainTaskStream ← LeanIn.Task.Async.spawn (drainConcurrent streamHandle)
      let drainFinite ← LeanIn.Task.Async.await drainTaskFinite
      let drainStream ← LeanIn.Task.Async.await drainTaskStream
      match drainFinite, drainStream with
      | .ok finiteResult, .ok streamResult =>
          let countsBeforeLate ← LeanIn.Task.Async.ofIO (hookCounts rec)
          let _ ← ExchangeHandle.result finiteHandle
          let _ ← ExchangeHandle.cancel finiteHandle
          let _ ← ExchangeHandle.result streamHandle
          let _ ← ExchangeHandle.cancel streamHandle
          let _ ← ExchangeHandle.cleanupCount finiteHandle
          let _ ← ExchangeHandle.cleanupCount streamHandle
          let countsAfterLate ← LeanIn.Task.Async.ofIO (hookCounts rec)
          let log ← LeanIn.Task.Async.ofIO rec.log.get
          let events := log.events.toList
          let ingressStartList := log.ingressStarts.toList
          let attemptStartList := log.attemptStarts.toList
          let attemptEndList := log.attemptEnds.toList
          let ingressEndList := log.ingressEnds.toList
          let ingressStartHandles := ingressStartList.map (fun pair => pair.2)
          let ingressEndHandles := ingressEndList.map (fun pair => pair.1)
          let attemptStartHandles := attemptStartList.map (fun pair => pair.2)
          let attemptEndHandles := attemptEndList.map (fun pair => pair.1)
          let ingressTokens :=
            ingressStartList.filterMap (fun pair => pair.2.token?)
          let attemptTokens :=
            attemptStartList.filterMap (fun pair => pair.2.token?)
          let startHandlesSome :=
            ingressStartList.all (fun pair => pair.2.token?.isSome) &&
              attemptStartList.all (fun pair => pair.2.token?.isSome)
          let ingressTokensDistinct :=
            ingressTokens.length == 2 && tokensDistinct ingressTokens
          let attemptTokensDistinct :=
            attemptTokens.length == 2 && tokensDistinct attemptTokens
          let ingressBijection :=
            bijectionList ingressStartHandles ingressEndHandles
          let attemptBijection :=
            bijectionList attemptStartHandles attemptEndHandles
          let startsPrecedeEnds :=
            events.length == 8 &&
              (events.take 4).all (fun event =>
                event == "ingressStart" || event == "attemptStart") &&
              (events.drop 4).all (fun event =>
                event == "attemptEnd" || event == "ingressEnd") &&
              countInList (events.take 4) "ingressStart" == 2 &&
              countInList (events.take 4) "attemptStart" == 2 &&
              countInList (events.drop 4) "attemptEnd" == 2 &&
              countInList (events.drop 4) "ingressEnd" == 2
          let finiteAttemptCount :=
            countIf attemptStartList (fun pair => pair.1.mode == .finite)
          let streamAttemptCount :=
            countIf attemptStartList (fun pair => pair.1.mode == .stream)
          let attemptModesPartitioned :=
            attemptStartList.length == 2 &&
              finiteAttemptCount == 1 && streamAttemptCount == 1
          let finiteIngressEndCount :=
            countIf ingressEndList (fun pair =>
              pair.2.outcome == .completed && pair.2.mode == some .finite)
          let streamIngressEndCount :=
            countIf ingressEndList (fun pair =>
              pair.2.outcome == .completed && pair.2.mode == some .stream)
          let ingressEndModesPartitioned :=
            ingressEndList.length == 2 &&
              finiteIngressEndCount == 1 && streamIngressEndCount == 1
          let finiteAttemptEntry? :=
            attemptStartList.find? (fun pair => pair.1.mode == .finite)
          let streamAttemptEntry? :=
            attemptStartList.find? (fun pair => pair.1.mode == .stream)
          let finiteAttemptFacts :=
            match finiteAttemptEntry? with
            | some pair => pair.1
            | none => defaultAttemptFacts
          let finiteAttemptHandle :=
            match finiteAttemptEntry? with
            | some pair => pair.2
            | none => Llm.Instrumentation.AttemptHandle.none
          let streamAttemptFacts :=
            match streamAttemptEntry? with
            | some pair => pair.1
            | none => { defaultAttemptFacts with mode := .stream }
          let streamAttemptHandle :=
            match streamAttemptEntry? with
            | some pair => pair.2
            | none => Llm.Instrumentation.AttemptHandle.none
          let finiteIngressEntry? :=
            ingressEndList.find? (fun pair =>
              pair.2.outcome == .completed && pair.2.mode == some .finite)
          let streamIngressEntry? :=
            ingressEndList.find? (fun pair =>
              pair.2.outcome == .completed && pair.2.mode == some .stream)
          let finiteIngressHandle :=
            match finiteIngressEntry? with
            | some pair => pair.1
            | none => Llm.Instrumentation.IngressHandle.none
          let streamIngressHandle :=
            match streamIngressEntry? with
            | some pair => pair.1
            | none => Llm.Instrumentation.IngressHandle.none
          let finiteAttemptObsList :=
            attemptEndList.filterMap (fun pair =>
              if pair.1 == finiteAttemptHandle then some pair.2 else none)
          let streamAttemptObsList :=
            attemptEndList.filterMap (fun pair =>
              if pair.1 == streamAttemptHandle then some pair.2 else none)
          let finiteAttemptObs :=
            match finiteAttemptObsList with
            | observation :: _ => observation
            | [] => syntheticObservation
          let streamAttemptObs :=
            match streamAttemptObsList with
            | observation :: _ => observation
            | [] => syntheticObservation
          let finiteAttemptEndsOnce :=
            !(finiteAttemptHandle == Llm.Instrumentation.AttemptHandle.none) &&
              countInList attemptEndHandles finiteAttemptHandle == 1
          let streamAttemptEndsOnce :=
            !(streamAttemptHandle == Llm.Instrumentation.AttemptHandle.none) &&
              countInList attemptEndHandles streamAttemptHandle == 1
          let finiteIngressHandleEndsOnce :=
            finiteIngressEndCount == 1 &&
              countInList ingressStartHandles finiteIngressHandle == 1
          let streamIngressHandleEndsOnce :=
            streamIngressEndCount == 1 &&
              countInList ingressStartHandles streamIngressHandle == 1
          let finiteAttemptParentMatches :=
            finiteAttemptFacts.parent == some finiteIngressHandle
          let streamAttemptParentMatches :=
            streamAttemptFacts.parent == some streamIngressHandle
          let finiteAttemptParentNotStream :=
            !(finiteAttemptFacts.parent == some streamIngressHandle)
          let streamAttemptParentNotFinite :=
            !(streamAttemptFacts.parent == some finiteIngressHandle)
          let ingressOutcomesCompleted :=
            ingressEndList.all (fun pair => pair.2.outcome == .completed)
          let attemptEndOutcomesSuccess :=
            attemptEndList.all (fun pair => pair.2.outcome == .success)
          let finiteObsMatchesResult :=
            finiteAttemptObsList.length == 1 &&
              finiteAttemptObs == finiteResult.first
          let streamObsMatchesResult :=
            streamAttemptObsList.length == 1 &&
              streamAttemptObs == streamResult.first
          let finiteObsDiffersStream :=
            !(finiteAttemptObs == streamResult.first)
          let streamObsDiffersFinite :=
            !(streamAttemptObs == finiteResult.first)
          let attemptEndsMatchResults :=
            finiteAttemptEndsOnce && streamAttemptEndsOnce &&
              finiteObsMatchesResult && streamObsMatchesResult &&
              finiteObsDiffersStream && streamObsDiffersFinite
          let finiteStreamAttemptHandlesDistinct :=
            !(finiteAttemptHandle == streamAttemptHandle)
          let finiteStreamIngressHandlesDistinct :=
            !(finiteIngressHandle == streamIngressHandle)
          let resultObservationsDistinct :=
            !(finiteResult.first == streamResult.first)
          let lateUnchanged :=
            countsBeforeLate == countsAfterLate &&
              countsAfterLate == ((2, 2, 2, 2) : Nat × Nat × Nat × Nat) &&
              countsAfterOpen == ((2, 2, 0, 0) : Nat × Nat × Nat × Nat)
          emitExpect failures "ingress_start_count"
            (toString log.ingressStarts.size) "2"
          emitExpect failures "attempt_start_count"
            (toString log.attemptStarts.size) "2"
          emitExpect failures "attempt_end_count"
            (toString log.attemptEnds.size) "2"
          emitExpect failures "ingress_end_count"
            (toString log.ingressEnds.size) "2"
          emitBool failures "starts_precede_ends" startsPrecedeEnds
          emitBool failures "start_handles_some" startHandlesSome
          emitBool failures "ingress_tokens_distinct" ingressTokensDistinct
          emitBool failures "attempt_tokens_distinct" attemptTokensDistinct
          emitBool failures "ingress_handle_bijection" ingressBijection
          emitBool failures "attempt_handle_bijection" attemptBijection
          emitBool failures "attempt_modes_partitioned" attemptModesPartitioned
          emitExpect failures "attempt_finite_count" (toString finiteAttemptCount) "1"
          emitExpect failures "attempt_stream_count" (toString streamAttemptCount) "1"
          emitBool failures "ingress_end_modes_partitioned" ingressEndModesPartitioned
          emitExpect failures "ingress_end_finite_count"
            (toString finiteIngressEndCount) "1"
          emitExpect failures "ingress_end_stream_count"
            (toString streamIngressEndCount) "1"
          emitBool failures "ingress_outcomes_completed" ingressOutcomesCompleted
          emitBool failures "attempt_end_outcomes_success" attemptEndOutcomesSuccess
          emitBool failures "finite_ingress_handle_ends_once" finiteIngressHandleEndsOnce
          emitBool failures "stream_ingress_handle_ends_once" streamIngressHandleEndsOnce
          emitBool failures "finite_attempt_handle_ends_once" finiteAttemptEndsOnce
          emitBool failures "stream_attempt_handle_ends_once" streamAttemptEndsOnce
          emitBool failures "finite_attempt_parent_matches_finite_ingress"
            finiteAttemptParentMatches
          emitBool failures "stream_attempt_parent_matches_stream_ingress"
            streamAttemptParentMatches
          emitBool failures "finite_attempt_parent_not_stream_ingress"
            finiteAttemptParentNotStream
          emitBool failures "stream_attempt_parent_not_finite_ingress"
            streamAttemptParentNotFinite
          emitBool failures "finite_attempt_end_observation_equals_result"
            finiteObsMatchesResult
          emitBool failures "stream_attempt_end_observation_equals_result"
            streamObsMatchesResult
          emitBool failures "finite_attempt_end_observation_differs_stream"
            finiteObsDiffersStream
          emitBool failures "stream_attempt_end_observation_differs_finite"
            streamObsDiffersFinite
          emitBool failures "attempt_end_observations_match_results"
            attemptEndsMatchResults
          emitBool failures "finite_stream_attempt_handles_distinct"
            finiteStreamAttemptHandlesDistinct
          emitBool failures "finite_stream_ingress_handles_distinct"
            finiteStreamIngressHandlesDistinct
          emitBool failures "late_hook_counts_unchanged" lateUnchanged
          emitExpect failures "head_status_finite"
            (toString finiteResult.headStatus) "200"
          emitExpect failures "head_status_stream"
            (toString streamResult.headStatus) "200"
          emitBool failures "body_matches_finite"
            (finiteResult.body == input.finiteResponse)
          emitBool failures "body_matches_stream"
            (streamResult.body == input.streamResponse)
          emitExpect failures "finite_observation_outcome"
            (outcomeText finiteResult.first.outcome) "success"
          emitExpect failures "finite_observed_model"
            (observationModel finiteResult.first) "deepseek-chat"
          emitExpect failures "finite_usage_availability"
            (availabilityText finiteResult.first.usage.availability) "complete"
          emitExpect failures "finite_usage_input"
            (countText finiteResult.first.usage.input) "10"
          emitExpect failures "finite_usage_output"
            (countText finiteResult.first.usage.output) "5"
          emitExpect failures "finite_usage_total"
            (countText finiteResult.first.usage.totalReported) "15"
          emitExpect failures "finite_usage_cache_read"
            (countText finiteResult.first.usage.cacheRead) "4"
          emitExpect failures "finite_usage_reasoning"
            (countText finiteResult.first.usage.reasoning) "2"
          emitExpect failures "finite_sse_events"
            (toString finiteResult.first.sseEvents) "0"
          emitExpect failures "finite_trailing_usage"
            (toString finiteResult.first.trailingUsage) "false"
          emitExpect failures "stream_observation_outcome"
            (outcomeText streamResult.first.outcome) "success"
          emitExpect failures "stream_observed_model"
            (observationModel streamResult.first) "deepseek-chat"
          emitExpect failures "stream_usage_availability"
            (availabilityText streamResult.first.usage.availability) "complete"
          emitExpect failures "stream_usage_input"
            (countText streamResult.first.usage.input) "11"
          emitExpect failures "stream_usage_output"
            (countText streamResult.first.usage.output) "7"
          emitExpect failures "stream_usage_total"
            (countText streamResult.first.usage.totalReported) "18"
          emitExpect failures "stream_usage_cache_read"
            (countText streamResult.first.usage.cacheRead) "3"
          emitExpect failures "stream_usage_reasoning"
            (countText streamResult.first.usage.reasoning) "2"
          emitExpect failures "stream_sse_events"
            (toString streamResult.first.sseEvents) "3"
          emitExpect failures "stream_trailing_usage"
            (toString streamResult.first.trailingUsage) "true"
          emitBool failures "result_observations_distinct" resultObservationsDistinct
          emitExpect failures "terminal_observations_finite"
            (toString (distinctObservations finiteResult.first finiteResult.second)) "1"
          emitExpect failures "terminal_observations_stream"
            (toString (distinctObservations streamResult.first streamResult.second)) "1"
          emit "result_calls_finite" "2"
          emit "result_calls_stream" "2"
          emitExpect failures "cleanup_count_finite"
            (toString finiteResult.cleanup) "1"
          emitExpect failures "cleanup_count_stream"
            (toString streamResult.cleanup) "1"
          emitExpect failures "credential_lookup_count"
            (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "2"
      | .error error, _ =>
          noteFailure failures s!"record-concurrent finite drain error: {reprStr error}"
      | _, .error error =>
          noteFailure failures s!"record-concurrent stream drain error: {reprStr error}"
  | .error error, _ =>
      noteFailure failures s!"record-concurrent finite open error: {reprStr error}"
  | _, .error error =>
      noteFailure failures s!"record-concurrent stream open error: {reprStr error}"

def inspectHeadStatus
    (result : Except ExchangeError
      (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
        Llm.Lifecycle.Observation × Nat)) : Nat :=
  match result with
  | .ok (head, _, _, _, _) => head.status
  | .error _ => 0

def inspectBody
    (result : Except ExchangeError
      (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
        Llm.Lifecycle.Observation × Nat)) : ByteArray :=
  match result with
  | .ok (_, body, _, _, _) => body
  | .error _ => ByteArray.empty

def inspectFirst
    (fallback : Llm.Lifecycle.Observation)
    (result : Except ExchangeError
      (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
        Llm.Lifecycle.Observation × Nat)) : Llm.Lifecycle.Observation :=
  match result with
  | .ok (_, _, first, _, _) => first
  | .error _ => fallback

def inspectSecond
    (fallback : Llm.Lifecycle.Observation)
    (result : Except ExchangeError
      (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
        Llm.Lifecycle.Observation × Nat)) : Llm.Lifecycle.Observation :=
  match result with
  | .ok (_, _, _, second, _) => second
  | .error _ => fallback

def inspectCleanup
    (result : Except ExchangeError
      (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
        Llm.Lifecycle.Observation × Nat)) : Nat :=
  match result with
  | .ok (_, _, _, _, cleanup) => cleanup
  | .error _ => 0

def runRecordPayloadFree (client : Client 256) (input : CheckInput)
    (rec : HookRecorder) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  let finiteResult ← inspect client (requestInput input.finiteRequest)
  let finiteFirst := inspectFirst syntheticObservation finiteResult
  let finiteSecond := inspectSecond syntheticObservation finiteResult
  emitExpect failures "head_status_1" (toString (inspectHeadStatus finiteResult)) "200"
  emitBool failures "body_match_1" (inspectBody finiteResult == input.finiteResponse)
  emitExpect failures "observation_outcome_1" (outcomeText finiteFirst.outcome) "success"
  quiet failures "observation outcome exact 1" (finiteFirst.outcome == .success)
  emitExpect failures "observed_model_1" (observationModel finiteFirst) "deepseek-chat"
  emitExpect failures "usage_availability_1"
    (availabilityText finiteFirst.usage.availability) "complete"
  emitExpect failures "usage_input_1" (countText finiteFirst.usage.input) "10"
  emitExpect failures "usage_output_1" (countText finiteFirst.usage.output) "5"
  emitExpect failures "usage_total_1" (countText finiteFirst.usage.totalReported) "15"
  emitExpect failures "usage_cache_read_1" (countText finiteFirst.usage.cacheRead) "4"
  emitExpect failures "usage_reasoning_1" (countText finiteFirst.usage.reasoning) "2"
  emitExpect failures "sse_events_1" (toString finiteFirst.sseEvents) "0"
  emitExpect failures "trailing_usage_1" (toString finiteFirst.trailingUsage) "false"
  emitExpect failures "terminal_observations_1"
    (toString (distinctObservations finiteFirst finiteSecond)) "1"
  emit "result_calls_1" "2"
  emitExpect failures "cleanup_count_1" (toString (inspectCleanup finiteResult)) "1"
  let streamResult ← inspect client (requestInput input.streamRequest)
  let streamFirst := inspectFirst syntheticObservation streamResult
  let streamSecond := inspectSecond syntheticObservation streamResult
  emitExpect failures "head_status_2" (toString (inspectHeadStatus streamResult)) "200"
  emitBool failures "body_match_2" (inspectBody streamResult == input.streamResponse)
  emitExpect failures "observation_outcome_2" (outcomeText streamFirst.outcome) "success"
  quiet failures "observation outcome exact 2" (streamFirst.outcome == .success)
  emitExpect failures "observed_model_2" (observationModel streamFirst) "deepseek-chat"
  emitExpect failures "usage_availability_2"
    (availabilityText streamFirst.usage.availability) "complete"
  emitExpect failures "usage_input_2" (countText streamFirst.usage.input) "11"
  emitExpect failures "usage_output_2" (countText streamFirst.usage.output) "7"
  emitExpect failures "usage_total_2" (countText streamFirst.usage.totalReported) "18"
  emitExpect failures "usage_cache_read_2" (countText streamFirst.usage.cacheRead) "3"
  emitExpect failures "usage_reasoning_2" (countText streamFirst.usage.reasoning) "2"
  emitExpect failures "sse_events_2" (toString streamFirst.sseEvents) "3"
  emitExpect failures "trailing_usage_2" (toString streamFirst.trailingUsage) "true"
  emitExpect failures "terminal_observations_2"
    (toString (distinctObservations streamFirst streamSecond)) "1"
  emit "result_calls_2" "2"
  emitExpect failures "cleanup_count_2" (toString (inspectCleanup streamResult)) "1"
  let refusedInput : Llm.Request.RequestInput := {
    provider := Llm.Deployment.ProviderId.deepSeek
    operation := .chatCompletions
    body := input.finiteRequest
    nativeHeaders := [("X-Synthetic-Caller", "synthetic-header-value")] }
  let refusedResult ← Client.openExchange client refusedInput
  let openText3 :=
    match refusedResult with
    | .ok _ => "ok:handle"
    | .error error => "error:" ++ detailedExchangeErrorText error
  let handleCount := match refusedResult with | .ok _ => 1 | .error _ => 0
  emitExpect failures "open_result_3" openText3 "error:refused:unsupported_header"
  emitExpect failures "handle_count" (toString handleCount) "0"
  emitExpect failures "credential_lookup_count"
    (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "2"
  let log ← LeanIn.Task.Async.ofIO rec.log.get
  emitExpect failures "ingress_start_count" (toString log.ingressStarts.size) "3"
  emitExpect failures "ingress_end_count" (toString log.ingressEnds.size) "3"
  emitExpect failures "attempt_start_count" (toString log.attemptStarts.size) "2"
  emitExpect failures "attempt_end_count" (toString log.attemptEnds.size) "2"
  let ingressStartHandles := log.ingressStarts.toList.map (fun pair => pair.2)
  let ingressEndHandles := log.ingressEnds.toList.map (fun pair => pair.1)
  let attemptStartHandles := log.attemptStarts.toList.map (fun pair => pair.2)
  let attemptEndHandles := log.attemptEnds.toList.map (fun pair => pair.1)
  let attemptObservations := log.attemptEnds.toList.map (fun pair => pair.2)
  let completedCount :=
    countIf log.ingressEnds.toList (fun pair => pair.2.outcome == .completed)
  let refusedCount :=
    countIf log.ingressEnds.toList (fun pair => pair.2.outcome == .refused)
  let pairsPopulated :=
    bijectionList ingressStartHandles ingressEndHandles &&
    bijectionList attemptStartHandles attemptEndHandles &&
    attemptObservations.length == 2 &&
    countInList attemptObservations finiteFirst == 1 &&
    countInList attemptObservations streamFirst == 1 &&
    completedCount == 2 && refusedCount == 1
  emitBool failures "hook_records_include_pairs" pairsPopulated
  let rendered := String.intercalate "\n" log.rendered.toList
  let emittedText := String.intercalate "\n" [
    outcomeText finiteFirst.outcome, observationModel finiteFirst,
    countText finiteFirst.usage.input, countText finiteFirst.usage.output,
    countText finiteFirst.usage.totalReported, countText finiteFirst.usage.cacheRead,
    countText finiteFirst.usage.reasoning, toString finiteFirst.sseEvents,
    toString finiteFirst.trailingUsage, outcomeText streamFirst.outcome,
    observationModel streamFirst, countText streamFirst.usage.input,
    countText streamFirst.usage.output, countText streamFirst.usage.totalReported,
    countText streamFirst.usage.cacheRead, countText streamFirst.usage.reasoning,
    toString streamFirst.sseEvents, toString streamFirst.trailingUsage,
    openText3, String.intercalate "," log.events.toList ]
  let entries := payloadMarkerEntries input
  let detectedText := rendered ++ "\n" ++ emittedText
  emitBool failures "hook_records_payload_absent" (markerAbsence entries detectedText)
  emitBool failures "hook_records_marker_controls" (markerControls entries)
  let benignValues := [
    "deepseek-synthetic", "chatCompletions", "stream", "finite", "owner", "client",
    "completed", "refused", "deepseek-chat" ]
  emitBool failures "hook_benign_control_present"
    (benignValues.all fun value => containsSubstr rendered value)
  let declaredAttemptFields := [
    "provider", "operation", "mode", "usageRole", "deploymentId", "parent" ]
  let declaredObservationFields := [
    "provider", "operation", "requestedModel", "deploymentId", "observedModel",
    "usageRole", "outcome", "usage", "cost", "sseEvents", "trailingUsage",
    "responseBytes" ]
  let forbiddenFields := [
    "body", "header", "url", "credential", "message", "content", "nativeHeaders" ]
  let (afacts0, _) := attemptStartAt log 0
  let factsRepr := reprStr afacts0
  let observationRepr := reprStr finiteFirst
  let payloadFreeFields :=
    declaredAttemptFields.all (fun field => containsSubstr factsRepr field) &&
    declaredObservationFields.all (fun field => containsSubstr observationRepr field) &&
    forbiddenFields.all (fun field =>
      !containsSubstr factsRepr field && !containsSubstr observationRepr field)
  emitBool failures "payload_free_fields" payloadFreeFields

def identicalInspect
    (first second : Except ExchangeError
      (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
        Llm.Lifecycle.Observation × Nat)) : Bool :=
  match first, second with
  | .ok (h1, b1, o11, o12, c1), .ok (h2, b2, o21, o22, c2) =>
      h1 == h2 && b1 == b2 && o11 == o21 && o12 == o22 && c1 == c2
  | .error e1, .error e2 => e1 == e2
  | _, _ => false

def runHookedInspect (input : CheckInput) (executor : LeanIn.Runtime.Executor 256)
    (flags : ThrowFlags) (request : Llm.Request.RequestInput) :
    LeanIn.Task.Async (HookRecorder × Except ExchangeError
      (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
        Llm.Lifecycle.Observation × Nat) × Nat) := do
  let rec ← LeanIn.Task.Async.ofIO newHookRecorder
  let client ← LeanIn.Task.Async.ofIO
    (buildClientWith input executor (some (throwingHooks rec flags)) {})
  let lookupsBefore ← LeanIn.Task.Async.ofIO input.lookups.get
  let result ← inspect client request
  let lookupsAfter ← LeanIn.Task.Async.ofIO input.lookups.get
  pure (rec, result, lookupsAfter - lookupsBefore)

def runNoopInspect (input : CheckInput) (executor : LeanIn.Runtime.Executor 256)
    (request : Llm.Request.RequestInput) :
    LeanIn.Task.Async (Except ExchangeError
      (ResponseHead × ByteArray × Llm.Lifecycle.Observation ×
        Llm.Lifecycle.Observation × Nat) × Nat) := do
  let client ← LeanIn.Task.Async.ofIO
    (buildClientWith input executor (some Llm.Instrumentation.Hooks.noop) {})
  let lookupsBefore ← LeanIn.Task.Async.ofIO input.lookups.get
  let result ← inspect client request
  let lookupsAfter ← LeanIn.Task.Async.ofIO input.lookups.get
  pure (result, lookupsAfter - lookupsBefore)

def runRecordContainment (input : CheckInput) (executor : LeanIn.Runtime.Executor 256)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let (controlFinite, controlFiniteLookups) ←
    runNoopInspect input executor (requestInput input.finiteRequest)
  let (recIS, resIS, lookupsIS) ←
    runHookedInspect input executor { ingressStart := true }
      (requestInput input.finiteRequest)
  let (recAS, resAS, lookupsAS) ←
    runHookedInspect input executor { attemptStart := true }
      (requestInput input.finiteRequest)
  let (recIE, resIE, lookupsIE) ←
    runHookedInspect input executor { ingressEnd := true }
      (requestInput input.finiteRequest)
  let (recAE, resAE, lookupsAE) ←
    runHookedInspect input executor { attemptEnd := true }
      (requestInput input.finiteRequest)
  let (recAll, resAll, lookupsAll) ←
    runHookedInspect input executor
      { ingressStart := true, ingressEnd := true,
        attemptStart := true, attemptEnd := true }
      (requestInput input.finiteRequest)
  let (recStream, resStream, lookupsStream) ←
    runHookedInspect input executor { ingressStart := true, attemptEnd := true }
      (requestInput input.streamRequest)
  let (controlStream, controlStreamLookups) ←
    runNoopInspect input executor (requestInput input.streamRequest)
  let controlFiniteObs := inspectFirst syntheticObservation controlFinite
  let controlStreamObs := inspectFirst syntheticObservation controlStream
  let obsIS := inspectFirst syntheticObservation resIS
  let obsAS := inspectFirst syntheticObservation resAS
  let obsIE := inspectFirst syntheticObservation resIE
  let obsAE := inspectFirst syntheticObservation resAE
  let obsAll := inspectFirst syntheticObservation resAll
  let obsStream := inspectFirst syntheticObservation resStream
  emitExpect failures "control_finite_outcome"
    (outcomeText controlFiniteObs.outcome) "success"
  quiet failures "control finite outcome exact"
    (controlFiniteObs.outcome == .success)
  emitBool failures "control_finite_body_match"
    (inspectBody controlFinite == input.finiteResponse)
  emitExpect failures "control_finite_cleanup_count"
    (toString (inspectCleanup controlFinite)) "1"
  emitExpect failures "control_stream_outcome"
    (outcomeText controlStreamObs.outcome) "success"
  quiet failures "control stream outcome exact"
    (controlStreamObs.outcome == .success)
  emitBool failures "control_stream_body_match"
    (inspectBody controlStream == input.streamResponse)
  emitExpect failures "control_stream_cleanup_count"
    (toString (inspectCleanup controlStream)) "1"
  let rawRec ← LeanIn.Task.Async.ofIO newHookRecorder
  let rawHooks := throwingHooks rawRec
    { ingressStart := true, ingressEnd := true,
      attemptStart := true, attemptEnd := true }
  let rawIS ← LeanIn.Task.Async.ofIO
    (caughtErrorMessage? (rawHooks.ingressStart ({ surface := .client })))
  let rawIE ← LeanIn.Task.Async.ofIO
    (caughtErrorMessage? (rawHooks.ingressEnd Llm.Instrumentation.IngressHandle.none
      ({ outcome := .completed, mode := none } : Llm.Instrumentation.IngressEndFacts)))
  let rawAS ← LeanIn.Task.Async.ofIO
    (caughtErrorMessage? (rawHooks.attemptStart defaultAttemptFacts))
  let rawAE ← LeanIn.Task.Async.ofIO
    (caughtErrorMessage? (rawHooks.attemptEnd Llm.Instrumentation.AttemptHandle.none
      controlFiniteObs))
  let rawOk :=
    (match rawIS with
     | some message => containsSubstr message secretIngressStartMarker
     | none => false) &&
    (match rawIE with
     | some message => containsSubstr message secretIngressEndMarker
     | none => false) &&
    (match rawAS with
     | some message => containsSubstr message secretAttemptStartMarker
     | none => false) &&
    (match rawAE with
     | some message => containsSubstr message secretAttemptEndMarker
     | none => false)
  emitBool failures "raw_controls_throw" rawOk
  emitBool failures "throw_is_identical" (identicalInspect resIS controlFinite)
  emitBool failures "throw_as_identical" (identicalInspect resAS controlFinite)
  emitBool failures "throw_ie_identical" (identicalInspect resIE controlFinite)
  emitBool failures "throw_ae_identical" (identicalInspect resAE controlFinite)
  emitBool failures "throw_all_identical" (identicalInspect resAll controlFinite)
  emitBool failures "throw_stream_identical" (identicalInspect resStream controlStream)
  let lookupDeltas := [
    controlFiniteLookups, lookupsIS, lookupsAS, lookupsIE, lookupsAE,
    lookupsAll, lookupsStream, controlStreamLookups ]
  emitBool failures "all_lookup_deltas_one" (lookupDeltas.all (· == 1))
  emitExpect failures "credential_lookup_count"
    (toString (← LeanIn.Task.Async.ofIO input.lookups.get)) "8"
  let logIS ← LeanIn.Task.Async.ofIO recIS.log.get
  let logAS ← LeanIn.Task.Async.ofIO recAS.log.get
  let logIE ← LeanIn.Task.Async.ofIO recIE.log.get
  let logAE ← LeanIn.Task.Async.ofIO recAE.log.get
  let logAll ← LeanIn.Task.Async.ofIO recAll.log.get
  let logStream ← LeanIn.Task.Async.ofIO recStream.log.get
  let rawLog ← LeanIn.Task.Async.ofIO rawRec.log.get
  let (isIEH, isIEF) := ingressEndAt logIS 0
  let (_, isASH) := attemptStartAt logIS 0
  let (isAEH, isAEO) := attemptEndAt logIS 0
  let throwISOk :=
    logIS.ingressStarts.size == 1 && logIS.ingressEnds.size == 1 &&
    logIS.attemptStarts.size == 1 && logIS.attemptEnds.size == 1 &&
    isIEH == Llm.Instrumentation.IngressHandle.none && isIEH.token? == none &&
    isIEF.outcome == .completed && isIEF.mode == some .finite &&
    isAEH == isASH && isAEO == obsIS &&
    logIS.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"]
  emitBool failures "throw_is_hooks_ok" throwISOk
  let (_, asISH) := ingressStartAt logAS 0
  let (asIEH, asIEF) := ingressEndAt logAS 0
  let (asAEH, asAEO) := attemptEndAt logAS 0
  let throwASOk :=
    logAS.ingressStarts.size == 1 && logAS.ingressEnds.size == 1 &&
    logAS.attemptStarts.size == 1 && logAS.attemptEnds.size == 1 &&
    asAEH == Llm.Instrumentation.AttemptHandle.none && asAEH.token? == none &&
    asAEO == obsAS &&
    asIEH == asISH && asIEF.outcome == .completed && asIEF.mode == some .finite &&
    logAS.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"]
  emitBool failures "throw_as_hooks_ok" throwASOk
  let (_, ieISH) := ingressStartAt logIE 0
  let (ieIEH, ieIEF) := ingressEndAt logIE 0
  let (_, ieASH) := attemptStartAt logIE 0
  let (ieAEH, ieAEO) := attemptEndAt logIE 0
  let throwIEOk :=
    logIE.ingressStarts.size == 1 && logIE.ingressEnds.size == 1 &&
    logIE.attemptStarts.size == 1 && logIE.attemptEnds.size == 1 &&
    ieIEH == ieISH && ieIEF.outcome == .completed && ieIEF.mode == some .finite &&
    ieAEH == ieASH && ieAEO == obsIE &&
    logIE.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"]
  emitBool failures "throw_ie_hooks_ok" throwIEOk
  let (_, aeISH) := ingressStartAt logAE 0
  let (aeIEH, aeIEF) := ingressEndAt logAE 0
  let (_, aeASH) := attemptStartAt logAE 0
  let (aeAEH, aeAEO) := attemptEndAt logAE 0
  let throwAEOk :=
    logAE.ingressStarts.size == 1 && logAE.ingressEnds.size == 1 &&
    logAE.attemptStarts.size == 1 && logAE.attemptEnds.size == 1 &&
    aeIEH == aeISH && aeIEF.outcome == .completed && aeIEF.mode == some .finite &&
    aeAEH == aeASH && aeAEO == obsAE &&
    logAE.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"]
  emitBool failures "throw_ae_hooks_ok" throwAEOk
  let (allIEH, allIEF) := ingressEndAt logAll 0
  let (allAEH, allAEO) := attemptEndAt logAll 0
  let throwAllOk :=
    logAll.ingressStarts.size == 1 && logAll.ingressEnds.size == 1 &&
    logAll.attemptStarts.size == 1 && logAll.attemptEnds.size == 1 &&
    allIEH == Llm.Instrumentation.IngressHandle.none && allIEH.token? == none &&
    allAEH == Llm.Instrumentation.AttemptHandle.none && allAEH.token? == none &&
    allIEF.outcome == .completed && allIEF.mode == some .finite &&
    allAEO == obsAll &&
    logAll.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"]
  emitBool failures "throw_all_hooks_ok" throwAllOk
  let (streamIEH, streamIEF) := ingressEndAt logStream 0
  let (_, streamASH) := attemptStartAt logStream 0
  let (streamAEH, streamAEO) := attemptEndAt logStream 0
  let throwStreamOk :=
    logStream.ingressStarts.size == 1 && logStream.ingressEnds.size == 1 &&
    logStream.attemptStarts.size == 1 && logStream.attemptEnds.size == 1 &&
    streamIEH == Llm.Instrumentation.IngressHandle.none &&
    streamIEH.token? == none &&
    streamIEF.outcome == .completed && streamIEF.mode == some .stream &&
    streamAEH == streamASH && streamAEO == obsStream &&
    logStream.events.toList ==
      ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"]
  emitBool failures "throw_stream_hooks_ok" throwStreamOk
  let rendered := String.intercalate "\n" (
    rawLog.rendered.toList ++ logIS.rendered.toList ++ logAS.rendered.toList ++
    logIE.rendered.toList ++ logAE.rendered.toList ++ logAll.rendered.toList ++
    logStream.rendered.toList)
  let emittedText := String.intercalate "\n" [
    outcomeText controlFiniteObs.outcome, outcomeText controlStreamObs.outcome,
    toString controlFiniteObs.sseEvents, toString controlStreamObs.sseEvents,
    outcomeText obsIS.outcome, outcomeText obsAS.outcome, outcomeText obsIE.outcome,
    outcomeText obsAE.outcome, outcomeText obsAll.outcome, outcomeText obsStream.outcome ]
  let entries := payloadMarkerEntries input
  let detectedText := rendered ++ "\n" ++ emittedText
  emitBool failures "hook_records_payload_absent" (markerAbsence entries detectedText)
  emitBool failures "hook_records_marker_controls" (markerControls entries)
  emitBool failures "hook_benign_control_present"
    (containsSubstr rendered "deepseek-synthetic")

def runRecordNoopParity (input : CheckInput) (executor : LeanIn.Runtime.Executor 256)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let defaultClient ← LeanIn.Task.Async.ofIO (buildClientWith input executor none {})
  let noopClient ← LeanIn.Task.Async.ofIO
    (buildClientWith input executor (some Llm.Instrumentation.Hooks.noop) {})
  let lookups0 ← LeanIn.Task.Async.ofIO input.lookups.get
  let defaultFinite ← inspect defaultClient (requestInput input.finiteRequest)
  let lookups1 ← LeanIn.Task.Async.ofIO input.lookups.get
  let explicitFinite ← inspect noopClient (requestInput input.finiteRequest)
  let lookups2 ← LeanIn.Task.Async.ofIO input.lookups.get
  let defaultStream ← inspect defaultClient (requestInput input.streamRequest)
  let lookups3 ← LeanIn.Task.Async.ofIO input.lookups.get
  let explicitStream ← inspect noopClient (requestInput input.streamRequest)
  let lookups4 ← LeanIn.Task.Async.ofIO input.lookups.get
  let lookupOne :=
    lookups1 - lookups0 == 1 && lookups2 - lookups1 == 1 &&
    lookups3 - lookups2 == 1 && lookups4 - lookups3 == 1 && lookups4 == 4
  emitBool failures "lookup_per_exchange_one" lookupOne
  emitExpect failures "credential_lookup_count" (toString lookups4) "4"
  let df := inspectFirst syntheticObservation defaultFinite
  let df2 := inspectSecond syntheticObservation defaultFinite
  emitExpect failures "default_finite_head_status"
    (toString (inspectHeadStatus defaultFinite)) "200"
  emitBool failures "default_finite_body_match"
    (inspectBody defaultFinite == input.finiteResponse)
  emitExpect failures "default_finite_outcome" (outcomeText df.outcome) "success"
  quiet failures "default finite outcome exact" (df.outcome == .success)
  emitExpect failures "default_finite_observed_model"
    (observationModel df) "deepseek-chat"
  emitExpect failures "default_finite_usage_availability"
    (availabilityText df.usage.availability) "complete"
  emitExpect failures "default_finite_usage_input" (countText df.usage.input) "10"
  emitExpect failures "default_finite_usage_output" (countText df.usage.output) "5"
  emitExpect failures "default_finite_usage_total" (countText df.usage.totalReported) "15"
  emitExpect failures "default_finite_usage_cache_read" (countText df.usage.cacheRead) "4"
  emitExpect failures "default_finite_usage_reasoning" (countText df.usage.reasoning) "2"
  emitExpect failures "default_finite_sse_events" (toString df.sseEvents) "0"
  emitExpect failures "default_finite_trailing_usage" (toString df.trailingUsage) "false"
  emitExpect failures "default_finite_terminal_observations"
    (toString (distinctObservations df df2)) "1"
  emit "default_finite_result_calls" "2"
  emitExpect failures "default_finite_cleanup_count"
    (toString (inspectCleanup defaultFinite)) "1"
  let ef := inspectFirst syntheticObservation explicitFinite
  emitExpect failures "explicit_finite_head_status"
    (toString (inspectHeadStatus explicitFinite)) "200"
  emitBool failures "explicit_finite_body_match"
    (inspectBody explicitFinite == input.finiteResponse)
  emitExpect failures "explicit_finite_outcome" (outcomeText ef.outcome) "success"
  emitExpect failures "explicit_finite_cleanup_count"
    (toString (inspectCleanup explicitFinite)) "1"
  emitBool failures "finite_results_identical" (identicalInspect defaultFinite explicitFinite)
  let ds := inspectFirst syntheticObservation defaultStream
  let ds2 := inspectSecond syntheticObservation defaultStream
  emitExpect failures "default_stream_head_status"
    (toString (inspectHeadStatus defaultStream)) "200"
  emitBool failures "default_stream_body_match"
    (inspectBody defaultStream == input.streamResponse)
  emitExpect failures "default_stream_outcome" (outcomeText ds.outcome) "success"
  quiet failures "default stream outcome exact" (ds.outcome == .success)
  emitExpect failures "default_stream_observed_model"
    (observationModel ds) "deepseek-chat"
  emitExpect failures "default_stream_usage_availability"
    (availabilityText ds.usage.availability) "complete"
  emitExpect failures "default_stream_usage_input" (countText ds.usage.input) "11"
  emitExpect failures "default_stream_usage_output" (countText ds.usage.output) "7"
  emitExpect failures "default_stream_usage_total" (countText ds.usage.totalReported) "18"
  emitExpect failures "default_stream_usage_cache_read" (countText ds.usage.cacheRead) "3"
  emitExpect failures "default_stream_usage_reasoning" (countText ds.usage.reasoning) "2"
  emitExpect failures "default_stream_sse_events" (toString ds.sseEvents) "3"
  emitExpect failures "default_stream_trailing_usage" (toString ds.trailingUsage) "true"
  emitExpect failures "default_stream_terminal_observations"
    (toString (distinctObservations ds ds2)) "1"
  emit "default_stream_result_calls" "2"
  emitExpect failures "default_stream_cleanup_count"
    (toString (inspectCleanup defaultStream)) "1"
  let es := inspectFirst syntheticObservation explicitStream
  emitExpect failures "explicit_stream_head_status"
    (toString (inspectHeadStatus explicitStream)) "200"
  emitBool failures "explicit_stream_body_match"
    (inspectBody explicitStream == input.streamResponse)
  emitExpect failures "explicit_stream_outcome" (outcomeText es.outcome) "success"
  emitExpect failures "explicit_stream_cleanup_count"
    (toString (inspectCleanup explicitStream)) "1"
  emitBool failures "stream_results_identical"
    (identicalInspect defaultStream explicitStream)

end Scenario

def readBytes (path : String) : IO ByteArray :=
  IO.FS.readBinFile path

def isRecordingScenario (scenario : String) : Bool :=
  match scenario with
  | "record-finite" | "record-stream" | "record-cancel-opening"
  | "record-early-scope-exit" | "record-deadline" | "record-tls-failure"
  | "record-malformed-failure" | "record-limit-breach"
  | "record-refused-predispatch" | "record-parent-ingress"
  | "record-concurrent" | "record-payload-free"
  | "record-containment" | "record-noop-parity" => true
  | _ => false

def runScenario (input : CheckInput) : IO UInt32 := do
  match makeRegistry input.port with
  | .error error =>
      IO.eprintln s!"deployment registry refused: {reprStr error}"
      pure 2
  | .ok deployments =>
      let hooks ← LeanIn.Runtime.Hooks.new
      let clock := LeanIn.Runtime.Clock.live hooks
      let rec ← Scenario.newHookRecorder
      let lifecycleHooks :=
        if isRecordingScenario input.scenario then Scenario.recordingHooks rec
        else Llm.Instrumentation.Hooks.noop
      let config : ClientConfig := {
        deployments := deployments
        requestLimits := {}
        streamLimits :=
          if input.scenario == "stream-pending-limit-exact-plus-one" ||
              input.scenario == "stream-pending-limit-crossing-chunk" then
            { maxPendingEventBytes := pendingStreamLimit }
          else if input.scenario == "stream-observation-cap" ||
              input.scenario == "record-limit-breach" then
            { maxResponseBytes := some observationCapLimit }
          else {}
        finiteMaxResponseBytes :=
          if input.scenario == "finite-limit" then 32 else 1048576
        maxResponseBytes := 1048576
        credentialStore := makeStore input.scenario input.lookups
        hooks := hooks
        lifecycleHooks := lifecycleHooks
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
        | "stream-pending-limit-exact-plus-one" =>
            Scenario.runPendingLimitExactPlusOneScenario client input failures
        | "stream-pending-limit-crossing-chunk" =>
            Scenario.runPendingLimitCrossingChunkScenario client input failures
        | "stream-observation-cap" =>
            Scenario.runStreamObservationCapScenario client input failures
        | "record-finite" =>
            Scenario.runRecordFinite client input rec failures
        | "record-stream" =>
            Scenario.runRecordStream client input rec failures
        | "record-cancel-opening" =>
            Scenario.runRecordCancelOpening client input rec clock failures
        | "record-early-scope-exit" =>
            Scenario.runRecordEarlyScopeExit client input rec failures
        | "record-deadline" =>
            Scenario.runRecordDeadline client input rec failures
        | "record-tls-failure" =>
            Scenario.runRecordTlsFailure client input rec failures
        | "record-malformed-failure" =>
            Scenario.runRecordMalformedFailure client input rec failures
        | "record-limit-breach" =>
            Scenario.runRecordLimitBreach client input rec failures
        | "record-refused-predispatch" =>
            Scenario.runRecordRefusedPredispatch client input rec failures
        | "record-parent-ingress" =>
            Scenario.runRecordParentIngress client input rec failures
        | "record-concurrent" =>
            Scenario.runRecordConcurrent client input rec failures
        | "record-payload-free" =>
            Scenario.runRecordPayloadFree client input rec failures
        | "record-containment" =>
            Scenario.runRecordContainment input executor failures
        | "record-noop-parity" =>
            Scenario.runRecordNoopParity input executor failures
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
