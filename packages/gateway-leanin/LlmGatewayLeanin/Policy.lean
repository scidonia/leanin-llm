import Http.H1
import Http.Value
import Llm.DeepSeek
import Llm.DeepSeek.Plan
import Llm.Request
import LlmGatewayLeanin.Config
import LlmGatewayLeanin.Error
import LlmGatewayLeanin.Headers

/-!
# `LlmGatewayLeanin.Policy`

Pure gateway decisions over the parsed request head and the buffered native body: route identity,
ingress header policy, static bearer authentication, core admission and explicit deployment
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

/-- Check the route boundary in order: HTTP/1.1, `POST`, exact target, ingress headers and
Content-Type, then the static bearer. This runs before any body pull. -/
def checkHead (config : GatewayConfig) (head : Http.H1.RequestHead) :
    Except GatewayError Unit := do
  if head.version != Http.Version.http11 then
    throw (.invalidRequest (some "version"))
  if head.method != .post then
    throw .methodNotAllowed
  if head.target != chatCompletionsPath then
    throw .routeNotFound
  Headers.validateIngressHeaders head.headers
  verifyBearer config.bearer head.headers

/-- Admit the buffered native body through the pure core and plan one explicit deployment. The
core checks strict bounded JSON, duplicate keys, routing overrides, privileged modes and the
deployment selector; the gateway refuses streaming mode on this finite route and requires the
planned requested and upstream models to be equal. -/
def admitAndPlan (config : GatewayConfig) (body : ByteArray) :
    Except GatewayError Llm.DeepSeek.ExchangePlan := do
  if body.size == 0 then
    throw (.core { code := .emptyBody })
  if config.requestLimits.exceedsBodyBytes body.size then
    throw (.core { code := .requestTooLarge })
  let input : Llm.Request.RequestInput := {
    provider := Llm.Deployment.ProviderId.deepSeek
    operation := .chatCompletions
    body := body
    nativeHeaders := []
  }
  let validated ← match Llm.DeepSeek.admit config.requestLimits input with
    | .ok validated => pure validated
    | .error error => throw (.core error)
  let plan ← match Llm.DeepSeek.plan config.deployments validated with
    | .ok plan => pure plan
    | .error error => throw (.core error)
  if Llm.DeepSeek.requestedModel plan != Llm.DeepSeek.upstreamModel plan then
    throw (.core { code := .modelRewriteUnsupported })
  match Llm.DeepSeek.mode plan with
  | .finite => pure plan
  | .stream => throw (.core { code := .unsupportedMode, param := some "stream" })

end Policy

end LlmGatewayLeanin
