/-
  Behavior check for the direct LeanIn client (`client-check`), covering DeepSeek Chat
  Completions, OpenAI Chat Completions and OpenAI Responses exchanges.

  A LeanIn program with no HTTP server drives the public `LlmClientLeanin.Client` and
  `ExchangeHandle` boundary against a scripted loopback TLS stub. It constructs a synthetic
  deployment registry (origin `https://127.0.0.1:<port>`) with `deepseek-synthetic`
  (requested model `deepseek-chat`, optional `apiVersion`), `openai-synthetic` (requested
  model `gpt-synthetic-chat`) and `openai-responses-synthetic` (requested model
  `gpt-synthetic-responses`, operation `.responses`) entries, usage role `.owner`, and provider
  credential stores that count lookups and return synthetic `sk-synthetic-client-test` or
  `sk-synthetic-openai-client-test` values. Structured observations are printed as `name=value`
  lines; the process exits nonzero on any failed assertion.

  Usage: `client-check <scenario> <port> <caFile> <fixturesDir> <syncDir>`
-/
import LlmClientLeanin
import Llm
import Llm.Deployment
import Llm.DeepSeek
import Llm.DeepSeek.Plan
import Llm.OpenAI
import Llm.Lifecycle
import Llm.Limits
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

def responsesObservationCapLimit : Nat := 160

def responsesPendingEventLimit : Nat := 160

def responsesPendingAcceptedBytes : Nat := 318

def operationText : Llm.Deployment.Operation → String
  | .chatCompletions => "chatCompletions"
  | .responses => "responses"
  | .messages => "messages"

def streamUsageEventText : String :=
  "data: {\"model\":\"deepseek-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":7,\"total_tokens\":18}}\n\n"

def streamExactPendingText : String :=
  "data: " ++ String.ofList (List.replicate (pendingStreamLimit - 6) 'x')

def hardBreachValidPrefix : ByteArray :=
  streamUsageEventText.toUTF8 ++ streamExactPendingText.toUTF8

def observationPendingText : String := "data: 1234567"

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

def openAIRequestInput (body : ByteArray) : Llm.Request.RequestInput :=
  {
    provider := Llm.Deployment.ProviderId.openAI
    operation := .chatCompletions
    body := body
    nativeHeaders := []
  }

def openAIResponsesRequestInput (body : ByteArray) : Llm.Request.RequestInput :=
  {
    provider := Llm.Deployment.ProviderId.openAI
    operation := .responses
    body := body
    nativeHeaders := []
  }

def makeOpenAIStore (scenario : String) (lookups : IO.Ref Nat) :
    Llm.Deployment.CredentialRef → IO (Except CredentialError Llm.OpenAI.Credential) :=
  fun _ => do
    let current ← lookups.get
    let attempt := current + 1
    lookups.set attempt
    if scenario == "openai-credential-refusal" ||
        scenario == "openai-responses-credential-refusal" then
      if attempt == 1 then pure (.error .missing) else pure (.error .refused)
    else
      match Llm.OpenAI.Credential.ofSecret "sk-synthetic-openai-client-test" with
      | .ok credential => pure (.ok credential)
      | .error _ => pure (.error .refused)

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
  openAIFiniteRequest : ByteArray
  openAIStreamRequest : ByteArray
  openAIFiniteResponse : ByteArray
  openAIStreamResponse : ByteArray
  openAIFiniteNoUsageResponse : ByteArray
  openAIFiniteToolCallResponse : ByteArray
  openAIFiniteErrorObjectResponse : ByteArray
  openAIFiniteEmptyObjectResponse : ByteArray
  openAIFiniteInvalidResponse : ByteArray
  openAIErrorResponse : ByteArray
  openAIStreamToolUsageResponse : ByteArray
  openAIStreamErrorResponse : ByteArray
  openAIRoutingOverrideRequest : ByteArray
  openAIUnknownModelRequest : ByteArray
  openAIResponsesFiniteRequest : ByteArray
  openAIResponsesStreamRequest : ByteArray
  openAIResponsesUnknownModelRequest : ByteArray
  openAIResponsesRoutingOverrideRequest : ByteArray
  openAIResponsesFiniteResponse : ByteArray
  openAIResponsesFiniteNoUsageResponse : ByteArray
  openAIResponsesFiniteToolCallResponse : ByteArray
  openAIResponsesFiniteErrorObjectResponse : ByteArray
  openAIResponsesFiniteEmptyObjectResponse : ByteArray
  openAIResponsesFiniteInvalidResponse : ByteArray
  openAIResponsesErrorResponse : ByteArray
  openAIResponsesStreamUsageResponse : ByteArray
  openAIResponsesStreamToolUsageResponse : ByteArray
  openAIResponsesStreamErrorResponse : ByteArray
  openAIResponsesStreamNoTerminalResponse : ByteArray
  openAIResponsesStreamObservationCapResponse : ByteArray
  openAIResponsesStreamPendingLimitResponse : ByteArray
  lookups : IO.Ref Nat
  openAILookups : IO.Ref Nat

def isOpenAIResponsesScenario (input : CheckInput) : Bool :=
  input.scenario.startsWith "openai-responses-"

def isOpenAIScenario (input : CheckInput) : Bool :=
  !isOpenAIResponsesScenario input && input.scenario.startsWith "openai-"

def usesOpenAICredentialStore (input : CheckInput) : Bool :=
  isOpenAIScenario input || isOpenAIResponsesScenario input

private def emitResponsesObservationIdentity (input : CheckInput)
    (observation : Llm.Lifecycle.Observation) : LeanIn.Task.Async Unit := do
  if isOpenAIResponsesScenario input then
    emit "observation_provider" observation.provider.value
    emit "observation_operation" (operationText observation.operation)
    emit "requested_model" observation.requestedModel

def scenarioRequestInput (input : CheckInput) (body : ByteArray) :
    Llm.Request.RequestInput :=
  if isOpenAIResponsesScenario input then
    openAIResponsesRequestInput body
  else if isOpenAIScenario input then
    openAIRequestInput body
  else
    requestInput body

def scenarioFiniteRequest (input : CheckInput) : ByteArray :=
  if isOpenAIResponsesScenario input then input.openAIResponsesFiniteRequest
  else if isOpenAIScenario input then input.openAIFiniteRequest
  else input.finiteRequest

def scenarioStreamRequest (input : CheckInput) : ByteArray :=
  if isOpenAIResponsesScenario input then input.openAIResponsesStreamRequest
  else if isOpenAIScenario input then input.openAIStreamRequest
  else input.streamRequest

def scenarioFiniteResponse (input : CheckInput) : ByteArray :=
  if isOpenAIResponsesScenario input then input.openAIResponsesFiniteResponse
  else if isOpenAIScenario input then input.openAIFiniteResponse
  else input.finiteResponse

def scenarioStreamResponse (input : CheckInput) : ByteArray :=
  if isOpenAIResponsesScenario input then input.openAIResponsesStreamUsageResponse
  else if isOpenAIScenario input then input.openAIStreamResponse
  else input.streamResponse

def scenarioErrorResponse (input : CheckInput) : ByteArray :=
  if isOpenAIResponsesScenario input then input.openAIResponsesErrorResponse
  else if isOpenAIScenario input then input.openAIErrorResponse
  else input.errorResponse

def credentialLookupCount (input : CheckInput) : LeanIn.Task.Async Nat :=
  if usesOpenAICredentialStore input then
    LeanIn.Task.Async.ofIO input.openAILookups.get
  else
    LeanIn.Task.Async.ofIO input.lookups.get

def deepSeekCredentialLookupCount (input : CheckInput) : LeanIn.Task.Async Nat :=
  LeanIn.Task.Async.ofIO input.lookups.get

def emitCredentialLookupCount (input : CheckInput) : LeanIn.Task.Async Unit := do
  let count ← credentialLookupCount input
  emit "credential_lookup_count" (toString count)
  if usesOpenAICredentialStore input then
    let deepSeekCount ← deepSeekCredentialLookupCount input
    emit "deepseek_credential_lookup_count" (toString deepSeekCount)

def assertCredentialLookupCount (input : CheckInput)
    (failures : IO.Ref (Array String)) (label : String) (expected : Nat) :
    LeanIn.Task.Async Unit := do
  let labelPrefix := if label.isEmpty then "" else label ++ " "
  let count ← credentialLookupCount input
  expect failures s!"{labelPrefix}credential_lookup_count={expected}" (count == expected)
  if usesOpenAICredentialStore input then
    let deepSeekCount ← deepSeekCredentialLookupCount input
    expect failures s!"{labelPrefix}deepseek_credential_lookup_count=0"
      (deepSeekCount == 0)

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

