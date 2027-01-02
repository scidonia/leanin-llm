import Llm.Error
import Llm.Limits
import Llm.Json
import Llm.Deployment
import Llm.DeepSeek.Inspect
import Llm.OpenAI.Inspect
import Llm.OpenAI.Responses.Inspect
import Llm.Anthropic.Inspect

/-!
# `Llm.Request`

Provider-dispatched request admission and the opaque validated request. A caller supplies only a
provider, an operation, native body bytes and optional native headers; there is no field for a
host, URL, origin, path, query, authority or caller credential, so a caller target cannot be
expressed. Admission accepts DeepSeek and OpenAI Chat Completions requests, OpenAI Responses
requests and Anthropic Messages requests, preserves the input bytes unchanged and exposes only a
payload-free summary.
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

/-- The optional beta version of the deployment selected for a plan. -/
def planBetaVersion (plan : ExchangePlan) : Option String :=
  (exchangePlanImpl plan).deploymentValue.betaVersion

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

/-- An opaque provider-prepared upstream request carrying the sealed admitted body bytes and the
fixed provider-policy header list. Built only by `Request.buildPreparedUpstream`; the body bytes
are readable only through the read-only `bodyBytes` accessor of this outbound request. -/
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

/-- The HTTP method of a provider-prepared upstream request, always `"POST"`. -/
def method (request : UpstreamRequest) : String :=
  (upstreamRequestImpl request).methodValue

/-- The canonical origin the upstream request is addressed to. -/
def origin (request : UpstreamRequest) : String :=
  (upstreamRequestImpl request).originValue

/-- The provider-owned request path of a provider-prepared upstream request. -/
def path (request : UpstreamRequest) : String :=
  (upstreamRequestImpl request).pathValue

/-- The optional query of a provider-prepared upstream request. -/
def query (request : UpstreamRequest) : Option String :=
  (upstreamRequestImpl request).queryValue

/-- The allowlisted header list of a provider-prepared upstream request, in its emitted order. -/
def headers (request : UpstreamRequest) : List (String × String) :=
  (upstreamRequestImpl request).headersValue

/-- The admitted native request body bytes of a provider-prepared upstream request, unchanged from
admission. -/
def bodyBytes (request : UpstreamRequest) : ByteArray :=
  (upstreamRequestImpl request).bodyValue

private def originAuthority (origin : Origin) : String :=
  let rendered := Origin.render origin
  String.ofList (rendered.toList.drop "https://".length)

private def isVisibleCredentialChar (c : Char) : Bool :=
  let n := c.toNat
  33 ≤ n && n ≤ 126

private def isAuthorizationHeaderValue (value : String) : Bool :=
  match value.toList with
  | 'B' :: 'e' :: 'a' :: 'r' :: 'e' :: 'r' :: ' ' :: secret =>
      !secret.isEmpty && secret.all isVisibleCredentialChar
  | _ => false

/-- Build a fresh opaque provider-prepared upstream request for a planned exchange. The request
uses method `POST`, the plan's canonical origin, the provider-owned path by provider and
operation (`/chat/completions` for DeepSeek Chat Completions, `/v1/chat/completions` for OpenAI
Chat Completions, `/v1/responses` for OpenAI Responses, `/v1/messages` for Anthropic Messages)
and no query, with an ordered allowlist naming only provider-policy headers and carrying the
plan's sealed admitted body bytes unchanged.

