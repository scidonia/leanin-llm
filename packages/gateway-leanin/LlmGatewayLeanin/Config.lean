import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import Llm.Deployment
import Llm.DeepSeek.Plan
import Llm.OpenAI.Plan
import Llm.Limits
import LlmClientLeanin.Config
import LlmGatewayLeanin.Error
import LlmGatewayLeanin.Delivery

/-!
# `LlmGatewayLeanin.Config`

The immutable gateway configuration: the static ingress bearer verifier, the validated deployment
registry, the request and exchange bounds, and the provider-selected credential lookups. The
route constants name the three exact ingress paths: DeepSeek Chat Completions, OpenAI Chat
Completions and OpenAI Responses; each provider resolves its credential only from its own store
(`credentialStore` for DeepSeek, defaulted `openAICredentialStore` shared by OpenAI Chat and
OpenAI Responses), and a refusing or throwing store maps to a closed refusal.
Duplicate deployment keys are refused at construction by the core registry, before any route is
started. The bearer secret is held in an opaque value and never projected into a `Repr`, error or
response.
-/

namespace LlmGatewayLeanin

/-- The exact ingress path of the DeepSeek Chat Completions route. -/
def chatCompletionsPath : String := "/deepseek/v1/chat/completions"

/-- The exact ingress path of the OpenAI Chat Completions route. -/
def openAIChatCompletionsPath : String := "/openai/v1/chat/completions"

/-- The exact ingress path of the OpenAI Responses route. -/
def openAIResponsesPath : String := "/openai/v1/responses"

private structure StaticBearerImpl where
  secretBytes : ByteArray

/-- The opaque static bearer secret. It cannot be constructed, projected or printed outside this
module; `verifyHeaderValue` is the only equality check. -/
@[irreducible] def StaticBearer : Type := StaticBearerImpl

private def mkStaticBearer (bytes : ByteArray) : StaticBearer := by
  unfold StaticBearer
  exact { secretBytes := bytes }

private def staticBearerImpl (bearer : StaticBearer) : StaticBearerImpl := by
  unfold StaticBearer at bearer
  exact bearer

private def isVisibleAsciiChar (c : Char) : Bool :=
  let n := c.toNat
  33 ≤ n && n ≤ 126

namespace StaticBearer

/-- Validate a static bearer secret: non-empty, bounded, visible ASCII only. -/
def ofString (secret : String) : Except GatewayError StaticBearer :=
  if secret.isEmpty || secret.length > 4096 || !secret.toList.all isVisibleAsciiChar then
    .error (.invalidRequest (some "bearer"))
  else
    .ok (mkStaticBearer secret.toUTF8)

private def constantTimeEqBytes (a b : ByteArray) : Bool := Id.run do
  let maxLen := max a.size b.size
  let mut difference : Nat := if a.size == b.size then 0 else 1
  for i in [0:maxLen] do
    let x := if i < a.size then (a.get! i).toNat else 0
    let y := if i < b.size then (b.get! i).toNat else 0
    difference := difference ||| (x ^^^ y)
  return difference == 0

/-- Constant-time verification of a complete `Authorization` header value against this static
bearer secret. The expected value is exactly `Bearer <secret>`; any absent, malformed, duplicate
or wrong header is refused by the caller before this check and this check itself accepts only the
exact value. -/
def verifyHeaderValue (bearer : StaticBearer) (headerValue : String) : Bool :=
  let expected := "Bearer ".toUTF8 ++ (staticBearerImpl bearer).secretBytes
  constantTimeEqBytes headerValue.toUTF8 expected

end StaticBearer