def markerEntriesForInput (port : Nat) (input : CheckInput) :
    List (String × String × String) :=
  if isOpenAIResponsesScenario input then
    let requestText := (String.fromUTF8? input.openAIResponsesFiniteRequest).getD ""
    let responseText := (String.fromUTF8? input.openAIResponsesFiniteResponse).getD ""
    let url := s!"https://127.0.0.1:{port}"
    [
      ("url", url, url),
      ("secret", "sk-synthetic-openai-client-test",
        "Authorization: Bearer sk-synthetic-openai-client-test"),
      ("request_body", "Synthetic OpenAI Responses client request.", requestText),
      ("response_payload", "resp_syn_openai_responses_finite_1", responseText),
      ("provider_prose", "Synthetic OpenAI Responses finite answer.", responseText)
    ]
  else if isOpenAIScenario input then
    let requestText := (String.fromUTF8? input.openAIFiniteRequest).getD ""
    let responseText := (String.fromUTF8? input.openAIFiniteResponse).getD ""
    let url := s!"https://127.0.0.1:{port}"
    [
      ("url", url, url),
      ("secret", "sk-synthetic-openai-client-test",
        "Authorization: Bearer sk-synthetic-openai-client-test"),
      ("request_body", "Synthetic OpenAI finite client request.", requestText),
      ("response_payload", "chatcmpl-syn-openai-finite-1", responseText),
      ("provider_prose", "Synthetic OpenAI finite answer.", responseText)
    ]
  else
    baseMarkerEntries port input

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
  let openaiId ← Llm.Deployment.DeploymentId.ofString "openai-synthetic"
  let openaiCredentialRef ← Llm.Deployment.CredentialRef.ofString "synthetic-openai-client"
  let openaiDeployment : Llm.Deployment.Deployment := {
    id := openaiId
    provider := Llm.Deployment.ProviderId.openAI
    operation := .chatCompletions
    requestedModel := "gpt-synthetic-chat"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := openaiCredentialRef
    usageRole := .owner }
  let openAIResponsesId ← Llm.Deployment.DeploymentId.ofString
    "openai-responses-synthetic"
  let openAIResponsesCredentialRef ← Llm.Deployment.CredentialRef.ofString
    "synthetic-openai-responses-client"
  let openAIResponsesDeployment : Llm.Deployment.Deployment := {
    id := openAIResponsesId
    provider := Llm.Deployment.ProviderId.openAI
    operation := .responses
    requestedModel := "gpt-synthetic-responses"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := openAIResponsesCredentialRef
    usageRole := .owner }
  Llm.Deployment.DeploymentRegistry.ofList
    [deployment, openaiDeployment, openAIResponsesDeployment]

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
  match ← Client.openExchange client
      (scenarioRequestInput input (scenarioFiniteRequest input)) with
  | .error error =>
      emit "head_result" ("openError:" ++ exchangeErrorText error)
      noteFailure failures s!"tls exchange open error: {reprStr error}"
  | .ok handle =>
      let headResult ← ExchangeHandle.head handle
      let first ← ExchangeHandle.result handle
      let second ← ExchangeHandle.result handle
      let cleanup ← ExchangeHandle.cleanupCount handle
      emitResponsesObservationIdentity input first
      emit "head_result" (headResultText headResult)
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emitCredentialLookupCount input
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
      assertCredentialLookupCount input failures "" 1

def runCancelOpeningScenario (client : Client 256) (input : CheckInput)
    (clock : LeanIn.Runtime.Clock) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  match ← Client.openExchange client
      (scenarioRequestInput input (scenarioFiniteRequest input)) with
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
      emitResponsesObservationIdentity input first
      emit "cancel_calls" "2"
      emit "head_result" (headResultText headResult)
      emit "next_result" (nextResultText nextResult)
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "cleanup_count_repeat" (toString cleanupAgain)
      emitCredentialLookupCount input
      quiet failures "cancel-opening head error cancelled"
        (match headResult with | .error .cancelled => true | _ => false)
      quiet failures "cancel-opening next error cancelled"
        (match nextResult with | .error .cancelled => true | _ => false)
      quiet failures "cancel-opening observation cancelled" (first.outcome == .cancelled)
      quiet failures "cancel-opening terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "cancel-opening cleanup_count=1" (cleanup == 1)
      quiet failures "cancel-opening cleanup_count_repeat=1" (cleanupAgain == 1)
      assertCredentialLookupCount input failures "cancel-opening" 1

def runCancelPendingHeadScenario (client : Client 256) (input : CheckInput)
    (clock : LeanIn.Runtime.Clock) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  match ← Client.openExchange client
      (scenarioRequestInput input (scenarioStreamRequest input)) with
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
      emitResponsesObservationIdentity input first
      emit "cancel_calls" "2"
      emit "head_result" (headResultText headResult)
      emit "next_result" (nextResultText nextResult)
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emitCredentialLookupCount input
      quiet failures "cancel-pending-head head error cancelled"
        (match headResult with | .error .cancelled => true | _ => false)
      quiet failures "cancel-pending-head next error cancelled"
        (match nextResult with | .error .cancelled => true | _ => false)
      quiet failures "cancel-pending-head observation cancelled" (first.outcome == .cancelled)
      quiet failures "cancel-pending-head terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "cancel-pending-head cleanup_count=1" (cleanup == 1)
      assertCredentialLookupCount input failures "cancel-pending-head" 1

def runEarlyScopeExitScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let handleRef ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option ExchangeHandle))
  let headRef ← LeanIn.Task.Async.ofIO (IO.mkRef ("" : String))
  let nextRef ← LeanIn.Task.Async.ofIO (IO.mkRef ("" : String))
  let chunkRef ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option ByteArray))
  let callbackResult ← Client.withExchange client
      (scenarioRequestInput input (scenarioStreamRequest input)) {}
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
    | some bytes => prefixMatch (scenarioStreamResponse input) bytes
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
      emitResponsesObservationIdentity input first
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emitCredentialLookupCount input
      quiet failures "early-scope-exit observation cancelled" (first.outcome == .cancelled)
      quiet failures "early-scope-exit terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "early-scope-exit cleanup_count=1" (cleanup == 1)
      assertCredentialLookupCount input failures "early-scope-exit" 1

def runDeadlineRaceScenario (client : Client 256) (input : CheckInput)
    (clock : LeanIn.Runtime.Clock) (failures : IO.Ref (Array String)) :
    LeanIn.Task.Async Unit := do
  match ← Client.openExchange client
      (scenarioRequestInput input (scenarioFiniteRequest input))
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
      emitResponsesObservationIdentity input first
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
  match ← Client.openExchange client
      (scenarioRequestInput input (scenarioFiniteRequest input))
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
              emit "control_body_match" (toString (body == scenarioFiniteResponse input))
              emit "control_observation_outcome" (outcomeText first.outcome)
              emit "control_later_outcome" (outcomeText later.outcome)
              emit "control_terminal_observations"
                (toString (distinctObservations first later))
              emit "control_cleanup_count" (toString cleanup)
              quiet failures "control head_status=200" (head.status == 200)
              quiet failures "control body match" (body == scenarioFiniteResponse input)
              quiet failures "control observation success"
                (first.outcome == .success)
              quiet failures "control later observation same"
                (later.outcome == .success && distinctObservations first later == 1)
              quiet failures "control cleanup_count=1" (cleanup == 1)
  emitCredentialLookupCount input
  assertCredentialLookupCount input failures "deadline" 2

def runOnePostScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← inspect client (scenarioRequestInput input (scenarioFiniteRequest input)) with
  | .error error =>
      noteFailure failures s!"one-post first exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emitResponsesObservationIdentity input first
      emit "head_status_1" (toString head.status)
      emit "body_match_1" (toString (body == scenarioErrorResponse input))
      emit "observation_outcome_1" (outcomeText first.outcome)
      emit "terminal_observations_1" (toString (distinctObservations first second))
      emit "cleanup_count_1" (toString cleanup)
      quiet failures "one-post first head_status=503" (head.status == 503)
      quiet failures "one-post first body matches error fixture"
        (body == scenarioErrorResponse input)
      quiet failures "one-post first outcome providerError:503"
        (first.outcome == .providerError (some 503) none)
      quiet failures "one-post first terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "one-post first cleanup_count=1" (cleanup == 1)
  match ← inspect client (scenarioRequestInput input (scenarioFiniteRequest input)) with
  | .error error =>
      noteFailure failures s!"one-post second exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      emit "head_status_2" (toString head.status)
      emit "body_match_2" (toString (body == scenarioErrorResponse input))
      emit "observation_outcome_2" (outcomeText first.outcome)
      emit "terminal_observations_2" (toString (distinctObservations first second))
      emit "cleanup_count_2" (toString cleanup)
      quiet failures "one-post second head_status=302" (head.status == 302)
      quiet failures "one-post second body matches error fixture"
        (body == scenarioErrorResponse input)
      quiet failures "one-post second outcome providerError:302"
        (first.outcome == .providerError (some 302) none)
      quiet failures "one-post second terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "one-post second cleanup_count=1" (cleanup == 1)
  emitCredentialLookupCount input
  assertCredentialLookupCount input failures "one-post" 2

def runCleanupOnceScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← Client.openExchange client
      (scenarioRequestInput input (scenarioStreamRequest input)) with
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
          let prefixOk := prefixMatch (scenarioStreamResponse input) chunk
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
      emitResponsesObservationIdentity input first
      emit "cancel_calls" "2"
      emit "observation_outcome" (outcomeText first.outcome)
      emit "terminal_observations" (toString (distinctObservations first second))
      emit "result_calls" "2"
      emit "cleanup_count" (toString cleanup)
      emit "cleanup_count_repeat" (toString cleanupAgain)
      emitCredentialLookupCount input
      quiet failures "cleanup-once observation cancelled" (first.outcome == .cancelled)
      quiet failures "cleanup-once terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "cleanup-once cleanup_count=1" (cleanup == 1)
      quiet failures "cleanup-once cleanup_count_repeat=1" (cleanupAgain == 1)
      assertCredentialLookupCount input failures "cleanup-once" 1

def runCredentialRefusalScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let inputValue := scenarioRequestInput input (scenarioFiniteRequest input)
  let firstResult ← Client.openExchange client inputValue
  let lookupsAfterFirst ← credentialLookupCount input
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
  let lookupsAfterSecond ← credentialLookupCount input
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
  if usesOpenAICredentialStore input then
    let deepSeekLookups ← deepSeekCredentialLookupCount input
    emit "deepseek_credential_lookup_count" (toString deepSeekLookups)
  quiet failures "credential-refusal credential_lookup_count=2"
    (lookupsAfterSecond == 2)
  if usesOpenAICredentialStore input then
    let deepSeekLookups ← deepSeekCredentialLookupCount input
    quiet failures "credential-refusal deepseek_credential_lookup_count=0"
      (deepSeekLookups == 0)
  let rendered :=
    (match firstResult with
     | .ok _ => ""
     | .error error => renderErrorText error) ++ "\n" ++
    (match secondResult with
     | .ok _ => ""
     | .error error => renderErrorText error)
  emitMarkerChecks failures rendered (markerEntriesForInput input.port input)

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

private def runObservationPendingRow
    (row : String) (requestNumber : Nat) (client : Client 256)
    (input : CheckInput) (clock : LeanIn.Runtime.Clock)
    (lookups : IO.Ref Nat) (expectedResponseBytes : Nat)
    (expectedTruncated : Bool) (split : Bool)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let full := observationPendingText.toUTF8
  let expectedPrefix := full.extract 0 12
  let expectedFirst8 := full.extract 0 8
  let expectedBreach := expectedPendingBreachRepr 13 12
  match ← Client.openExchange client (requestInput input.streamRequest)
      { deadlineMs := some 2000 } with
  | .error error =>
      emit s!"open_result_{row}" ("error:" ++ detailedExchangeErrorText error)
      noteFailure failures s!"{row} open error: {reprStr error}"
  | .ok handle =>
      emit s!"open_result_{row}" "ok:handle"
      match ← ExchangeHandle.head handle with
      | .error error =>
          emit s!"head_result_{row}" ("error:" ++ detailedExchangeErrorText error)
          noteFailure failures s!"{row} head error: {reprStr error}"
      | .ok head =>
          emit s!"head_status_{row}" (toString head.status)
          quiet failures s!"{row} head_status=200" (head.status == 200)
          let (preBytes, preError?) ←
            if split then
              readUntilLength handle 8 64 ByteArray.empty
            else
              pure (ByteArray.empty, (none : Option ExchangeError))
          if split then
            let preCleanup ← ExchangeHandle.cleanupCount handle
            emit s!"pre_breach_delivered_bytes_{row}" (toString preBytes.size)
            emit s!"pre_breach_prefix_match_{row}" (toString (preBytes == expectedFirst8))
            emit s!"pre_breach_next_error_{row}" (toString preError?.isSome)
            emit s!"live_after_chunk_{row}"
              (toString (preCleanup == 0 && preError?.isNone &&
                preBytes == expectedFirst8))
            quiet failures s!"{row} first 8 bytes delivered live"
              (preBytes == expectedFirst8)
            quiet failures s!"{row} no error before split" preError?.isNone
            quiet failures s!"{row} live after split with no cleanup" (preCleanup == 0)
            LeanIn.Task.Async.ofIO
              (IO.FS.writeFile (input.syncDir ++ "/observe-split") "go\n")
          let (delivered, terminalError?) ←
            if split then
              drainUntilError handle 64 preBytes
            else
              drainUntilError handle 64 ByteArray.empty
          emit s!"delivered_bytes_{row}" (toString delivered.size)
          emit s!"delivered_matches_prefix_{row}" (toString (delivered == expectedPrefix))
          emit s!"terminal_next_result_{row}" (optionalErrorDetailedText terminalError?)
          emit s!"terminal_next_repr_{row}" (optionalErrorRepr terminalError?)
          emit s!"terminal_next_matches_pending_{row}"
            (toString (optionalErrorRepr terminalError? == expectedBreach))
          quiet failures s!"{row} delivered exactly the first 12 bytes"
            (delivered == expectedPrefix)
          quiet failures s!"{row} terminal error is limitBreach pendingEventBytes(13,12)"
            (optionalErrorRepr terminalError? == expectedBreach)
          let subsequent ← ExchangeHandle.next handle
          emit s!"subsequent_next_result_{row}" (detailedNextResultText subsequent)
          emit s!"subsequent_next_matches_pending_{row}"
            (toString (errorReprOfResult subsequent == expectedBreach))
          quiet failures s!"{row} subsequent next repeats terminal error"
            (errorReprOfResult subsequent == expectedBreach)
          let first ← ExchangeHandle.result handle
          let second ← ExchangeHandle.result handle
          let _ ← ExchangeHandle.cancel handle
          let _ ← ExchangeHandle.cancel handle
          let afterCancel ← ExchangeHandle.result handle
          let cleanup ← ExchangeHandle.cleanupCount handle
          let lookupsAfter ← LeanIn.Task.Async.ofIO lookups.get
          emit s!"observation_outcome_{row}" (outcomeText first.outcome)
          emit s!"outcome_breach_{row}" (outcomeBreachText first.outcome)
          emit s!"observation_response_bytes_{row}" (toString first.responseBytes)
          emit s!"observation_truncated_{row}" (toString first.observationTruncated)
          emit s!"terminal_observations_{row}"
            (toString (distinctObservations first second))
          emit s!"result_calls_{row}" "2"
          emit s!"late_cancel_calls_{row}" "2"
          emit s!"late_cancel_preserved_{row}"
            (toString (afterCancel == first && cleanup == 1))
          emit s!"cleanup_count_{row}" (toString cleanup)
          emit s!"credential_lookup_count_{row}" (toString lookupsAfter)
          quiet failures s!"{row} observation outcome limitBreach pendingEventBytes(13,12)"
            (first.outcome == .limitBreach (.pendingEventBytes 13 12))
          quiet failures s!"{row} outcome_breach"
            (outcomeBreachText first.outcome == "pendingEventBytes:13:12")
          quiet failures s!"{row} responseBytes"
            (first.responseBytes == expectedResponseBytes)
          quiet failures s!"{row} observationTruncated"
            (first.observationTruncated == expectedTruncated)
          quiet failures s!"{row} terminal_observations=1"
            (distinctObservations first second == 1)
          quiet failures s!"{row} late cancel preserves the one observation"
            (afterCancel == first && cleanup == 1)
          quiet failures s!"{row} cleanup_count=1" (cleanup == 1)
          quiet failures s!"{row} credential_lookup_count=1" (lookupsAfter == 1)
          let sawPeerClosed ← waitForReport clock input.syncDir
            s!"request_{requestNumber}_peer_closed=true" 400
          emit s!"peer_closed_{row}" (toString sawPeerClosed)
          quiet failures s!"{row} stub observed peer close while never ending"
            sawPeerClosed

def runStreamObservationPendingLimitScenario
    (singleClient splitClient tieClient : Client 256) (input : CheckInput)
    (clock : LeanIn.Runtime.Clock)
    (singleLookups splitLookups tieLookups : IO.Ref Nat)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  runObservationPendingRow "single" 1 singleClient input clock singleLookups
    8 true false failures
  runObservationPendingRow "split" 2 splitClient input clock splitLookups
    8 true true failures
  runObservationPendingRow "tie" 3 tieClient input clock tieLookups
    12 false false failures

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
      emit "observation_truncated" (toString first.observationTruncated)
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
      quiet failures "stream-observation-cap outcome success (verified completion)"
        (first.outcome == .success)
      quiet failures "stream-observation-cap outcome_breach none"
        (outcomeBreachText first.outcome == "none")
      quiet failures "stream-observation-cap observation responseBytes=limit"
        (first.responseBytes == limit)
      quiet failures "stream-observation-cap observation truncated"
        first.observationTruncated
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

private def emitResponsesObservationFields (input : CheckInput)
    (first second : Llm.Lifecycle.Observation) (cleanup : Nat) : LeanIn.Task.Async Unit := do
  let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
  let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
  emit "observation_provider" first.provider.value
  emit "observation_operation" (operationText first.operation)
  emit "requested_model" first.requestedModel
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
  emit "credential_lookup_count" (toString lookups)
  emit "deepseek_credential_lookup_count" (toString deepSeekLookups)

def runOpenAIResponsesFiniteScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← inspect client (openAIResponsesRequestInput input.openAIResponsesFiniteRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"openai-responses-finite exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.openAIResponsesFiniteResponse))
      emitResponsesObservationFields input first second cleanup
      quiet failures "openai-responses-finite head_status=200" (head.status == 200)
      quiet failures "openai-responses-finite body_match"
        (body == input.openAIResponsesFiniteResponse)
      quiet failures "openai-responses-finite observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures "openai-responses-finite observation_operation=responses"
        (first.operation == .responses)
      quiet failures "openai-responses-finite requested_model=gpt-synthetic-responses"
        (first.requestedModel == "gpt-synthetic-responses")
      quiet failures "openai-responses-finite observation_outcome=success"
        (first.outcome == .success)
      quiet failures "openai-responses-finite usage_availability=complete"
        (first.usage.availability == .complete)
      quiet failures "openai-responses-finite usage_input=9" (first.usage.input == .known 9)
      quiet failures "openai-responses-finite usage_output=4"
        (first.usage.output == .known 4)
      quiet failures "openai-responses-finite usage_total=13"
        (first.usage.totalReported == .known 13)
      quiet failures "openai-responses-finite usage_cache_read=2"
        (first.usage.cacheRead == .known 2)
      quiet failures "openai-responses-finite usage_reasoning=1"
        (first.usage.reasoning == .known 1)
      quiet failures "openai-responses-finite observed_model=gpt-synthetic-responses"
        (first.observedModel == some "gpt-synthetic-responses")
      quiet failures "openai-responses-finite sse_events=0" (first.sseEvents == 0)
      quiet failures "openai-responses-finite trailing_usage=false"
        (!first.trailingUsage)
      quiet failures "openai-responses-finite response_bytes matches fixture"
        (first.responseBytes == input.openAIResponsesFiniteResponse.size)
      quiet failures "openai-responses-finite terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "openai-responses-finite cleanup_count=1" (cleanup == 1)
      quiet failures "openai-responses-finite credential_lookup_count=1" (lookups == 1)
      quiet failures "openai-responses-finite deepseek_credential_lookup_count=0"
        (deepSeekLookups == 0)

def runOpenAIResponsesStreamScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← inspect client (openAIResponsesRequestInput input.openAIResponsesStreamRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"openai-responses-stream exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.openAIResponsesStreamUsageResponse))
      emitResponsesObservationFields input first second cleanup
      quiet failures "openai-responses-stream head_status=200" (head.status == 200)
      quiet failures "openai-responses-stream body_match"
        (body == input.openAIResponsesStreamUsageResponse)
      quiet failures "openai-responses-stream observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures "openai-responses-stream observation_operation=responses"
        (first.operation == .responses)
      quiet failures "openai-responses-stream requested_model=gpt-synthetic-responses"
        (first.requestedModel == "gpt-synthetic-responses")
      quiet failures "openai-responses-stream observation_outcome=success"
        (first.outcome == .success)
      quiet failures "openai-responses-stream usage_availability=complete"
        (first.usage.availability == .complete)
      quiet failures "openai-responses-stream usage_input=12"
        (first.usage.input == .known 12)
      quiet failures "openai-responses-stream usage_output=6"
        (first.usage.output == .known 6)
      quiet failures "openai-responses-stream usage_total=18"
        (first.usage.totalReported == .known 18)
      quiet failures "openai-responses-stream usage_cache_read=missing"
        (first.usage.cacheRead == .missing)
      quiet failures "openai-responses-stream usage_reasoning=missing"
        (first.usage.reasoning == .missing)
      quiet failures "openai-responses-stream observed_model=gpt-synthetic-responses"
        (first.observedModel == some "gpt-synthetic-responses")
      quiet failures "openai-responses-stream sse_events=3" (first.sseEvents == 3)
      quiet failures "openai-responses-stream trailing_usage=true" first.trailingUsage
      quiet failures "openai-responses-stream response_bytes matches fixture"
        (first.responseBytes == input.openAIResponsesStreamUsageResponse.size)
      quiet failures "openai-responses-stream terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "openai-responses-stream cleanup_count=1" (cleanup == 1)
      quiet failures "openai-responses-stream credential_lookup_count=1" (lookups == 1)
      quiet failures "openai-responses-stream deepseek_credential_lookup_count=0"
        (deepSeekLookups == 0)

def openAIResponsesFiniteClassificationBody (input : CheckInput) : ByteArray :=
  match input.scenario with
  | "openai-responses-finite-no-usage" => input.openAIResponsesFiniteNoUsageResponse
  | "openai-responses-finite-tool-call-no-text" =>
      input.openAIResponsesFiniteToolCallResponse
  | "openai-responses-finite-error-object" | "openai-responses-finite-non-200-error" =>
      input.openAIResponsesFiniteErrorObjectResponse
  | "openai-responses-finite-malformed-empty" =>
      input.openAIResponsesFiniteEmptyObjectResponse
  | "openai-responses-finite-malformed-invalid" =>
      input.openAIResponsesFiniteInvalidResponse
  | _ => input.openAIResponsesFiniteResponse

def openAIResponsesFiniteClassificationExpectedOutcome (scenario : String) : String :=
  match scenario with
  | "openai-responses-finite-no-usage" => "success"
  | "openai-responses-finite-tool-call-no-text" => "success"
  | "openai-responses-finite-error-object" =>
      "providerError:none:synthetic_openai_responses_finite_error"
  | "openai-responses-finite-malformed-empty" => "malformedStream"
  | "openai-responses-finite-malformed-invalid" => "malformedStream"
  | "openai-responses-finite-non-200-error" => "providerError:503"
  | _ => "success"

def openAIResponsesFiniteClassificationExpectedStatus (scenario : String) : Nat :=
  if scenario == "openai-responses-finite-non-200-error" then 503 else 200

def openAIResponsesFiniteClassificationExpectedModel (scenario : String) : Option String :=
  match scenario with
  | "openai-responses-finite-no-usage" | "openai-responses-finite-tool-call-no-text" =>
      some "gpt-synthetic-responses"
  | _ => none

def openAIResponsesFiniteClassificationMarker? (scenario : String) : Option (String × String) :=
  match scenario with
  | "openai-responses-finite-error-object" | "openai-responses-finite-non-200-error" =>
      some ("provider_message", "Synthetic OpenAI Responses finite provider error prose.")
  | _ => none

def runOpenAIResponsesFiniteClassificationScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let expectedBody := openAIResponsesFiniteClassificationBody input
  let expectedOutcome := openAIResponsesFiniteClassificationExpectedOutcome input.scenario
  let expectedStatus := openAIResponsesFiniteClassificationExpectedStatus input.scenario
  let expectedModel := openAIResponsesFiniteClassificationExpectedModel input.scenario
  match ← inspect client (openAIResponsesRequestInput input.openAIResponsesFiniteRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"{input.scenario} exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == expectedBody))
      emitResponsesObservationFields input first second cleanup
      quiet failures s!"{input.scenario} head_status={expectedStatus}"
        (head.status == expectedStatus)
      quiet failures s!"{input.scenario} body_match" (body == expectedBody)
      quiet failures s!"{input.scenario} observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures s!"{input.scenario} observation_operation=responses"
        (first.operation == .responses)
      quiet failures s!"{input.scenario} requested_model=gpt-synthetic-responses"
        (first.requestedModel == "gpt-synthetic-responses")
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
      quiet failures s!"{input.scenario} observed_model" (first.observedModel == expectedModel)
      quiet failures s!"{input.scenario} sse_events=0" (first.sseEvents == 0)
      quiet failures s!"{input.scenario} trailing_usage=false" (!first.trailingUsage)
      quiet failures s!"{input.scenario} response_bytes=body.size"
        (first.responseBytes == expectedBody.size)
      quiet failures s!"{input.scenario} terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures s!"{input.scenario} cleanup_count=1" (cleanup == 1)
      quiet failures s!"{input.scenario} credential_lookup_count=1" (lookups == 1)
      quiet failures s!"{input.scenario} deepseek_credential_lookup_count=0"
        (deepSeekLookups == 0)
      match openAIResponsesFiniteClassificationMarker? input.scenario with
      | some (label, marker) =>
          let raw := (String.fromUTF8? expectedBody).getD ""
          let rendered :=
            outcomeText first.outcome ++ "\n" ++ reprStr first ++ "\n" ++ reprStr second
          emitMarkerChecks failures rendered [(label, marker, raw)]
      | none => pure ()

def runOpenAIResponsesStreamObservationScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let isTool := input.scenario == "openai-responses-stream-tool-usage"
  let isError := input.scenario == "openai-responses-stream-error"
  let expectedBody :=
    if isTool then input.openAIResponsesStreamToolUsageResponse
    else if isError then input.openAIResponsesStreamErrorResponse
    else input.openAIResponsesStreamNoTerminalResponse
  let expectedOutcome :=
    if isTool then "success"
    else if isError then "providerError:none:synthetic_openai_responses_stream_error"
    else "truncated"
  let expectedAvailability := if isTool then "complete" else "unknown"
  let expectedInput := if isTool then "14" else "missing"
  let expectedOutput := if isTool then "8" else "missing"
  let expectedTotal := if isTool then "22" else "missing"
  let expectedModel :=
    if isTool || isError then "gpt-synthetic-responses" else "none"
  let expectedSse := if isTool then 4 else if isError then 2 else 1
  let expectedTrailing := isTool
  match ← inspect client (openAIResponsesRequestInput input.openAIResponsesStreamRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"{input.scenario} exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == expectedBody))
      emitResponsesObservationFields input first second cleanup
      quiet failures s!"{input.scenario} head_status=200" (head.status == 200)
      quiet failures s!"{input.scenario} body_match" (body == expectedBody)
      quiet failures s!"{input.scenario} observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures s!"{input.scenario} observation_operation=responses"
        (first.operation == .responses)
      quiet failures s!"{input.scenario} requested_model=gpt-synthetic-responses"
        (first.requestedModel == "gpt-synthetic-responses")
      quiet failures s!"{input.scenario} observation_outcome={expectedOutcome}"
        (outcomeText first.outcome == expectedOutcome)
      quiet failures s!"{input.scenario} usage_availability={expectedAvailability}"
        (availabilityText first.usage.availability == expectedAvailability)
      quiet failures s!"{input.scenario} usage_input={expectedInput}"
        (countText first.usage.input == expectedInput)
      quiet failures s!"{input.scenario} usage_output={expectedOutput}"
        (countText first.usage.output == expectedOutput)
      quiet failures s!"{input.scenario} usage_total={expectedTotal}"
        (countText first.usage.totalReported == expectedTotal)
      quiet failures s!"{input.scenario} usage_cache_read=missing"
        (first.usage.cacheRead == .missing)
      quiet failures s!"{input.scenario} usage_reasoning=missing"
        (first.usage.reasoning == .missing)
      quiet failures s!"{input.scenario} observed_model={expectedModel}"
        (observationModel first == expectedModel)
      quiet failures s!"{input.scenario} sse_events={expectedSse}"
        (first.sseEvents == expectedSse)
      quiet failures s!"{input.scenario} trailing_usage={expectedTrailing}"
        (first.trailingUsage == expectedTrailing)
      quiet failures s!"{input.scenario} response_bytes=body.size"
        (first.responseBytes == expectedBody.size)
      quiet failures s!"{input.scenario} terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures s!"{input.scenario} cleanup_count=1" (cleanup == 1)
      quiet failures s!"{input.scenario} credential_lookup_count=1" (lookups == 1)
      quiet failures s!"{input.scenario} deepseek_credential_lookup_count=0"
        (deepSeekLookups == 0)
      if isError then
        let raw := (String.fromUTF8? expectedBody).getD ""
        let rendered :=
          outcomeText first.outcome ++ "\n" ++ reprStr first ++ "\n" ++ reprStr second
        emitMarkerChecks failures rendered
          [("provider_message", "Synthetic OpenAI Responses stream provider error prose.", raw)]

def runOpenAIResponsesStreamObservationCapScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let limit := responsesObservationCapLimit
  match ← inspect client (openAIResponsesRequestInput input.openAIResponsesStreamRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"openai-responses-stream-observation-cap exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.openAIResponsesStreamObservationCapResponse))
      emit "observation_provider" first.provider.value
      emit "observation_operation" (operationText first.operation)
      emit "requested_model" first.requestedModel
      emit "observation_outcome" (outcomeText first.outcome)
      emit "outcome_breach" (outcomeBreachText first.outcome)
      emit "observation_response_bytes" (toString first.responseBytes)
      emit "observation_truncated" (toString first.observationTruncated)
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
      emit "cleanup_count" (toString cleanup)
      emit "credential_lookup_count" (toString lookups)
      emit "deepseek_credential_lookup_count" (toString deepSeekLookups)
      quiet failures "openai-responses-stream-observation-cap fixture size 289"
        (input.openAIResponsesStreamObservationCapResponse.size == 289)
      quiet failures "openai-responses-stream-observation-cap head_status=200"
        (head.status == 200)
      quiet failures "openai-responses-stream-observation-cap full native body delivered"
        (body == input.openAIResponsesStreamObservationCapResponse)
      quiet failures "openai-responses-stream-observation-cap observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures "openai-responses-stream-observation-cap observation_operation=responses"
        (first.operation == .responses)
      quiet failures "openai-responses-stream-observation-cap requested_model"
        (first.requestedModel == "gpt-synthetic-responses")
      quiet failures "openai-responses-stream-observation-cap outcome success"
        (first.outcome == .success)
      quiet failures "openai-responses-stream-observation-cap outcome_breach none"
        (outcomeBreachText first.outcome == "none")
      quiet failures "openai-responses-stream-observation-cap observation_response_bytes=160"
        (first.responseBytes == limit)
      quiet failures "openai-responses-stream-observation-cap observation_truncated=true"
        first.observationTruncated
      quiet failures "openai-responses-stream-observation-cap usage_availability=partial"
        (first.usage.availability == .partial)
      quiet failures "openai-responses-stream-observation-cap usage_input=12"
        (first.usage.input == .known 12)
      quiet failures "openai-responses-stream-observation-cap usage_output=6"
        (first.usage.output == .known 6)
      quiet failures "openai-responses-stream-observation-cap usage_total=18"
        (first.usage.totalReported == .known 18)
      quiet failures "openai-responses-stream-observation-cap usage_cache_read=missing"
        (first.usage.cacheRead == .missing)
      quiet failures "openai-responses-stream-observation-cap usage_reasoning=missing"
        (first.usage.reasoning == .missing)
      quiet failures "openai-responses-stream-observation-cap observed_model"
        (first.observedModel == some "gpt-synthetic-responses")
      quiet failures "openai-responses-stream-observation-cap sse_events=1"
        (first.sseEvents == 1)
      quiet failures "openai-responses-stream-observation-cap trailing_usage=false"
        (!first.trailingUsage)
      quiet failures "openai-responses-stream-observation-cap terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "openai-responses-stream-observation-cap cleanup_count=1" (cleanup == 1)
      quiet failures "openai-responses-stream-observation-cap credential_lookup_count=1"
        (lookups == 1)
      quiet failures "openai-responses-stream-observation-cap deepseek_lookup_count=0"
        (deepSeekLookups == 0)

def runOpenAIResponsesStreamPendingLimitScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let limit := responsesPendingEventLimit
  let expectedPrefix :=
    input.openAIResponsesStreamPendingLimitResponse.extract 0 responsesPendingAcceptedBytes
  let expectedBreach := expectedPendingBreachRepr (limit + 1) limit
  match ← Client.openExchange client
      (openAIResponsesRequestInput input.openAIResponsesStreamRequest)
      { deadlineMs := some 2000 } with
  | .error error =>
      emit "open_result" ("error:" ++ detailedExchangeErrorText error)
      noteFailure failures s!"openai-responses-stream-pending-limit open error: {reprStr error}"
  | .ok handle =>
      emit "open_result" "ok:handle"
      match ← ExchangeHandle.head handle with
      | .error error =>
          emit "head_result" ("error:" ++ detailedExchangeErrorText error)
          noteFailure failures
            s!"openai-responses-stream-pending-limit head error: {reprStr error}"
      | .ok head =>
          emit "head_status" (toString head.status)
          quiet failures "openai-responses-stream-pending-limit fixture size 364"
            (input.openAIResponsesStreamPendingLimitResponse.size == 364)
          quiet failures "openai-responses-stream-pending-limit head_status=200"
            (head.status == 200)
          let (preBytes, preError?) ←
            readUntilLength handle responsesPendingAcceptedBytes 64 ByteArray.empty
          emit "delivered_bytes" (toString preBytes.size)
          emit "delivered_matches_prefix" (toString (preBytes == expectedPrefix))
          quiet failures "openai-responses-stream-pending-limit delivered 318-byte prefix"
            (preBytes.size == responsesPendingAcceptedBytes && preBytes == expectedPrefix)
          quiet failures "openai-responses-stream-pending-limit no error in prefix"
            preError?.isNone
          let breachNext ← ExchangeHandle.next handle
          emit "terminal_next_result" (detailedNextResultText breachNext)
          emit "terminal_next_repr" (errorReprOfResult breachNext)
          emit "terminal_next_matches_pending"
            (toString (errorReprOfResult breachNext == expectedBreach))
          let subsequent ← ExchangeHandle.next handle
          emit "subsequent_next_result" (detailedNextResultText subsequent)
          emit "subsequent_next_matches_pending"
            (toString (errorReprOfResult subsequent == expectedBreach))
          quiet failures "openai-responses-stream-pending-limit terminal next pendingEventBytes(161,160)"
            (errorReprOfResult breachNext == expectedBreach)
          quiet failures "openai-responses-stream-pending-limit subsequent next repeats breach"
            (errorReprOfResult subsequent == expectedBreach)
          let first ← ExchangeHandle.result handle
          let second ← ExchangeHandle.result handle
          let cleanup ← ExchangeHandle.cleanupCount handle
          let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
          let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
          emit "observation_provider" first.provider.value
          emit "observation_operation" (operationText first.operation)
          emit "requested_model" first.requestedModel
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
          emit "cleanup_count" (toString cleanup)
          emit "credential_lookup_count" (toString lookups)
          emit "deepseek_credential_lookup_count" (toString deepSeekLookups)
          quiet failures "openai-responses-stream-pending-limit observation_provider=openai"
            (first.provider == Llm.Deployment.ProviderId.openAI)
          quiet failures "openai-responses-stream-pending-limit observation_operation=responses"
            (first.operation == .responses)
          quiet failures "openai-responses-stream-pending-limit requested_model"
            (first.requestedModel == "gpt-synthetic-responses")
          quiet failures "openai-responses-stream-pending-limit observation outcome limitBreach"
            (first.outcome == .limitBreach (.pendingEventBytes (limit + 1) limit))
          quiet failures "openai-responses-stream-pending-limit outcome_breach"
            (outcomeBreachText first.outcome ==
              s!"pendingEventBytes:{limit + 1}:{limit}")
          quiet failures "openai-responses-stream-pending-limit observation_response_bytes=318"
            (first.responseBytes == responsesPendingAcceptedBytes)
          quiet failures "openai-responses-stream-pending-limit usage_availability=partial"
            (first.usage.availability == .partial)
          quiet failures "openai-responses-stream-pending-limit usage_input=12"
            (first.usage.input == .known 12)
          quiet failures "openai-responses-stream-pending-limit usage_output=6"
            (first.usage.output == .known 6)
          quiet failures "openai-responses-stream-pending-limit usage_total=18"
            (first.usage.totalReported == .known 18)
          quiet failures "openai-responses-stream-pending-limit usage_cache_read=missing"
            (first.usage.cacheRead == .missing)
          quiet failures "openai-responses-stream-pending-limit usage_reasoning=missing"
            (first.usage.reasoning == .missing)
          quiet failures "openai-responses-stream-pending-limit observed_model"
            (first.observedModel == some "gpt-synthetic-responses")
          quiet failures "openai-responses-stream-pending-limit sse_events=1"
            (first.sseEvents == 1)
          quiet failures "openai-responses-stream-pending-limit trailing_usage=false"
            (!first.trailingUsage)
          quiet failures "openai-responses-stream-pending-limit terminal_observations=1"
            (distinctObservations first second == 1)
          quiet failures "openai-responses-stream-pending-limit cleanup_count=1"
            (cleanup == 1)
          quiet failures "openai-responses-stream-pending-limit credential_lookup_count=1"
            (lookups == 1)
          quiet failures "openai-responses-stream-pending-limit deepseek_lookup_count=0"
            (deepSeekLookups == 0)

def runOpenAIFiniteScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← inspect client (openAIRequestInput input.openAIFiniteRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"openai-finite exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.openAIFiniteResponse))
      emit "observation_provider" first.provider.value
      emit "requested_model" first.requestedModel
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
      emit "credential_lookup_count" (toString lookups)
      emit "deepseek_credential_lookup_count" (toString deepSeekLookups)
      quiet failures "openai-finite head_status=200" (head.status == 200)
      quiet failures "openai-finite body_match" (body == input.openAIFiniteResponse)
      quiet failures "openai-finite observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures "openai-finite requested_model=gpt-synthetic-chat"
        (first.requestedModel == "gpt-synthetic-chat")
      quiet failures "openai-finite observation_outcome=success"
        (first.outcome == .success)
      quiet failures "openai-finite usage_availability=complete"
        (first.usage.availability == .complete)
      quiet failures "openai-finite usage_input=9" (first.usage.input == .known 9)
      quiet failures "openai-finite usage_output=4" (first.usage.output == .known 4)
      quiet failures "openai-finite usage_total=13"
        (first.usage.totalReported == .known 13)
      quiet failures "openai-finite usage_cache_read=2"
        (first.usage.cacheRead == .known 2)
      quiet failures "openai-finite usage_reasoning=1"
        (first.usage.reasoning == .known 1)
      quiet failures "openai-finite observed_model=gpt-synthetic-chat"
        (first.observedModel == some "gpt-synthetic-chat")
      quiet failures "openai-finite sse_events=0" (first.sseEvents == 0)
      quiet failures "openai-finite trailing_usage=false" (!first.trailingUsage)
      quiet failures "openai-finite response_bytes matches fixture"
        (first.responseBytes == input.openAIFiniteResponse.size)
      quiet failures "openai-finite terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "openai-finite cleanup_count=1" (cleanup == 1)
      quiet failures "openai-finite credential_lookup_count=1" (lookups == 1)
      quiet failures "openai-finite deepseek_credential_lookup_count=0"
        (deepSeekLookups == 0)

def runOpenAIStreamScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  match ← inspect client (openAIRequestInput input.openAIStreamRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"openai-stream exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == input.openAIStreamResponse))
      emit "observation_provider" first.provider.value
      emit "requested_model" first.requestedModel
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
      emit "credential_lookup_count" (toString lookups)
      emit "deepseek_credential_lookup_count" (toString deepSeekLookups)
      quiet failures "openai-stream head_status=200" (head.status == 200)
      quiet failures "openai-stream body_match" (body == input.openAIStreamResponse)
      quiet failures "openai-stream observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures "openai-stream requested_model=gpt-synthetic-chat"
        (first.requestedModel == "gpt-synthetic-chat")
      quiet failures "openai-stream observation_outcome=success"
        (first.outcome == .success)
      quiet failures "openai-stream usage_availability=complete"
        (first.usage.availability == .complete)
      quiet failures "openai-stream usage_input=12" (first.usage.input == .known 12)
      quiet failures "openai-stream usage_output=6" (first.usage.output == .known 6)
      quiet failures "openai-stream usage_total=18"
        (first.usage.totalReported == .known 18)
      quiet failures "openai-stream usage_cache_read=missing"
        (first.usage.cacheRead == .missing)
      quiet failures "openai-stream usage_reasoning=missing"
        (first.usage.reasoning == .missing)
      quiet failures "openai-stream observed_model=gpt-synthetic-chat"
        (first.observedModel == some "gpt-synthetic-chat")
      quiet failures "openai-stream sse_events=3" (first.sseEvents == 3)
      quiet failures "openai-stream trailing_usage=true" first.trailingUsage
      quiet failures "openai-stream response_bytes matches fixture"
        (first.responseBytes == input.openAIStreamResponse.size)
      quiet failures "openai-stream terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures "openai-stream cleanup_count=1" (cleanup == 1)
      quiet failures "openai-stream credential_lookup_count=1" (lookups == 1)
      quiet failures "openai-stream deepseek_credential_lookup_count=0"
        (deepSeekLookups == 0)

def openAIFiniteClassificationBody (input : CheckInput) : ByteArray :=
  match input.scenario with
  | "openai-finite-no-usage" => input.openAIFiniteNoUsageResponse
  | "openai-finite-tool-call-no-text" => input.openAIFiniteToolCallResponse
  | "openai-finite-error-object" | "openai-finite-non-200-error" =>
      input.openAIFiniteErrorObjectResponse
  | "openai-finite-malformed-empty" => input.openAIFiniteEmptyObjectResponse
  | "openai-finite-malformed-invalid" => input.openAIFiniteInvalidResponse
  | _ => input.openAIFiniteResponse

def openAIFiniteClassificationExpectedOutcome (scenario : String) : String :=
  match scenario with
  | "openai-finite-no-usage" => "success"
  | "openai-finite-tool-call-no-text" => "success"
  | "openai-finite-error-object" => "providerError:none:synthetic_openai_finite_error"
  | "openai-finite-malformed-empty" => "malformedStream"
  | "openai-finite-malformed-invalid" => "malformedStream"
  | "openai-finite-non-200-error" => "providerError:503"
  | _ => "success"

def openAIFiniteClassificationExpectedStatus (scenario : String) : Nat :=
  if scenario == "openai-finite-non-200-error" then 503 else 200

def openAIFiniteClassificationExpectedModel (scenario : String) : Option String :=
  match scenario with
  | "openai-finite-no-usage" | "openai-finite-tool-call-no-text" =>
      some "gpt-synthetic-chat"
  | _ => none

def openAIFiniteClassificationMarker? (scenario : String) : Option (String × String) :=
  match scenario with
  | "openai-finite-error-object" | "openai-finite-non-200-error" =>
      some ("provider_message", "Synthetic OpenAI finite provider error prose.")
  | _ => none

def runOpenAIFiniteClassificationScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let expectedBody := openAIFiniteClassificationBody input
  let expectedOutcome := openAIFiniteClassificationExpectedOutcome input.scenario
  let expectedStatus := openAIFiniteClassificationExpectedStatus input.scenario
  let expectedModel := openAIFiniteClassificationExpectedModel input.scenario
  match ← inspect client (openAIRequestInput input.openAIFiniteRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"{input.scenario} exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == expectedBody))
      emit "observation_provider" first.provider.value
      emit "requested_model" first.requestedModel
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
      emit "credential_lookup_count" (toString lookups)
      emit "deepseek_credential_lookup_count" (toString deepSeekLookups)
      quiet failures s!"{input.scenario} head_status={expectedStatus}"
        (head.status == expectedStatus)
      quiet failures s!"{input.scenario} body_match" (body == expectedBody)
      quiet failures s!"{input.scenario} observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures s!"{input.scenario} requested_model=gpt-synthetic-chat"
        (first.requestedModel == "gpt-synthetic-chat")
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
      quiet failures s!"{input.scenario} credential_lookup_count=1" (lookups == 1)
      quiet failures s!"{input.scenario} deepseek_credential_lookup_count=0"
        (deepSeekLookups == 0)
      match openAIFiniteClassificationMarker? input.scenario with
      | some (label, marker) =>
          let raw := (String.fromUTF8? expectedBody).getD ""
          let rendered :=
            outcomeText first.outcome ++ "\n" ++ reprStr first ++ "\n" ++ reprStr second
          emitMarkerChecks failures rendered [(label, marker, raw)]
      | none => pure ()

def runOpenAIStreamObservationScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let isError := input.scenario == "openai-stream-error"
  let expectedBody :=
    if isError then input.openAIStreamErrorResponse else input.openAIStreamToolUsageResponse
  let expectedOutcome :=
    if isError then "providerError:none:synthetic_openai_stream_error" else "success"
  let expectedAvailability := if isError then "unknown" else "complete"
  let expectedInput := if isError then "missing" else "14"
  let expectedOutput := if isError then "missing" else "8"
  let expectedTotal := if isError then "missing" else "22"
  let expectedModel := if isError then "none" else "gpt-synthetic-chat"
  let expectedSse := if isError then 2 else 4
  let expectedTrailing := !isError
  match ← inspect client (openAIRequestInput input.openAIStreamRequest) with
  | .error error =>
      emit "observation_outcome" "error"
      noteFailure failures s!"{input.scenario} exchange error: {reprStr error}"
  | .ok (head, body, first, second, cleanup) =>
      let lookups ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let deepSeekLookups ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "head_status" (toString head.status)
      emit "body_match" (toString (body == expectedBody))
      emit "observation_provider" first.provider.value
      emit "requested_model" first.requestedModel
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
      emit "credential_lookup_count" (toString lookups)
      emit "deepseek_credential_lookup_count" (toString deepSeekLookups)
      quiet failures s!"{input.scenario} head_status=200" (head.status == 200)
      quiet failures s!"{input.scenario} body_match" (body == expectedBody)
      quiet failures s!"{input.scenario} observation_provider=openai"
        (first.provider == Llm.Deployment.ProviderId.openAI)
      quiet failures s!"{input.scenario} requested_model=gpt-synthetic-chat"
        (first.requestedModel == "gpt-synthetic-chat")
      quiet failures s!"{input.scenario} observation_outcome={expectedOutcome}"
        (outcomeText first.outcome == expectedOutcome)
      quiet failures s!"{input.scenario} usage_availability={expectedAvailability}"
        (availabilityText first.usage.availability == expectedAvailability)
      quiet failures s!"{input.scenario} usage_input={expectedInput}"
        (countText first.usage.input == expectedInput)
      quiet failures s!"{input.scenario} usage_output={expectedOutput}"
        (countText first.usage.output == expectedOutput)
      quiet failures s!"{input.scenario} usage_total={expectedTotal}"
        (countText first.usage.totalReported == expectedTotal)
      quiet failures s!"{input.scenario} usage_cache_read=missing"
        (first.usage.cacheRead == .missing)
      quiet failures s!"{input.scenario} usage_reasoning=missing"
        (first.usage.reasoning == .missing)
      quiet failures s!"{input.scenario} observed_model={expectedModel}"
        (observationModel first == expectedModel)
      quiet failures s!"{input.scenario} sse_events={expectedSse}"
        (first.sseEvents == expectedSse)
      quiet failures s!"{input.scenario} trailing_usage={expectedTrailing}"
        (first.trailingUsage == expectedTrailing)
      quiet failures s!"{input.scenario} response_bytes=body.size"
        (first.responseBytes == expectedBody.size)
      quiet failures s!"{input.scenario} terminal_observations=1"
        (distinctObservations first second == 1)
      quiet failures s!"{input.scenario} cleanup_count=1" (cleanup == 1)
      quiet failures s!"{input.scenario} credential_lookup_count=1" (lookups == 1)
      quiet failures s!"{input.scenario} deepseek_credential_lookup_count=0"
        (deepSeekLookups == 0)
      if isError then
        let raw := (String.fromUTF8? expectedBody).getD ""
        let rendered :=
          outcomeText first.outcome ++ "\n" ++ reprStr first ++ "\n" ++ reprStr second
        emitMarkerChecks failures rendered
          [("provider_message", "Synthetic OpenAI stream provider error prose.", raw)]

def runOpenAIBeforeLookupRefusalScenario (client : Client 256) (input : CheckInput)
    (failures : IO.Ref (Array String)) : LeanIn.Task.Async Unit := do
  let beforeOpenAI ← LeanIn.Task.Async.ofIO input.openAILookups.get
  let beforeDeepSeek ← LeanIn.Task.Async.ofIO input.lookups.get
  emit "credential_lookup_count_before_open" (toString beforeOpenAI)
  emit "deepseek_credential_lookup_count_before_open" (toString beforeDeepSeek)
  quiet failures s!"{input.scenario} lookup count before open=0" (beforeOpenAI == 0)
  quiet failures s!"{input.scenario} deepseek lookup count before open=0"
    (beforeDeepSeek == 0)
  let refusedInput ←
    match input.scenario with
    | "openai-refused-admission" =>
        pure (openAIRequestInput input.openAIRoutingOverrideRequest)
    | "openai-planning-refusal" =>
        pure (openAIRequestInput input.openAIUnknownModelRequest)
    | "openai-responses-admission-refusal" =>
        pure (openAIResponsesRequestInput input.openAIResponsesRoutingOverrideRequest)
    | "openai-responses-planning-refusal" =>
        pure (openAIResponsesRequestInput input.openAIResponsesUnknownModelRequest)
    | "unknown-provider-refusal" =>
        match Llm.Deployment.ProviderId.ofString "synthetic-unknown-provider" with
        | .error error =>
            noteFailure failures s!"unknown-provider id refused: {reprStr error}"
            pure (openAIRequestInput input.openAIFiniteRequest)
        | .ok provider =>
            pure ({
              provider := provider
              operation := .chatCompletions
              body := input.openAIFiniteRequest
              nativeHeaders := []
            } : Llm.Request.RequestInput)
    | _ => pure (openAIRequestInput input.openAIFiniteRequest)
  match ← Client.openExchange client refusedInput with
  | .ok _ =>
      let afterOpenAI ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let afterDeepSeek ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "credential_lookup_count" (toString afterOpenAI)
      emit "deepseek_credential_lookup_count" (toString afterDeepSeek)
      emit "open_result" "ok:handle"
      emit "handle_count" "1"
      noteFailure failures s!"{input.scenario} open returned a handle"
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
      emit "cleanup_count" "0"
      emit "result_calls" "0"
      let afterOpenAI ← LeanIn.Task.Async.ofIO input.openAILookups.get
      let afterDeepSeek ← LeanIn.Task.Async.ofIO input.lookups.get
      emit "credential_lookup_count" (toString afterOpenAI)
      emit "deepseek_credential_lookup_count" (toString afterDeepSeek)
      quiet failures s!"{input.scenario} lookup count stays 0" (afterOpenAI == 0)
      quiet failures s!"{input.scenario} deepseek lookup count stays 0" (afterDeepSeek == 0)
      match input.scenario with
      | "openai-refused-admission" =>
          quiet failures "openai-refused-admission refused routingOverrideForbidden base_url"
            (match error with
             | .refused inner =>
                 inner.code == .routingOverrideForbidden && inner.param == some "base_url"
             | _ => false)
      | "openai-planning-refusal" =>
          quiet failures "openai-planning-refusal refused deploymentNotFound"
            (match error with
             | .refused inner =>
                 inner.code == .deploymentNotFound && inner.param == none
             | _ => false)
      | "unknown-provider-refusal" =>
          quiet failures "unknown-provider-refusal refused unsupportedParameter provider"
            (match error with
             | .refused inner =>
                 inner.code == .unsupportedParameter && inner.param == some "provider"
             | _ => false)
      | "openai-responses-admission-refusal" =>
          quiet failures "openai-responses-admission-refusal refused routingOverrideForbidden base_url"
            (match error with
             | .refused inner =>
                 inner.code == .routingOverrideForbidden && inner.param == some "base_url"
             | _ => false)
      | "openai-responses-planning-refusal" =>
          quiet failures "openai-responses-planning-refusal refused deploymentNotFound"
            (match error with
             | .refused inner =>
                 inner.code == .deploymentNotFound && inner.param == none
             | _ => false)
      | _ => pure ()
      let entries :=
        match input.scenario with
        | "openai-refused-admission" =>
            markerEntriesForInput input.port input ++ [
              ("routing_override_url", "https://synthetic.invalid",
                (String.fromUTF8? input.openAIRoutingOverrideRequest).getD "")
            ]
        | "openai-planning-refusal" =>
            markerEntriesForInput input.port input ++ [
              ("unknown_model", "gpt-synthetic-missing",
                (String.fromUTF8? input.openAIUnknownModelRequest).getD "")
            ]
        | "openai-responses-admission-refusal" =>
            markerEntriesForInput input.port input ++ [
              ("routing_override_url", "https://synthetic.invalid",
                (String.fromUTF8? input.openAIResponsesRoutingOverrideRequest).getD "")
            ]
        | "openai-responses-planning-refusal" =>
            markerEntriesForInput input.port input ++ [
              ("unknown_model", "gpt-synthetic-missing",
                (String.fromUTF8? input.openAIResponsesUnknownModelRequest).getD "")
            ]
        | _ => markerEntriesForInput input.port input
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
        streamLimits :=
          if input.scenario == "stream-pending-limit-exact-plus-one" ||
              input.scenario == "stream-pending-limit-crossing-chunk" ||
              input.scenario == "openai-responses-stream-pending-limit" then
            { maxPendingEventBytes := pendingStreamLimit }
          else if input.scenario == "stream-observation-cap" then
            { maxResponseBytes := some observationCapLimit }
          else if input.scenario == "openai-responses-stream-observation-cap" then
            { maxResponseBytes := some responsesObservationCapLimit }
          else {}
        finiteMaxResponseBytes :=
          if input.scenario == "finite-limit" then 32 else 1048576
        maxResponseBytes := 1048576
        credentialStore := makeStore input.scenario input.lookups
        openAICredentialStore := makeOpenAIStore input.scenario input.openAILookups
        hooks := hooks
        clock := clock
        caFile := some input.caFile
        serverName := none
        connectTimeout := Std.Time.Millisecond.Offset.ofNat 10000
        drainDeadlineMs := 250 }
      let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
      let client := Client.new executor config
      let singleLookups ← IO.mkRef (0 : Nat)
      let splitLookups ← IO.mkRef (0 : Nat)
      let tieLookups ← IO.mkRef (0 : Nat)
      let rowClient (limits : Llm.Limits.StreamLimits) (lookups : IO.Ref Nat) :
          Client 256 :=
        Client.new executor { config with
          streamLimits := limits
          credentialStore := makeStore input.scenario lookups }
      let singleClient := rowClient
        { maxResponseBytes := some 8, maxPendingEventBytes := 12 } singleLookups
      let splitClient := rowClient
        { maxResponseBytes := some 8, maxPendingEventBytes := 12 } splitLookups
      let tieClient := rowClient
        { maxResponseBytes := some 12, maxPendingEventBytes := 12 } tieLookups
      let failures ← IO.mkRef (#[] : Array String)
      let driver : LeanIn.Task.Async Unit := do
        emit "scenario" input.scenario
        match input.scenario with
        | "openai-finite" => Scenario.runOpenAIFiniteScenario client input failures
        | "openai-stream" => Scenario.runOpenAIStreamScenario client input failures
        | "openai-finite-no-usage" | "openai-finite-tool-call-no-text" |
            "openai-finite-error-object" | "openai-finite-malformed-empty" |
            "openai-finite-malformed-invalid" | "openai-finite-non-200-error" =>
            Scenario.runOpenAIFiniteClassificationScenario client input failures
        | "openai-stream-tool-usage" | "openai-stream-error" =>
            Scenario.runOpenAIStreamObservationScenario client input failures
        | "openai-tls-unknown-ca" | "openai-tls-wrong-host" =>
            Scenario.runTlsRefusalScenario client input failures
        | "openai-cancel-opening" =>
            Scenario.runCancelOpeningScenario client input clock failures
        | "openai-cancel-pending-head" =>
            Scenario.runCancelPendingHeadScenario client input clock failures
        | "openai-early-scope-exit" =>
            Scenario.runEarlyScopeExitScenario client input failures
        | "openai-deadline-race" =>
            Scenario.runDeadlineRaceScenario client input clock failures
        | "openai-one-post" => Scenario.runOnePostScenario client input failures
        | "openai-cleanup-once" =>
            Scenario.runCleanupOnceScenario client input failures
        | "openai-credential-refusal" =>
            Scenario.runCredentialRefusalScenario client input failures
        | "openai-refused-admission" | "openai-planning-refusal" |
            "unknown-provider-refusal" =>
            Scenario.runOpenAIBeforeLookupRefusalScenario client input failures
        | "openai-responses-finite" =>
            Scenario.runOpenAIResponsesFiniteScenario client input failures
        | "openai-responses-stream" =>
            Scenario.runOpenAIResponsesStreamScenario client input failures
        | "openai-responses-finite-no-usage" |
            "openai-responses-finite-tool-call-no-text" |
            "openai-responses-finite-error-object" |
            "openai-responses-finite-malformed-empty" |
            "openai-responses-finite-malformed-invalid" |
            "openai-responses-finite-non-200-error" =>
            Scenario.runOpenAIResponsesFiniteClassificationScenario client input failures
        | "openai-responses-stream-tool-usage" |
            "openai-responses-stream-error" |
            "openai-responses-stream-no-terminal" =>
            Scenario.runOpenAIResponsesStreamObservationScenario client input failures
        | "openai-responses-stream-observation-cap" =>
            Scenario.runOpenAIResponsesStreamObservationCapScenario client input failures
        | "openai-responses-stream-pending-limit" =>
            Scenario.runOpenAIResponsesStreamPendingLimitScenario client input failures
        | "openai-responses-tls-unknown-ca" | "openai-responses-tls-wrong-host" =>
            Scenario.runTlsRefusalScenario client input failures
        | "openai-responses-cancel-opening" =>
            Scenario.runCancelOpeningScenario client input clock failures
        | "openai-responses-cancel-pending-head" =>
            Scenario.runCancelPendingHeadScenario client input clock failures
        | "openai-responses-early-scope-exit" =>
            Scenario.runEarlyScopeExitScenario client input failures
        | "openai-responses-deadline-race" =>
            Scenario.runDeadlineRaceScenario client input clock failures
        | "openai-responses-one-post" =>
            Scenario.runOnePostScenario client input failures
        | "openai-responses-cleanup-once" =>
            Scenario.runCleanupOnceScenario client input failures
        | "openai-responses-credential-refusal" =>
            Scenario.runCredentialRefusalScenario client input failures
        | "openai-responses-planning-refusal" |
            "openai-responses-admission-refusal" =>
            Scenario.runOpenAIBeforeLookupRefusalScenario client input failures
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
        | "stream-observation-pending-limit" =>
            Scenario.runStreamObservationPendingLimitScenario
              singleClient splitClient tieClient input clock
              singleLookups splitLookups tieLookups failures
        | "stream-observation-cap" =>
            Scenario.runStreamObservationCapScenario client input failures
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
            let openAIFiniteRequest ← readBytes
              (fixturesDir ++ "/openai/requests/finite.json")
            let openAIStreamRequest ← readBytes
              (fixturesDir ++ "/openai/requests/stream.json")
            let openAIFiniteResponse ← readBytes
              (fixturesDir ++ "/openai/responses/finite.json")
            let openAIStreamResponse ← readBytes
              (fixturesDir ++ "/openai/responses/stream_usage.sse")
            let openAIFiniteNoUsageResponse ← readBytes
              (fixturesDir ++ "/openai/responses/finite_no_usage.json")
            let openAIFiniteToolCallResponse ← readBytes
              (fixturesDir ++ "/openai/responses/finite_tool_call.json")
            let openAIFiniteErrorObjectResponse ← readBytes
              (fixturesDir ++ "/openai/responses/finite_error_object.json")
            let openAIFiniteEmptyObjectResponse ← readBytes
              (fixturesDir ++ "/openai/responses/finite_empty_object.json")
            let openAIFiniteInvalidResponse ← readBytes
              (fixturesDir ++ "/openai/responses/finite_invalid.json")
            let openAIErrorResponse ← readBytes
              (fixturesDir ++ "/openai/responses/error.json")
            let openAIStreamToolUsageResponse ← readBytes
              (fixturesDir ++ "/openai/responses/stream_tool_usage.sse")
            let openAIStreamErrorResponse ← readBytes
              (fixturesDir ++ "/openai/responses/stream_error.sse")
            let openAIRoutingOverrideRequest ← readBytes
              (fixturesDir ++ "/openai/requests/routing_override.json")
            let openAIUnknownModelRequest ← readBytes
              (fixturesDir ++ "/openai/requests/unknown_model.json")
            let openAIResponsesFiniteRequest ← readBytes
              (fixturesDir ++ "/openai_responses/requests/finite.json")
            let openAIResponsesStreamRequest ← readBytes
              (fixturesDir ++ "/openai_responses/requests/stream.json")
            let openAIResponsesUnknownModelRequest ← readBytes
              (fixturesDir ++ "/openai_responses/requests/unknown_model.json")
            let openAIResponsesRoutingOverrideRequest ← readBytes
              (fixturesDir ++ "/openai_responses/requests/routing_override.json")
            let openAIResponsesFiniteResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/finite.json")
            let openAIResponsesFiniteNoUsageResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/finite_no_usage.json")
            let openAIResponsesFiniteToolCallResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/finite_tool_call.json")
            let openAIResponsesFiniteErrorObjectResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/finite_error_object.json")
            let openAIResponsesFiniteEmptyObjectResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/finite_empty_object.json")
            let openAIResponsesFiniteInvalidResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/finite_invalid.json")
            let openAIResponsesErrorResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/error.json")
            let openAIResponsesStreamUsageResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/stream_usage.sse")
            let openAIResponsesStreamToolUsageResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/stream_tool_usage.sse")
            let openAIResponsesStreamErrorResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/stream_error.sse")
            let openAIResponsesStreamNoTerminalResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/stream_no_terminal.sse")
            let openAIResponsesStreamObservationCapResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/stream_observation_cap.sse")
            let openAIResponsesStreamPendingLimitResponse ← readBytes
              (fixturesDir ++ "/openai_responses/responses/stream_pending_limit.sse")
            let lookups ← IO.mkRef (0 : Nat)
            let openAILookups ← IO.mkRef (0 : Nat)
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
              openAIFiniteRequest := openAIFiniteRequest
              openAIStreamRequest := openAIStreamRequest
              openAIFiniteResponse := openAIFiniteResponse
              openAIStreamResponse := openAIStreamResponse
              openAIFiniteNoUsageResponse := openAIFiniteNoUsageResponse
              openAIFiniteToolCallResponse := openAIFiniteToolCallResponse
              openAIFiniteErrorObjectResponse := openAIFiniteErrorObjectResponse
              openAIFiniteEmptyObjectResponse := openAIFiniteEmptyObjectResponse
              openAIFiniteInvalidResponse := openAIFiniteInvalidResponse
              openAIErrorResponse := openAIErrorResponse
              openAIStreamToolUsageResponse := openAIStreamToolUsageResponse
              openAIStreamErrorResponse := openAIStreamErrorResponse
              openAIRoutingOverrideRequest := openAIRoutingOverrideRequest
              openAIUnknownModelRequest := openAIUnknownModelRequest
              openAIResponsesFiniteRequest := openAIResponsesFiniteRequest
              openAIResponsesStreamRequest := openAIResponsesStreamRequest
              openAIResponsesUnknownModelRequest := openAIResponsesUnknownModelRequest
              openAIResponsesRoutingOverrideRequest := openAIResponsesRoutingOverrideRequest
              openAIResponsesFiniteResponse := openAIResponsesFiniteResponse
              openAIResponsesFiniteNoUsageResponse := openAIResponsesFiniteNoUsageResponse
              openAIResponsesFiniteToolCallResponse := openAIResponsesFiniteToolCallResponse
              openAIResponsesFiniteErrorObjectResponse :=
                openAIResponsesFiniteErrorObjectResponse
              openAIResponsesFiniteEmptyObjectResponse :=
                openAIResponsesFiniteEmptyObjectResponse
              openAIResponsesFiniteInvalidResponse := openAIResponsesFiniteInvalidResponse
              openAIResponsesErrorResponse := openAIResponsesErrorResponse
              openAIResponsesStreamUsageResponse := openAIResponsesStreamUsageResponse
              openAIResponsesStreamToolUsageResponse := openAIResponsesStreamToolUsageResponse
              openAIResponsesStreamErrorResponse := openAIResponsesStreamErrorResponse
              openAIResponsesStreamNoTerminalResponse :=
                openAIResponsesStreamNoTerminalResponse
              openAIResponsesStreamObservationCapResponse :=
                openAIResponsesStreamObservationCapResponse
              openAIResponsesStreamPendingLimitResponse :=
                openAIResponsesStreamPendingLimitResponse
              lookups := lookups
              openAILookups := openAILookups }
          catch error =>
            IO.eprintln s!"fixture read failed: {error}"
            pure 2
  | _ =>
      IO.eprintln "usage: client-check <scenario> <port> <caFile> <fixturesDir> <syncDir>"
      pure 2

end ClientCheck

def main (args : List String) : IO UInt32 := ClientCheck.main args
