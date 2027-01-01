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

def observeStream (limits : StreamLimits) (stream : String) : Llm.DeepSeek.ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def expectSummaryFields (label : String) (observation : Observation)
    (requestSummary : RequestSummary) : IO Unit := do
  ensure (observation.provider == requestSummary.provider)
    s!"{label}: provider {repr observation.provider} differs from summary"
  ensure (observation.operation == requestSummary.operation)
    s!"{label}: operation {repr observation.operation} differs from summary"
  ensure (observation.requestedModel == requestSummary.requestedModel)
    s!"{label}: requestedModel {repr observation.requestedModel} differs from summary"

def expectSnapshotFields (label : String) (observation : Observation)
    (snapshot : Llm.DeepSeek.ObserveSnapshot) : IO Unit := do
  ensure (observation.observedModel == snapshot.observedModel)
    s!"{label}: observedModel {repr observation.observedModel} differs from snapshot"
  ensure (observation.usage == snapshot.usage)
    s!"{label}: usage {repr observation.usage} differs from snapshot"
  ensure (observation.sseEvents == snapshot.eventCount)
    s!"{label}: sseEvents {observation.sseEvents} differs from snapshot eventCount"
  ensure (observation.trailingUsage == snapshot.trailingUsage)
    s!"{label}: trailingUsage {observation.trailingUsage} differs from snapshot"
  ensure (observation.responseBytes == snapshot.observedBytes)
    s!"{label}: responseBytes {observation.responseBytes} differs from snapshot observedBytes"
  ensure (observation.observationTruncated == snapshot.observationTruncated)
    s!"{label}: observationTruncated {observation.observationTruncated} differs from snapshot {snapshot.observationTruncated}"

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"stream\":true}"
  let input : RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
  }
  let admitted ←
    match Llm.Request.admit RequestLimits.default input with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"admission failed: {repr error}"
  let requestSummary := Llm.Request.summary admitted
  ensure (requestSummary.provider == ProviderId.deepSeek) "summary provider"
  ensure (requestSummary.operation == .chatCompletions) "summary operation"
  ensure (requestSummary.requestedModel == "deepseek-chat") "summary requested model"
  ensure (requestSummary.mode == .stream) "summary stream mode"

  let depId ←
    match DeploymentId.ofString "dep-primary" with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"deployment id: {repr error}"
  ensure (DeploymentId.value depId == "dep-primary") "deployment id value"

  let cleanStream :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_cache_hit_tokens\":4,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}\n\n" ++
    "data: [DONE]\n\n"
  let cleanSnapshot := observeStream StreamLimits.default cleanStream
  ensure (cleanSnapshot.observedModel == some "deepseek-chat") "fixture observedModel"
  ensure (cleanSnapshot.usage.availability == .complete) "fixture usage availability"
  ensure (cleanSnapshot.usage.input == .known 10) "fixture usage input"
  ensure (cleanSnapshot.usage.output == .known 5) "fixture usage output"
  ensure (cleanSnapshot.usage.totalReported == .known 15) "fixture usage total"
  ensure (cleanSnapshot.usage.cacheRead == .known 4) "fixture usage cacheRead"
  ensure (cleanSnapshot.usage.reasoning == .known 2) "fixture usage reasoning"
  ensure (cleanSnapshot.eventCount == 3)
    s!"fixture eventCount {cleanSnapshot.eventCount} is not 3"
  ensure cleanSnapshot.trailingUsage "fixture trailingUsage is false"
  ensure (cleanSnapshot.observedBytes == cleanStream.toUTF8.size)
    "fixture observedBytes differs from stream byte size"
  ensure (!cleanSnapshot.observationTruncated)
    "fixture observationTruncated is true"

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
  | .known amountMinor _ _ _ _ _ =>
      ensure (amountMinor == 20)
        s!"fixture estimate amount {amountMinor} is not 20"
  | .unknown reason =>
      throw <| IO.userError s!"fixture estimate is unknown: {repr reason}"

  let providerOutcome : AttemptOutcome := .providerError (some 500) (some "server_error")
  let refusedOutcome : AttemptOutcome :=
    .refused { code := .deploymentNotFound, param := some "deployment" }

  let full := Observation.ofAttempt requestSummary (some depId) .relay .success
    cleanSnapshot (some estimate)
  expectSummaryFields "full" full requestSummary
  expectSnapshotFields "full" full cleanSnapshot
  ensure (full.deploymentId == some (DeploymentId.value depId))
    s!"full: deploymentId {repr full.deploymentId} differs"
  ensure (full.deploymentId == some "dep-primary")
    s!"full: deploymentId {repr full.deploymentId} is not some dep-primary"
  ensure (full.observedModel == some "deepseek-chat")
    s!"full: observedModel {repr full.observedModel} differs"
  ensure (full.usage.availability == .complete) "full: usage availability is not complete"
  ensure (full.usage.input == .known 10) "full: usage input is not 10"
  ensure (full.usage.output == .known 5) "full: usage output is not 5"
  ensure (full.usage.totalReported == .known 15) "full: usage totalReported is not 15"
  ensure (full.usage.cacheRead == .known 4) "full: usage cacheRead is not 4"
  ensure (full.usage.reasoning == .known 2) "full: usage reasoning is not 2"
  ensure (full.usage.derivedTotal == .known 15) "full: usage derivedTotal is not 15"
  ensure (full.sseEvents == 3) s!"full: sseEvents {full.sseEvents} is not 3"
  ensure (full.trailingUsage == cleanSnapshot.trailingUsage)
    "full: trailingUsage differs from snapshot"
  ensure (full.responseBytes == cleanStream.toUTF8.size)
    s!"full: responseBytes {full.responseBytes} differs from stream byte size"
  ensure (full.usageRole == .relay)
    s!"full: usageRole {repr full.usageRole} is not relay"
  ensure (full.outcome == .success)
    s!"full: outcome {repr full.outcome} is not success"
  ensure (full.cost == some estimate)
    s!"full: cost {repr full.cost} differs from some estimate"

  let minimal := Observation.ofAttempt requestSummary none .owner providerOutcome
    cleanSnapshot none
  expectSummaryFields "minimal" minimal requestSummary
  expectSnapshotFields "minimal" minimal cleanSnapshot
  ensure (minimal.deploymentId == none)
    s!"minimal: deploymentId {repr minimal.deploymentId} is not none"
  ensure (minimal.cost == none)
    s!"minimal: cost {repr minimal.cost} is not none"
  ensure (minimal.usageRole == .owner)
    s!"minimal: usageRole {repr minimal.usageRole} is not owner"
  ensure (minimal.outcome == providerOutcome)
    s!"minimal: outcome {repr minimal.outcome} differs from the provider error"

  let ownerError := Observation.ofAttempt requestSummary (some depId) .owner
    providerOutcome cleanSnapshot (some estimate)
  expectSummaryFields "owner error" ownerError requestSummary
  expectSnapshotFields "owner error" ownerError cleanSnapshot
  ensure (ownerError.deploymentId == some "dep-primary")
    s!"owner error: deploymentId {repr ownerError.deploymentId} differs"
  ensure (ownerError.usageRole == .owner)
    s!"owner error: usageRole {repr ownerError.usageRole} is not owner"
  ensure (ownerError.outcome == providerOutcome)
    s!"owner error: outcome {repr ownerError.outcome} differs from the provider error"
  ensure (ownerError.cost == some estimate)
    s!"owner error: cost {repr ownerError.cost} differs from some estimate"

  let refusedObservation := Observation.ofAttempt requestSummary (some depId) .relay
    refusedOutcome cleanSnapshot none
  expectSummaryFields "refused" refusedObservation requestSummary
  expectSnapshotFields "refused" refusedObservation cleanSnapshot
  ensure (refusedObservation.deploymentId == some "dep-primary")
    s!"refused: deploymentId {repr refusedObservation.deploymentId} differs"
  ensure (refusedObservation.usageRole == .relay)
    s!"refused: usageRole {repr refusedObservation.usageRole} is not relay"
  ensure (refusedObservation.outcome == refusedOutcome)
    s!"refused: outcome {repr refusedObservation.outcome} differs from refused"
  ensure (refusedObservation.outcome ==
      .refused { code := .deploymentNotFound, param := some "deployment" })
    s!"refused: outcome {repr refusedObservation.outcome} differs from the refused value"
  ensure (refusedObservation.cost == none)
    s!"refused: cost {repr refusedObservation.cost} is not none"

  let truncatedLimits : StreamLimits :=
    { StreamLimits.default with maxResponseBytes := some 3 }
  let truncatedSnapshot := observeStream truncatedLimits "data: ok\n\n"
  ensure (truncatedSnapshot.breach == none)
    s!"truncated: snapshot breach {repr truncatedSnapshot.breach} is not none"
  ensure truncatedSnapshot.observationTruncated
    "truncated: snapshot observationTruncated is false"
  ensure (truncatedSnapshot.observedBytes == 3)
    s!"truncated: snapshot observedBytes {truncatedSnapshot.observedBytes} is not 3"
  let truncatedOutcome := Llm.DeepSeek.classifyCleanEnd truncatedSnapshot
  ensure (truncatedOutcome == .truncated)
    s!"truncated: outcome {repr truncatedOutcome} is not truncated"
  let truncatedObservation := Observation.ofAttempt requestSummary (some depId) .relay
    truncatedOutcome truncatedSnapshot none
  expectSummaryFields "truncated" truncatedObservation requestSummary
  expectSnapshotFields "truncated" truncatedObservation truncatedSnapshot
  ensure truncatedObservation.observationTruncated
    "truncated: observation observationTruncated is false"
  ensure (truncatedObservation.outcome == .truncated)
    s!"truncated: observation outcome {repr truncatedObservation.outcome} is not truncated"
  ensure (truncatedObservation.responseBytes == 3)
    s!"truncated: observation responseBytes {truncatedObservation.responseBytes} is not 3"

  IO.println "C8e: PASS"