/-- The immutable gateway configuration. Every field is a pure value except the provider-selected
credential lookup functions, which run only at exchange dispatch. -/
structure GatewayConfig where
  /-- The validated deployment registry; built once and immutable for the server's lifetime. -/
  deployments : Llm.Deployment.DeploymentRegistry
  /-- The static ingress bearer verifier. -/
  bearer : StaticBearer
  /-- Request admission bounds; `maxBodyBytes` also bounds the ingress body accumulation. -/
  requestLimits : Llm.Limits.RequestLimits := {}
  /-- Transport bound on the finite upstream response body. -/
  maxResponseBytes : Nat := 1048576
  /-- Bounded in-flight exchange permits. -/
  maxInFlight : Nat := 4
  /-- Absolute exchange budget including connect, TLS, head and body, in milliseconds. -/
  exchangeDeadlineMs : Nat := 30000
  /-- Per-read deadline for connection reads, in milliseconds. -/
  readDeadlineMs : Nat := 30000
  /-- The DeepSeek provider credential lookup, consulted only at dispatch after authentication,
  admission, deployment selection and permit reservation. -/
  credentialStore : Llm.Deployment.CredentialRef →
    IO (Except LlmClientLeanin.CredentialError Llm.DeepSeek.Credential)
  /-- The caller's runtime hooks. -/
  hooks : LeanIn.Runtime.Hooks
  /-- The caller's clock used for exchange deadlines. -/
  clock : LeanIn.Runtime.Clock
  /-- Optional additional PEM CA file for loopback TLS verification. -/
  caFile : Option String := none
  /-- Optional TLS server-name override. -/
  serverName : Option String := none
  /-- Total connect budget in milliseconds. -/
  connectTimeoutMs : Nat := 10000
  /-- Upper bound on the finite upstream client drain deadline in milliseconds. The runner
  bounds the client's effective drain deadline strictly below `shutdownDeadlineMs` (at most a
  quarter of the shutdown budget) so cancellation cleanup settles inside the bounded shutdown
  window; a value of `0` remains immediate force-close. -/
  drainDeadlineMs : Nat := 5000
  /-- Stream observation bounds, independent of this configuration's transport `maxResponseBytes`
  body bound. `maxPendingEventBytes` is a hard exchange limit in stream mode, checked before
  buffering and staying active after optional observation stops: a breach writes only the
  accepted framed prefix and fails without a clean downstream terminator. `maxResponseBytes` is
  observation-only and defaults to unbounded (`none`): exceeding it stops optional event dispatch
  and JSON/usage observation while lightweight framing and the hard pending-event limit
  continue, and observation truncation is exposed separately on the terminal record's
  observation. Clean downstream terminal framing requires verified provider completion. -/
  streamLimits : Llm.Limits.StreamLimits := {}
  /-- Independent pending-handoff expiry in milliseconds, measured from deposit on the clock. -/
  handoffDeadlineMs : Nat := 5000
  /-- Maximum reserved plus pending handoff entries. -/
  maxPendingHandoffs : Nat := 4
  /-- Bounded wall-clock shutdown drain budget in milliseconds. -/
  shutdownDeadlineMs : Nat := 5000
  /-- The payload-free terminal exchange observer, called once with the terminal record of each
  observed exchange: each streaming exchange that yields an observation, including streaming
  pre-commit failures, and each dispatched finite attempt whether it succeeds, returns a
  provider/upstream error or settles at its deadline. A dispatched finite record carries delivery
  `.responseUnconfirmed` because the server cannot confirm downstream delivery. Capacity refusal,
  spawn failure and admission, credential or other pre-dispatch refusal emit no record and make
  no provider call. -/
  onExchange : Delivery.ExchangeObserver := fun _ => pure ()
  /-- The OpenAI credential lookup shared by OpenAI Chat and OpenAI Responses, consulted only at
  dispatch after authentication, admission, deployment selection and permit reservation. Defaults
  to closed refusal. -/
  openAICredentialStore : Llm.Deployment.CredentialRef →
    IO (Except LlmClientLeanin.CredentialError Llm.OpenAI.Credential) := fun _ => pure (.error .refused)

namespace GatewayConfig

/-- Build a gateway configuration from trusted deployment entries, refusing duplicate
`(provider, operation, requestedModel)` keys and invalid configuration before any route starts.
The returned error's core kind names `duplicateDeployment` when the registry rejects a duplicate. -/
def create (deployments : List Llm.Deployment.Deployment) (bearer : StaticBearer)
    (credentialStore : Llm.Deployment.CredentialRef →
      IO (Except LlmClientLeanin.CredentialError Llm.DeepSeek.Credential))
    (hooks : LeanIn.Runtime.Hooks) (clock : LeanIn.Runtime.Clock)
    (requestLimits : Llm.Limits.RequestLimits := {})
    (maxResponseBytes : Nat := 1048576)
    (maxInFlight : Nat := 4)
    (exchangeDeadlineMs : Nat := 30000)
    (readDeadlineMs : Nat := 30000)
    (caFile : Option String := none)
    (serverName : Option String := none)
    (connectTimeoutMs : Nat := 10000)
    (drainDeadlineMs : Nat := 5000)
    (streamLimits : Llm.Limits.StreamLimits := {})
    (handoffDeadlineMs : Nat := 5000)
    (maxPendingHandoffs : Nat := 4)
    (onExchange : Delivery.ExchangeObserver := fun _ => pure ())
    (shutdownDeadlineMs : Nat := 5000)
    (openAICredentialStore : Llm.Deployment.CredentialRef →
      IO (Except LlmClientLeanin.CredentialError Llm.OpenAI.Credential) :=
        fun _ => pure (.error .refused)) :
    Except GatewayError GatewayConfig := do
  let registry ← match Llm.Deployment.DeploymentRegistry.ofList deployments with
    | .ok registry => pure registry
    | .error error => throw (.core error)
  if maxInFlight == 0 then
    throw (.invalidRequest (some "maxInFlight"))
  if maxResponseBytes == 0 then
    throw (.invalidRequest (some "maxResponseBytes"))
  if exchangeDeadlineMs == 0 then
    throw (.invalidRequest (some "exchangeDeadlineMs"))
  if readDeadlineMs == 0 then
    throw (.invalidRequest (some "readDeadlineMs"))
  if handoffDeadlineMs == 0 then
    throw (.invalidRequest (some "handoffDeadlineMs"))
  if maxPendingHandoffs == 0 then
    throw (.invalidRequest (some "maxPendingHandoffs"))
  if shutdownDeadlineMs == 0 then
    throw (.invalidRequest (some "shutdownDeadlineMs"))
  pure {
    deployments := registry
    bearer := bearer
    requestLimits := requestLimits
    maxResponseBytes := maxResponseBytes
    maxInFlight := maxInFlight
    exchangeDeadlineMs := exchangeDeadlineMs
    readDeadlineMs := readDeadlineMs
    credentialStore := credentialStore
    hooks := hooks
    clock := clock
    caFile := caFile
    serverName := serverName
    connectTimeoutMs := connectTimeoutMs
    drainDeadlineMs := drainDeadlineMs
    streamLimits := streamLimits
    handoffDeadlineMs := handoffDeadlineMs
    maxPendingHandoffs := maxPendingHandoffs
    shutdownDeadlineMs := shutdownDeadlineMs
    onExchange := onExchange
    openAICredentialStore := openAICredentialStore
  }

end GatewayConfig

end LlmGatewayLeanin
