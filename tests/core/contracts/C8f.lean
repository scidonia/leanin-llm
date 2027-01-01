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

def observeStream (limits : StreamLimits) (stream : String) : Llm.DeepSeek.ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def main : IO Unit := do
  let payloadMarker := "SECRET_PAYLOAD_MARKER"
  let credentialMarker := "Bearer SECRET_CREDENTIAL_MARKER"
  let errorMarker := "SECRET_PROVIDER_BODY"

  let requestBodyString :=
    "{\"model\":\"deepseek-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"" ++
      payloadMarker ++ " " ++ credentialMarker ++ "\"}],\"stream\":true}"
  let input : RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := requestBodyString.toUTF8
  }
  let admitted ←
    match Llm.Request.admit RequestLimits.default input with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"admission failed: {repr error}"
  let requestSummary := Llm.Request.summary admitted
  ensure (requestSummary.requestedModel == "deepseek-chat")
    s!"summary requested model {repr requestSummary.requestedModel} differs"

  let errorStream :=
    "data: {\"error\":{\"code\":\"overloaded\",\"message\":\"" ++ errorMarker ++
      "\"}}\n\ndata: [DONE]\n\n"
  let errorSnapshot := observeStream StreamLimits.default errorStream
  let outcome : AttemptOutcome := Llm.DeepSeek.classifyCleanEnd errorSnapshot

  let cleanStream :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
    "data: [DONE]\n\n"
  let cleanSnapshot := observeStream StreamLimits.default cleanStream
  let usd ←
    match Currency.ofString "USD" with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"currency: {repr error}"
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
  let estimate := Llm.Pricing.estimate table cleanSnapshot.usage
  match estimate with
  | .known .. => pure ()
  | .unknown reason =>
      throw <| IO.userError s!"fixture estimate is unknown: {repr reason}"
  let depId ←
    match DeploymentId.ofString "dep-primary" with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"deployment id: {repr error}"

  let observation := Observation.ofAttempt requestSummary (some depId) .relay outcome
    errorSnapshot (some estimate)

  -- The affirmative controls tie each absent-marker check to the same detector succeeding on
  -- the input that carries the marker.
  ensure (hasSubstring requestBodyString payloadMarker)
    "control: request body does not contain SECRET_PAYLOAD_MARKER"
  ensure (hasSubstring requestBodyString credentialMarker)
    "control: request body does not contain Bearer SECRET_CREDENTIAL_MARKER"
  ensure (hasSubstring errorStream errorMarker)
    "control: error stream does not contain SECRET_PROVIDER_BODY"
  ensure (outcome == .providerError none (some "overloaded"))
    s!"fixture outcome {repr outcome} is not the provider error"

  let rendered := s!"{repr observation}"
  ensure (hasSubstring rendered "deepseek-chat")
    "positive rendering control: observation rendering does not contain deepseek-chat"

  ensure (hasSubstring requestBodyString payloadMarker)
    "control for payload absence: detector failed on the request body"
  ensure (!hasSubstring rendered payloadMarker)
    "observation rendering leaks SECRET_PAYLOAD_MARKER"
  ensure (hasSubstring requestBodyString credentialMarker)
    "control for credential absence: detector failed on the request body"
  ensure (!hasSubstring rendered credentialMarker)
    "observation rendering leaks Bearer SECRET_CREDENTIAL_MARKER"
  ensure (hasSubstring errorStream errorMarker)
    "control for provider body absence: detector failed on the error stream"
  ensure (!hasSubstring rendered errorMarker)
    "observation rendering leaks SECRET_PROVIDER_BODY"
  ensure (!hasSubstring rendered "Authorization")
    "observation rendering contains Authorization"
  ensure (!hasSubstring rendered "Bearer")
    "observation rendering contains Bearer"
  ensure (!hasSubstring rendered "https://")
    "observation rendering contains an https:// URL"

  let deploymentText :=
    match observation.deploymentId with
    | some value => value
    | none => ""
  let observedModelText := observation.observedModel.getD ""
  let fieldTexts : List (String × String) := [
    ("requestedModel", observation.requestedModel),
    ("deploymentId", deploymentText),
    ("observedModel", observedModelText),
    ("usageRole", s!"{repr observation.usageRole}"),
    ("outcome", s!"{repr observation.outcome}"),
    ("cost", s!"{repr observation.cost}")
  ]
  for (fieldName, text) in fieldTexts do
    ensure (!hasSubstring text payloadMarker)
      s!"{fieldName} leaks SECRET_PAYLOAD_MARKER"
    ensure (!hasSubstring text credentialMarker)
      s!"{fieldName} leaks Bearer SECRET_CREDENTIAL_MARKER"
    ensure (!hasSubstring text errorMarker)
      s!"{fieldName} leaks SECRET_PROVIDER_BODY"
    ensure (!hasSubstring text "Authorization")
      s!"{fieldName} contains Authorization"
    ensure (!hasSubstring text "Bearer")
      s!"{fieldName} contains Bearer"
    ensure (!hasSubstring text "https://")
      s!"{fieldName} contains an https:// URL"

  -- The observation's fields are exactly the retained provider-neutral fields.
  let expectedObservation : Observation := Observation.mk
    requestSummary.provider
    requestSummary.operation
    requestSummary.requestedModel
    (some "dep-primary")
    errorSnapshot.observedModel
    .relay
    outcome
    errorSnapshot.usage
    (some estimate)
    errorSnapshot.eventCount
    errorSnapshot.trailingUsage
    errorSnapshot.observedBytes
    errorSnapshot.observationTruncated
  ensure (observation == expectedObservation)
    "observation is not exactly the retained provider-neutral fields"
  ensure (observation.observationTruncated == errorSnapshot.observationTruncated)
    "observation observationTruncated differs from snapshot"

  IO.println "C8f: PASS"
