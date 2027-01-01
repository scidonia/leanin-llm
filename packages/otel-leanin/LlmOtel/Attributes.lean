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

/-- The closed attempt outcome category name; the provider error code and refusal detail are
never exported. -/
def attemptOutcomeName : AttemptOutcome → String
  | .success => "success"
  | .providerError _ _ => "provider_error"
  | .malformedStream => "malformed_stream"
  | .truncated => "truncated"
  | .limitBreach _ => "limit_breach"
  | .transportFailure => "transport_failure"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .refused _ => "refused"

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

/-- Attempt-end attributes from the payload-free terminal observation: closed outcome category,
usage availability/completeness, trailing-usage flag, SSE event count, response byte count and
bounded provider status, together with provider, operation, usage role and the validated
deployment id and configured model label. -/
def attemptEndAttributes (config : Config) (observation : Observation) : Attributes :=
  let outcomeAttrs : Attributes :=
    [ (attrOutcome, Value.string (attemptOutcomeName observation.outcome))
    , (attrUsageAvailability,
        Value.string (usageAvailabilityName observation.usage.availability))
    , (attrTrailingUsage, Value.bool observation.trailingUsage)
    , (attrSseEvents, Value.int (Int.ofNat observation.sseEvents))
    , (attrResponseBytes, Value.int (Int.ofNat observation.responseBytes)) ]
  let statusAttrs : Attributes :=
    match observation.outcome with
    | .providerError (some status) _ => [(attrProviderStatus, Value.int (Int.ofNat status))]
    | _ => []
  [ (attrProvider, Value.string observation.provider.value)
  , (attrOperation, Value.string (operationName observation.operation))
  , (attrUsageRole, Value.string (usageRoleName observation.usageRole)) ] ++
    deploymentAttributes config observation.deploymentId ++ outcomeAttrs ++ statusAttrs

/-- Attempt-end span status: success is `ok`, every other closed outcome is `error`; the
message stays empty. -/
def attemptEndStatus (observation : Observation) : Status :=
  { code := match observation.outcome with | .success => .ok | _ => .error }

end LlmOtel
