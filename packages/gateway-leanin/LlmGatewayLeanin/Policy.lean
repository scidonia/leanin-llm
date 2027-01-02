import Http.H1
import Http.Value
import Llm.DeepSeek
import Llm.DeepSeek.Plan
import Llm.OpenAI
import Llm.Request
import LlmGatewayLeanin.Config
import LlmGatewayLeanin.Error
import LlmGatewayLeanin.Headers

/-!
# `LlmGatewayLeanin.Policy`

Pure gateway decisions over the parsed request head and the buffered native body: route identity
and provider and operation selection, ingress header policy, static bearer authentication,
operation-aware admission through provider-dispatched core admission and explicit deployment
planning. No function here reads a body byte, resolves a provider credential or performs an
exchange; every refusal is a closed gateway error with no payload, URL, header value or secret.
-/

namespace LlmGatewayLeanin

namespace Policy

private def headerText (header : Http.Header) : String :=
  header.textValue?.getD header.value

private def authorizationHeaders (headers : Array Http.Header) : List String :=
  (headers.toList.filter fun header => header.nameEq "Authorization").map headerText

/-- Verify that exactly one `Authorization: Bearer <secret>` header matches the configured static
bearer. Missing, duplicate, malformed and wrong credentials all refuse with `unauthorized`. -/
def verifyBearer (bearer : StaticBearer) (headers : Array Http.Header) :
    Except GatewayError Unit :=
  match authorizationHeaders headers with
  | [value] =>
      if bearer.verifyHeaderValue value then pure ()
      else throw .unauthorized
  | _ => throw .unauthorized

/-- Check the route boundary in order: HTTP/1.1, `POST`, exact target of the DeepSeek Chat
Completions, OpenAI Chat Completions or OpenAI Responses ingress route, ingress headers and
Content-Type, then the static bearer. This runs before any body pull and returns the provider and
operation selected by the exact ingress target. -/
def checkHead (config : GatewayConfig) (head : Http.H1.RequestHead) :
    Except GatewayError (Llm.Deployment.ProviderId × Llm.Deployment.Operation) := do
  if head.version != Http.Version.http11 then
    throw (.invalidRequest (some "version"))
  if head.method != .post then
    throw .methodNotAllowed
  let route ←
    if head.target == chatCompletionsPath then
      pure (Llm.Deployment.ProviderId.deepSeek, Llm.Deployment.Operation.chatCompletions)
    else if head.target == openAIChatCompletionsPath then
      pure (Llm.Deployment.ProviderId.openAI, Llm.Deployment.Operation.chatCompletions)
    else if head.target == openAIResponsesPath then
      pure (Llm.Deployment.ProviderId.openAI, Llm.Deployment.Operation.responses)
    else
      throw .routeNotFound
  Headers.validateIngressHeaders head.headers
  verifyBearer config.bearer head.headers
  pure route

/-- Admit the buffered native body through the pure core for the selected provider and operation
and plan one explicit deployment. The core checks strict bounded JSON, duplicate keys, routing
overrides, privileged modes and the deployment selector; the gateway plans DeepSeek and OpenAI
operations through their provider planning entry, requires the planned requested and upstream
models to be equal and admits both finite and streaming plans. -/
def admitAndPlan (config : GatewayConfig)
    (provider : Llm.Deployment.ProviderId)
    (operation : Llm.Deployment.Operation) (body : ByteArray) :
    Except GatewayError Llm.Request.ExchangePlan := do
  if body.size == 0 then
    throw (.core { code := .emptyBody })
  if config.requestLimits.exceedsBodyBytes body.size then
    throw (.core { code := .requestTooLarge })
  let input : Llm.Request.RequestInput := {
    provider := provider
    operation := operation
    body := body
    nativeHeaders := []
  }
  let validated ← match Llm.Request.admit config.requestLimits input with
    | .ok validated => pure validated
    | .error error => throw (.core error)
  let summary := Llm.Request.summary validated
  if summary.provider != provider then
    throw (.core { code := .unsupportedParameter, param := some "provider" })
  let plan ← match summary.provider.value with
    | "deepseek" =>
        match Llm.DeepSeek.plan config.deployments validated with
        | .ok plan => pure plan
        | .error error => throw (.core error)
    | "openai" =>
        match Llm.OpenAI.plan config.deployments validated with
        | .ok plan => pure plan
        | .error error => throw (.core error)
    | _ => throw (.core { code := .unsupportedParameter, param := some "provider" })
  if Llm.Request.planRequestedModel plan != Llm.Request.planUpstreamModel plan then
    throw (.core { code := .modelRewriteUnsupported })
  pure plan

end Policy

end LlmGatewayLeanin