For DeepSeek and OpenAI, `credentialHeaderValue` must be exactly `"Bearer " ++ secret` for a
nonempty visible-ASCII `33..126` secret and must also satisfy the header value bound; the
allowlist is `Host`, `Authorization`, `Content-Type: application/json`, `Content-Length` and the
mode-appropriate `Accept`. For Anthropic, `credentialHeaderValue` is the raw API key value for a
nonempty visible-ASCII `33..126` value and must also satisfy the header value bound; the
allowlist is `Host`, `x-api-key`, `anthropic-version`, `anthropic-beta` when the deployment
configures a beta version, `Content-Type: application/json`, `Content-Length` and the
mode-appropriate `Accept`, and no `Authorization` header is emitted. Refusals name no value. A
supported provider with any other operation is refused with `.unsupportedParameter
(some "operation")`; a plan for any other provider is refused with `.unsupportedParameter
(some "provider")`. -/
def buildPreparedUpstream (plan : ExchangePlan) (credentialHeaderValue : String) :
    Except Error UpstreamRequest := do
  let planSummaryValue := planSummary plan
  let accept :=
    match planMode plan with
    | .stream => "text/event-stream"
    | .finite => "application/json"
  if planSummaryValue.provider.value == "anthropic" then
    if credentialHeaderValue.isEmpty
        || !credentialHeaderValue.toList.all isVisibleCredentialChar then
      throw { code := .invalidCredential, param := none }
    if !isValidHeaderValue credentialHeaderValue then
      throw { code := .invalidHeaderValue, param := some "x-api-key" }
    match planSummaryValue.operation with
    | .messages => pure ()
    | _ => throw { code := .unsupportedParameter, param := some "operation" }
    let version ←
      match planApiVersion plan with
      | some version => pure version
      | none => throw { code := .invalidApiVersion, param := some "apiVersion" }
    let betaHeaders : List (String × String) :=
      match planBetaVersion plan with
      | some beta => [("anthropic-beta", beta)]
      | none => []
    let headers : List (String × String) := [
      ("Host", originAuthority (planOrigin plan)),
      ("x-api-key", credentialHeaderValue),
      ("anthropic-version", version)
    ] ++ betaHeaders ++ [
      ("Content-Type", "application/json"),
      ("Content-Length", toString (planBodyBytesCount plan)),
      ("Accept", accept)
    ]
    let planImpl := exchangePlanImpl plan
    let requestImpl := validatedRequestImpl planImpl.requestValue
    pure (mkUpstreamRequest "POST" (Origin.render planImpl.deploymentValue.origin)
      "/v1/messages" none headers requestImpl.bodyValue)
  else
    if !isAuthorizationHeaderValue credentialHeaderValue then
      throw { code := .invalidCredential, param := none }
    if !isValidHeaderValue credentialHeaderValue then
      throw { code := .invalidHeaderValue, param := some "Authorization" }
    let path ←
      match planSummaryValue.provider.value, planSummaryValue.operation with
      | "deepseek", .chatCompletions => pure "/chat/completions"
      | "openai", .chatCompletions => pure "/v1/chat/completions"
      | "openai", .responses => pure "/v1/responses"
      | "deepseek", _ => throw { code := .unsupportedParameter, param := some "operation" }
      | "openai", _ => throw { code := .unsupportedParameter, param := some "operation" }
      | _, _ => throw { code := .unsupportedParameter, param := some "provider" }
    let headers : List (String × String) := [
      ("Host", originAuthority (planOrigin plan)),
      ("Authorization", credentialHeaderValue),
      ("Content-Type", "application/json"),
      ("Content-Length", toString (planBodyBytesCount plan)),
      ("Accept", accept)
    ]
    let planImpl := exchangePlanImpl plan
    let requestImpl := validatedRequestImpl planImpl.requestValue
    pure (mkUpstreamRequest "POST" (Origin.render planImpl.deploymentValue.origin)
      path none headers requestImpl.bodyValue)

private structure GenericUpstreamRequestImpl where
  methodValue : String
  originValue : String
  pathValue : String
  queryValue : Option String
  headersValue : List (String × String)
  bodyValue : ByteArray

/-- An opaque generic upstream request carrying caller-supplied path, query and headers. Built
only by `Request.assembleUpstream`; it is distinct from the provider-prepared `UpstreamRequest`. -/
@[irreducible] def GenericUpstreamRequest : Type := GenericUpstreamRequestImpl

private def mkGenericUpstreamRequest (methodValue : String) (originValue : String)
    (pathValue : String) (queryValue : Option String) (headersValue : List (String × String))
    (bodyValue : ByteArray) : GenericUpstreamRequest := by
  unfold GenericUpstreamRequest
  exact {
    methodValue := methodValue
    originValue := originValue
    pathValue := pathValue
    queryValue := queryValue
    headersValue := headersValue
    bodyValue := bodyValue
  }

private def genericUpstreamRequestImpl (request : GenericUpstreamRequest) :
    GenericUpstreamRequestImpl := by
  unfold GenericUpstreamRequest at request
  exact request

namespace Generic

/-- The HTTP method of a generic upstream request, always `"POST"`. -/
def method (request : GenericUpstreamRequest) : String :=
  (genericUpstreamRequestImpl request).methodValue

/-- The canonical origin the generic upstream request is addressed to. -/
def origin (request : GenericUpstreamRequest) : String :=
  (genericUpstreamRequestImpl request).originValue

/-- The caller-supplied request path of a generic upstream request. -/
def path (request : GenericUpstreamRequest) : String :=
  (genericUpstreamRequestImpl request).pathValue

/-- The optional caller-supplied query of a generic upstream request. -/
def query (request : GenericUpstreamRequest) : Option String :=
  (genericUpstreamRequestImpl request).queryValue

/-- The validated header list of a generic upstream request, in its supplied order. -/
def headers (request : GenericUpstreamRequest) : List (String × String) :=
  (genericUpstreamRequestImpl request).headersValue

/-- The admitted native request body bytes of a generic upstream request, unchanged from
admission. -/
def bodyBytes (request : GenericUpstreamRequest) : ByteArray :=
  (genericUpstreamRequestImpl request).bodyValue

end Generic

