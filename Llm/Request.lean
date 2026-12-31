import Llm.Error
import Llm.Limits
import Llm.Json
import Llm.Deployment
import Llm.DeepSeek.Inspect

/-!
# `Llm.Request`

Provider-dispatched request admission and the opaque validated request. A caller supplies only a
provider, an operation, native body bytes and optional native headers; there is no field for a
host, URL, origin, path, query, authority or caller credential, so a caller target cannot be
expressed. Admission preserves the input bytes unchanged and exposes only a payload-free summary.
-/

namespace Llm.Request

open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.DeepSeek.Inspect

/-- A provider-native request as supplied by the caller. -/
structure RequestInput where
  provider : ProviderId
  operation : Operation
  body : ByteArray
  nativeHeaders : List (String × String) := []

/-- The admission summary of a validated request. It carries no payload bytes. -/
structure RequestSummary where
  provider : ProviderId
  operation : Operation
  requestedModel : String
  mode : Mode
  bodyBytesCount : Nat
  nativeHeaderCount : Nat
deriving DecidableEq, Repr

private structure ValidatedRequestImpl where
  summaryValue : RequestSummary
  bodyValue : ByteArray

/-- An admitted request binding its summary and original body bytes. It is built only by
admission and exposes only its summary; the body bytes stay sealed. -/
@[irreducible] def ValidatedRequest : Type := ValidatedRequestImpl

private def mkValidatedRequest (summaryValue : RequestSummary) (bodyValue : ByteArray) :
    ValidatedRequest := by
  unfold ValidatedRequest
  exact { summaryValue := summaryValue, bodyValue := bodyValue }

/-- The payload-free summary of an admitted request. -/
def summary (request : ValidatedRequest) : RequestSummary := by
  unfold ValidatedRequest at request
  have impl : ValidatedRequestImpl := request
  exact impl.summaryValue

private structure ExchangePlanImpl where
  requestValue : ValidatedRequest
  deploymentValue : Deployment
  upstreamModelValue : String

/-- An opaque planned exchange binding the admitted request, the selected deployment and the
resolved upstream model. Built only by `Request.plan`; it exposes read-only accessors and no
body-byte accessor. -/
@[irreducible] def ExchangePlan : Type := ExchangePlanImpl

private def mkExchangePlan (requestValue : ValidatedRequest) (deploymentValue : Deployment)
    (upstreamModelValue : String) : ExchangePlan := by
  unfold ExchangePlan
  exact {
    requestValue := requestValue
    deploymentValue := deploymentValue
    upstreamModelValue := upstreamModelValue
  }

private def exchangePlanImpl (plan : ExchangePlan) : ExchangePlanImpl := by
  unfold ExchangePlan at plan
  exact plan

/-- The payload-free summary of the admitted request a plan was built from. -/
def planSummary (plan : ExchangePlan) : RequestSummary :=
  summary (exchangePlanImpl plan).requestValue

/-- The identifier of the deployment selected for a plan. -/
def planDeploymentId (plan : ExchangePlan) : DeploymentId :=
  (exchangePlanImpl plan).deploymentValue.id

/-- The requested model of a planned exchange. -/
def planRequestedModel (plan : ExchangePlan) : String :=
  (summary (exchangePlanImpl plan).requestValue).requestedModel

/-- The resolved upstream model of a planned exchange. -/
def planUpstreamModel (plan : ExchangePlan) : String :=
  (exchangePlanImpl plan).upstreamModelValue

/-- The response delivery mode of a planned exchange. -/
def planMode (plan : ExchangePlan) : Mode :=
  (summary (exchangePlanImpl plan).requestValue).mode

/-- The explicit usage role of the deployment selected for a plan. -/
def planUsageRole (plan : ExchangePlan) : UsageRole :=
  (exchangePlanImpl plan).deploymentValue.usageRole

/-- The byte count of the admitted native request body of a plan. -/
def planBodyBytesCount (plan : ExchangePlan) : Nat :=
  (summary (exchangePlanImpl plan).requestValue).bodyBytesCount

/-- The canonical origin of the deployment selected for a plan. -/
def planOrigin (plan : ExchangePlan) : Origin :=
  (exchangePlanImpl plan).deploymentValue.origin

/-- The optional API version of the deployment selected for a plan. -/
def planApiVersion (plan : ExchangePlan) : Option String :=
  (exchangePlanImpl plan).deploymentValue.apiVersion

/-- The non-secret credential reference of the deployment selected for a plan. -/
def planCredentialRef (plan : ExchangePlan) : CredentialRef :=
  (exchangePlanImpl plan).deploymentValue.credentialRef

/-- Plan a DeepSeek exchange: require the DeepSeek provider and Chat Completions operation,
look up the deployment by `(provider, operation, requestedModel)`, refuse a missing deployment
or a rewritten upstream model, and resolve an absent `upstreamModel` to `requestedModel`. No
credential is touched by planning and no body bytes leave the module. -/
def plan (registry : DeploymentRegistry) (request : ValidatedRequest) :
    Except Error ExchangePlan := do
  let requestSummary := summary request
  if requestSummary.provider != ProviderId.deepSeek then
    throw { code := .unsupportedParameter, param := some "provider" }
  match requestSummary.operation with
  | .chatCompletions => pure ()
  | _ => throw { code := .unsupportedParameter, param := some "operation" }
  match DeploymentRegistry.lookup registry requestSummary.provider
      requestSummary.operation requestSummary.requestedModel with
  | none => throw { code := .deploymentNotFound }
  | some deployment =>
      let resolved ←
        match deployment.upstreamModel with
        | none => pure requestSummary.requestedModel
        | some candidate =>
            if candidate == requestSummary.requestedModel then pure candidate
            else throw { code := .modelRewriteUnsupported }
      pure (mkExchangePlan request deployment resolved)

private def admitDeepSeek (limits : RequestLimits) (input : RequestInput) :
    Except Error ValidatedRequest := do
  match input.operation with
  | .chatCompletions => pure ()
  | _ => throw { code := .unsupportedParameter, param := some "operation" }
  match input.nativeHeaders with
  | [] => pure ()
  | _ :: _ => throw { code := .unsupportedHeader }
  if limits.exceedsBodyBytes input.body.size then
    throw { code := .requestTooLarge }
  let inspected ← inspectBody limits input.body
  let summaryValue : RequestSummary := {
    provider := input.provider
    operation := input.operation
    requestedModel := inspected.model
    mode := inspected.mode
    bodyBytesCount := input.body.size
    nativeHeaderCount := input.nativeHeaders.length
  }
  pure (mkValidatedRequest summaryValue input.body)

/-- Admit a native request under the request limits, dispatching by provider. Unknown providers,
unsupported operations, caller native headers for DeepSeek and over-limit bodies are refused
before any JSON is parsed. -/
def admit (limits : RequestLimits) (input : RequestInput) : Except Error ValidatedRequest :=
  match input.provider.value with
  | "deepseek" => admitDeepSeek limits input
  | _ => .error { code := .unsupportedParameter, param := some "provider" }

end Llm.Request
