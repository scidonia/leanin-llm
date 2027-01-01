import Llm.Instrumentation
import LlmOtel.Config
import Otel

/-!
# `LlmOtel.Attributes`

Closed mappings from the payload-free lifecycle facts and the terminal observation to span
attributes and status. Every emitted string is a fixed closed label, a validated deployment id,
or a configured model label looked up by that deployment id; raw caller or observed model
strings, provider error code text, refusal parameters and payload content are never read into
an attribute.
-/

namespace LlmOtel

open Llm.Instrumentation
open Llm.Deployment
open Llm.Lifecycle
open Llm.Usage
open Llm.Error
open Otel

/-- The fixed attribute key holding the observing ingress surface. -/
def attrSurface : String := "llm.surface"

/-- The fixed attribute key holding the validated provider identifier. -/
def attrProvider : String := "llm.provider"

/-- The fixed attribute key holding the closed operation name. -/
def attrOperation : String := "llm.operation"

/-- The fixed attribute key holding the closed response delivery mode. -/
def attrMode : String := "llm.mode"

/-- The fixed attribute key holding the closed usage role. -/
def attrUsageRole : String := "llm.usage.role"

/-- The fixed attribute key holding a validated deployment id. -/
def attrDeploymentId : String := "llm.deployment.id"

/-- The fixed attribute key holding a configured model label. -/
def attrModelLabel : String := "llm.model.label"

/-- The fixed attribute key holding the closed outcome category. -/
def attrOutcome : String := "llm.outcome"

/-- The fixed attribute key holding the closed usage availability name. -/
def attrUsageAvailability : String := "llm.usage.availability"

/-- The fixed attribute key holding whether trailing usage was observed. -/
def attrTrailingUsage : String := "llm.trailing_usage"

/-- The fixed attribute key holding the observed SSE event count. -/
def attrSseEvents : String := "llm.sse_events"

/-- The fixed attribute key holding the observed response byte count. -/
def attrResponseBytes : String := "llm.response_bytes"

/-- The fixed attribute key holding a bounded provider HTTP status, when present. -/
def attrProviderStatus : String := "llm.provider.status"

/-- The closed surface name. -/
def surfaceName : Surface → String
  | .client => "client"
  | .gateway => "gateway"

/-- The closed ingress outcome name. -/
def ingressOutcomeName : IngressOutcome → String
  | .completed => "completed"
  | .refused => "refused"
  | .cancelled => "cancelled"
  | .deadline => "deadline"
  | .limitBreach => "limit_breach"
  | .closedEarly => "closed_early"
  | .failed => "failed"

/-- The closed operation name. -/
def operationName : Operation → String
  | .chatCompletions => "chat_completions"
  | .responses => "responses"
  | .messages => "messages"

/-- The closed response delivery mode name. -/
def modeName : Mode → String
  | .finite => "finite"
  | .stream => "stream"

/-- The closed usage role name. -/
def usageRoleName : UsageRole → String
  | .owner => "owner"
  | .relay => "relay"

/-- The closed terminal outcome category; provider error code strings and refusal details are
dropped at this boundary and never reach a terminal fact. -/
inductive OutcomeCategory where
  | success
  | providerError
  | malformedStream
  | truncated
  | limitBreach
  | transportFailure
  | deadline
  | cancelled
  | refused
deriving DecidableEq, Repr

/-- Map an attempt outcome to its closed category, keeping the provider status when present. -/
def outcomeCategory : AttemptOutcome → OutcomeCategory
  | .success => .success
  | .providerError _ _ => .providerError
  | .malformedStream => .malformedStream
  | .truncated => .truncated
  | .limitBreach _ => .limitBreach
  | .transportFailure => .transportFailure
  | .deadline => .deadline
  | .cancelled => .cancelled
  | .refused _ => .refused

/-- The closed terminal outcome category name; the provider error code and refusal detail are
never exported. -/
def outcomeCategoryName : OutcomeCategory → String
  | .success => "success"
  | .providerError => "provider_error"
  | .malformedStream => "malformed_stream"
  | .truncated => "truncated"
  | .limitBreach => "limit_breach"
  | .transportFailure => "transport_failure"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .refused => "refused"

/-- The closed attempt outcome category name. -/
def attemptOutcomeName (outcome : AttemptOutcome) : String :=
  outcomeCategoryName (outcomeCategory outcome)