/-- Assemble a fresh opaque generic upstream request from a plan, a path, an optional query and a
header list. Validates the path, query and headers, takes the origin from the plan's deployment
and attaches the plan's sealed admitted body bytes unchanged. The result is a generic request,
not a provider-prepared `UpstreamRequest`. -/
def assembleUpstream (plan : ExchangePlan) (path : String) (query : Option String)
    (headers : List (String × String)) : Except Error GenericUpstreamRequest := do
  if !isValidPath path then
    throw { code := .invalidParameter, param := some "path" }
  if !isValidQuery query then
    throw { code := .invalidParameter, param := some "query" }
  match validateHeaders headers with
  | .error error => throw error
  | .ok () => pure ()
  let planImpl := exchangePlanImpl plan
  let requestImpl := validatedRequestImpl planImpl.requestValue
  pure (mkGenericUpstreamRequest "POST" (Origin.render planImpl.deploymentValue.origin)
    path query headers requestImpl.bodyValue)

/-- Plan a provider exchange: require the DeepSeek, OpenAI or Anthropic provider and the operation
pair `(deepseek, chatCompletions)`, `(openai, chatCompletions)`, `(openai, responses)` or
`(anthropic, messages)`, look up the deployment by `(provider, operation, requestedModel)`, refuse
a missing deployment or a rewritten upstream model, and resolve an absent `upstreamModel` to
`requestedModel`. An Anthropic deployment must carry an `apiVersion`, else planning is refused
with `.invalidApiVersion (some "apiVersion")`. No credential is touched by planning and no body
bytes leave the module. -/
def plan (registry : DeploymentRegistry) (request : ValidatedRequest) :
    Except Error ExchangePlan := do
  let requestSummary := summary request
  if requestSummary.provider != ProviderId.deepSeek
      && requestSummary.provider != ProviderId.openAI
      && requestSummary.provider != ProviderId.anthropic then
    throw { code := .unsupportedParameter, param := some "provider" }
  match requestSummary.provider.value, requestSummary.operation with
  | "deepseek", .chatCompletions => pure ()
  | "openai", .chatCompletions => pure ()
  | "openai", .responses => pure ()
  | "anthropic", .messages => pure ()
  | _, _ => throw { code := .unsupportedParameter, param := some "operation" }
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
      if requestSummary.provider == ProviderId.anthropic then
        match deployment.apiVersion with
        | some _ => pure ()
        | none => throw { code := .invalidApiVersion, param := some "apiVersion" }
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

private def admitAnthropic (limits : RequestLimits) (input : RequestInput) :
    Except Error ValidatedRequest := do
  match input.operation with
  | .messages => pure ()
  | _ => throw { code := .unsupportedParameter, param := some "operation" }
  match input.nativeHeaders with
  | [] => pure ()
  | _ :: _ => throw { code := .unsupportedHeader }
  if limits.exceedsBodyBytes input.body.size then
    throw { code := .requestTooLarge }
  let inspected ← Llm.Anthropic.Inspect.inspectBody limits input.body
  let summaryValue : RequestSummary := {
    provider := input.provider
    operation := input.operation
    requestedModel := inspected.model
    mode := inspected.mode
    bodyBytesCount := input.body.size
    nativeHeaderCount := input.nativeHeaders.length
  }
  pure (mkValidatedRequest summaryValue input.body)

private def admitOpenAI (limits : RequestLimits) (input : RequestInput) :
    Except Error ValidatedRequest := do
  match input.operation with
  | .chatCompletions => pure ()
  | .responses => pure ()
  | _ => throw { code := .unsupportedParameter, param := some "operation" }
  match input.nativeHeaders with
  | [] => pure ()
  | _ :: _ => throw { code := .unsupportedHeader }
  if limits.exceedsBodyBytes input.body.size then
    throw { code := .requestTooLarge }
  let inspected ←
    match input.operation with
    | .chatCompletions =>
        let chat ← Llm.OpenAI.Inspect.inspectBody limits input.body
        pure (chat.model, chat.mode)
    | .responses =>
        let responses ← Llm.OpenAI.Responses.Inspect.inspectBody limits input.body
        pure (responses.model, responses.mode)
    | _ => throw { code := .unsupportedParameter, param := some "operation" }
  let summaryValue : RequestSummary := {
    provider := input.provider
    operation := input.operation
    requestedModel := inspected.1
    mode := inspected.2
    bodyBytesCount := input.body.size
    nativeHeaderCount := input.nativeHeaders.length
  }
  pure (mkValidatedRequest summaryValue input.body)

/-- Admit a native request under the request limits, dispatching by provider and operation.
DeepSeek accepts `.chatCompletions`; OpenAI accepts `.chatCompletions` and `.responses`;
Anthropic accepts `.messages`. Unknown providers, unsupported operations, caller native headers
and over-limit bodies are refused before any JSON is parsed. -/
def admit (limits : RequestLimits) (input : RequestInput) : Except Error ValidatedRequest :=
  match input.provider.value with
  | "deepseek" => admitDeepSeek limits input
  | "openai" => admitOpenAI limits input
  | "anthropic" => admitAnthropic limits input
  | _ => .error { code := .unsupportedParameter, param := some "provider" }

end Llm.Request
