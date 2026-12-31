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

private def validatedRequestImpl (request : ValidatedRequest) : ValidatedRequestImpl := by
  unfold ValidatedRequest at request
  exact request

/-- The payload-free summary of an admitted request. -/
def summary (request : ValidatedRequest) : RequestSummary :=
  (validatedRequestImpl request).summaryValue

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

private def isHeaderNameChar (c : Char) : Bool :=
  let n := c.toNat
  (48 ≤ n && n ≤ 57) || (65 ≤ n && n ≤ 90) || (97 ≤ n && n ≤ 122)
    || c == '!' || c == '#' || c == '$' || c == '%' || c == '&' || c == '\''
    || c == '*' || c == '+' || c == '-' || c == '.' || c == '^' || c == '_'
    || c == '`' || c == '|' || c == '~'

private def isHeaderValueChar (c : Char) : Bool :=
  let n := c.toNat
  n == 9 || (32 ≤ n && n ≤ 126)

private def isPathChar (c : Char) : Bool :=
  let n := c.toNat
  33 ≤ n && n ≤ 126 && c != '?' && c != '#'

private def isQueryChar (c : Char) : Bool :=
  let n := c.toNat
  33 ≤ n && n ≤ 126 && c != '#'

private def isValidPath (path : String) : Bool :=
  !path.isEmpty && path.startsWith "/" && path.length ≤ 4096
    && path.toList.all isPathChar

private def isValidQuery : Option String → Bool
  | none => true
  | some query => !query.isEmpty && query.length ≤ 4096 && query.toList.all isQueryChar

private def isValidHeaderName (name : String) : Bool :=
  !name.isEmpty && name.length ≤ 256 && name.toList.all isHeaderNameChar

private def isValidHeaderValue (value : String) : Bool :=
  value.length ≤ 8192 && value.toList.all isHeaderValueChar

private def validateHeaders (headers : List (String × String)) : Except Error Unit :=
  if headers.length > 128 then
    .error { code := .invalidHeaderValue, param := some "headers" }
  else
    match headers.find? (fun (name, value) =>
        !isValidHeaderName name || !isValidHeaderValue value) with
    | none => .ok ()
    | some (name, _) =>
        if !isValidHeaderName name then
          .error { code := .invalidHeaderValue, param := some "headerName" }
        else
          .error { code := .invalidHeaderValue, param := some name }

private structure UpstreamRequestImpl where
  methodValue : String
  originValue : String
  pathValue : String
  queryValue : Option String
  headersValue : List (String × String)
  bodyValue : ByteArray

/-- An opaque freshly assembled upstream request carrying the sealed admitted body bytes and an
allowlisted header list. Built only by `Request.assembleUpstream`; the body bytes are readable
only through the read-only `bodyBytes` accessor of this outbound request. -/
@[irreducible] def UpstreamRequest : Type := UpstreamRequestImpl

private def mkUpstreamRequest (methodValue : String) (originValue : String) (pathValue : String)
    (queryValue : Option String) (headersValue : List (String × String))
    (bodyValue : ByteArray) : UpstreamRequest := by
  unfold UpstreamRequest
  exact {
    methodValue := methodValue
    originValue := originValue
    pathValue := pathValue
    queryValue := queryValue
    headersValue := headersValue
    bodyValue := bodyValue
  }

private def upstreamRequestImpl (request : UpstreamRequest) : UpstreamRequestImpl := by
  unfold UpstreamRequest at request
  exact request

/-- The HTTP method of an assembled upstream request, always `"POST"`. -/
def method (request : UpstreamRequest) : String :=
  (upstreamRequestImpl request).methodValue

/-- The canonical origin the upstream request is addressed to. -/
def origin (request : UpstreamRequest) : String :=
  (upstreamRequestImpl request).originValue

/-- The provider-owned request path of an assembled upstream request. -/
def path (request : UpstreamRequest) : String :=
  (upstreamRequestImpl request).pathValue

/-- The optional query of an assembled upstream request. -/
def query (request : UpstreamRequest) : Option String :=
  (upstreamRequestImpl request).queryValue

/-- The allowlisted header list of an assembled upstream request, in its emitted order. -/
def headers (request : UpstreamRequest) : List (String × String) :=
  (upstreamRequestImpl request).headersValue

/-- The admitted native request body bytes of an assembled upstream request, unchanged from
admission. -/
def bodyBytes (request : UpstreamRequest) : ByteArray :=
  (upstreamRequestImpl request).bodyValue

/-- Assemble a fresh opaque upstream request from a plan, a provider-owned path, an optional query
and an allowlisted header list. Validates the path, query and headers, takes the origin from the
plan's deployment and attaches the plan's sealed admitted body bytes unchanged. -/
def assembleUpstream (plan : ExchangePlan) (path : String) (query : Option String)
    (headers : List (String × String)) : Except Error UpstreamRequest := do
  if !isValidPath path then
    throw { code := .invalidParameter, param := some "path" }
  if !isValidQuery query then
    throw { code := .invalidParameter, param := some "query" }
  match validateHeaders headers with
  | .error error => throw error
  | .ok () => pure ()
  let planImpl := exchangePlanImpl plan
  let requestImpl := validatedRequestImpl planImpl.requestValue
  pure (mkUpstreamRequest "POST" (Origin.render planImpl.deploymentValue.origin)
    path query headers requestImpl.bodyValue)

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