/-- The closed provider HTTP status carried by a provider-error outcome, if any. -/
def providerStatus? (outcome : AttemptOutcome) : Option Nat :=
  match outcome with
  | .providerError (some status) _ => some status
  | _ => none

/-- The fixed severity of a terminal attempt log record: success is `info`, truncation, limit
breach, deadline and cancellation are `warn`, and provider errors, malformed streams, transport
failures and refusals are `error`. -/
def outcomeSeverity : OutcomeCategory → Otel.Severity
  | .success => .info
  | .truncated | .limitBreach | .deadline | .cancelled => .warn
  | .providerError | .malformedStream | .transportFailure | .refused => .error

/-- The closed usage availability name. -/
def usageAvailabilityName : UsageAvailability → String
  | .unknown => "unknown"
  | .«partial» => "partial"
  | .complete => "complete"

private def isDeploymentIdChar (c : Char) : Bool :=
  ('A' ≤ c && c ≤ 'Z') || ('a' ≤ c && c ≤ 'z') || ('0' ≤ c && c ≤ '9') ||
    c == '.' || c == '_' || c == '-'

/-- A deployment id is non-empty, at most 64 characters, and drawn from `[A-Za-z0-9._-]`. -/
def validDeploymentId (id : String) : Bool :=
  !id.isEmpty && id.length ≤ 64 && id.all isDeploymentIdChar

/-- The configured bounded model label for a validated deployment id, or `none` when the id is
absent, invalid or unmapped. -/
def configuredLabel? (config : Config) (deploymentId : String) : Option String :=
  if !validDeploymentId deploymentId then none
  else (config.modelLabels.find? (fun entry => entry.1 == deploymentId)).map (·.2)

/-- The validated deployment id and its configured model label attributes, if any; an absent or
invalid deployment id emits neither, and an unmapped deployment id emits no model label. -/
def deploymentAttributes (config : Config) (deploymentId : Option String) : Attributes :=
  match deploymentId with
  | none => []
  | some id =>
      if validDeploymentId id then
        (attrDeploymentId, Value.string id) ::
          match configuredLabel? config id with
          | none => []
          | some label => [(attrModelLabel, Value.string label)]
      else []

/-- Ingress-start attributes: only the observing surface from `IngressFacts`. -/
def ingressStartAttributes (facts : IngressFacts) : Attributes :=
  [(attrSurface, Value.string (surfaceName facts.surface))]

/-- Ingress-end attributes: the closed outcome and, when dispatched, the response mode. -/
def ingressEndAttributes (facts : IngressEndFacts) : Attributes :=
  (attrOutcome, Value.string (ingressOutcomeName facts.outcome)) ::
    match facts.mode with
    | none => []
    | some mode => [(attrMode, Value.string (modeName mode))]

/-- Ingress-end span status: completed is `ok`, every other closed outcome is `error`; the
message stays empty. -/
def ingressEndStatus (facts : IngressEndFacts) : Status :=
  { code := match facts.outcome with | .completed => .ok | _ => .error }

/-- Attempt-start attributes: closed facts and the validated deployment id with its configured
model label only. -/
def attemptStartAttributes (config : Config) (facts : AttemptFacts) : Attributes :=
  [ (attrProvider, Value.string facts.provider.value)
  , (attrOperation, Value.string (operationName facts.operation))
  , (attrMode, Value.string (modeName facts.mode))
  , (attrUsageRole, Value.string (usageRoleName facts.usageRole)) ] ++
    deploymentAttributes config facts.deploymentId

/-- The fixed body string of every structured terminal attempt log record. -/
def terminalLogBody : String := "llm attempt terminal"

/-- The fixed usage counter instrument names: one per known usage count, with nested categories
kept separate and the provider-reported total kept apart from the derived input-plus-output sum. -/
def counterInputTokens : String := "llm.usage.input_tokens"
def counterOutputTokens : String := "llm.usage.output_tokens"
def counterTotalReportedTokens : String := "llm.usage.total_reported_tokens"
def counterCacheReadTokens : String := "llm.usage.cache_read_tokens"
def counterCacheWriteTokens : String := "llm.usage.cache_write_tokens"
def counterReasoningTokens : String := "llm.usage.reasoning_tokens"

/-- Closed terminal attributes shared by the structured log and the usage counter increments:
provider, operation, optional response mode, usage role, validated deployment id with configured
model label, outcome category, usage availability, trailing-usage flag, SSE event count, response
byte count and bounded provider status. No model strings, provider error code, refusal detail or
payload content enters this list. -/
def terminalAttributes (config : Config) (observation : Observation)
    (mode : Option Mode) : Attributes :=
  let outcomeAttrs : Attributes :=
    [ (attrOutcome, Value.string (attemptOutcomeName observation.outcome))
    , (attrUsageAvailability,
        Value.string (usageAvailabilityName observation.usage.availability))
    , (attrTrailingUsage, Value.bool observation.trailingUsage)
    , (attrSseEvents, Value.int (Int.ofNat observation.sseEvents))
    , (attrResponseBytes, Value.int (Int.ofNat observation.responseBytes)) ]
  let statusAttrs : Attributes :=
    match providerStatus? observation.outcome with
    | some status => [(attrProviderStatus, Value.int (Int.ofNat status))]
    | none => []
  let modeAttrs : Attributes :=
    match mode with
    | none => []
    | some responseMode => [(attrMode, Value.string (modeName responseMode))]
  [ (attrProvider, Value.string observation.provider.value)
  , (attrOperation, Value.string (operationName observation.operation)) ] ++
    modeAttrs ++
    [ (attrUsageRole, Value.string (usageRoleName observation.usageRole)) ] ++
    deploymentAttributes config observation.deploymentId ++ outcomeAttrs ++ statusAttrs

/-- Attempt-end attributes from the payload-free terminal observation: closed outcome category,
usage availability/completeness, trailing-usage flag, SSE event count, response byte count and
bounded provider status, together with provider, operation, usage role and the validated
deployment id and configured model label. -/
def attemptEndAttributes (config : Config) (observation : Observation) : Attributes :=
  terminalAttributes config observation none

/-- The known usage counts carried into a terminal emission task; a missing count is absent, while
a known zero is retained as a genuine zero. -/
structure TerminalCounts where
  input : Option Nat := none
  output : Option Nat := none
  totalReported : Option Nat := none
  cacheRead : Option Nat := none
  cacheWrite : Option Nat := none
  reasoning : Option Nat := none
deriving DecidableEq, Repr

/-- Extract only known usage counts; missing counts stay absent and nested categories remain
separate from input/output. -/
def knownCount? : Count → Option Nat
  | .known value => some value
  | .missing => none

/-- Build the closed terminal counts from a usage report. -/
def TerminalCounts.ofUsage (usage : UsageReport) : TerminalCounts :=
  { input := knownCount? usage.input
    output := knownCount? usage.output
    totalReported := knownCount? usage.totalReported
    cacheRead := knownCount? usage.cacheRead
    cacheWrite := knownCount? usage.cacheWrite
    reasoning := knownCount? usage.reasoning }

/-- The closed facts carried by one queued terminal-emission task: the closed outcome category and
severity, closed attributes, known counts, usage role and the valid attempt span context if one
exists. Raw model strings, provider error codes and refusal details are not part of this value. -/
structure TerminalFacts where
  outcome : OutcomeCategory
  severity : Otel.Severity
  attributes : Attributes
  counts : TerminalCounts
  usageRole : UsageRole
  spanContext : Option SpanContext
deriving Repr

/-- Build the closed terminal facts of one terminal observation, including the configured model
label lookup by validated deployment id and the attempt span context only when it is valid. -/
def terminalFacts (config : Config) (observation : Observation)
    (mode : Option Mode) (spanContext : Option SpanContext) : TerminalFacts :=
  let category := outcomeCategory observation.outcome
  { outcome := category
    severity := outcomeSeverity category
    attributes := terminalAttributes config observation mode
    counts := TerminalCounts.ofUsage observation.usage
    usageRole := observation.usageRole
    spanContext :=
      match spanContext with
      | some context => if context.isValid then some context else none
      | none => none }

/-- Attempt-end span status: success is `ok`, every other closed outcome is `error`; the
message stays empty. -/
def attemptEndStatus (observation : Observation) : Status :=
  { code := match observation.outcome with | .success => .ok | _ => .error }

end LlmOtel
