import Http.Client.Config
import Http.Value
import LeanIn.Runtime.Basic
import LeanIn.Task.Basic
import Llm.DeepSeek
import Llm.OpenAI
import Llm.Deployment
import Llm.Request
import LlmClientLeanin.Error
import LlmClientLeanin.Config
import LlmClientLeanin.Wire
import LlmClientLeanin.Exchange

/-!
# `LlmClientLeanin.Client`

The owner-bound client value and its exchange entry points. A client holds only the caller's
executor and the trusted `ClientConfig`; no connection, credential or mutable exchange state is
shared between exchanges. `openExchange` admits the request through the core provider dispatch
and dispatches on the admitted provider and operation: DeepSeek Chat Completions and both OpenAI
Chat Completions and OpenAI Responses are supported, so an admitted OpenAI Responses request is
planned and sent rather than refused locally. Dispatch plans with the admitted request's
provider, looks up the provider-selected credential exactly once, builds a fresh
provider-prepared upstream request, converts it with `Wire` and starts one exchange with its own
fresh standalone and controls. `runFinite` reads a bounded finite response to its one terminal
observation, and `withExchange` brackets a streaming exchange with cancellation.
-/

namespace LlmClientLeanin

private structure ClientImpl (cap : Nat) where
  executor : LeanIn.Runtime.Executor cap
  config : ClientConfig

@[irreducible] def Client (cap : Nat) : Type := ClientImpl cap

private def mkClient {cap : Nat} (impl : ClientImpl cap) : Client cap := by
  unfold Client
  exact impl

private def clientImpl {cap : Nat} (client : Client cap) : ClientImpl cap := by
  unfold Client at client
  exact client

namespace Client

/-- Construct an owner-bound client value. Construction is pure: no socket, connection or
credential lookup occurs until an exchange opens. -/
def new {cap : Nat} (executor : LeanIn.Runtime.Executor cap) (config : ClientConfig) :
    Client cap :=
  mkClient { executor := executor, config := config }

private def openDeepSeek {cap : Nat} (impl : ClientImpl cap)
    (admitted : Llm.Request.ValidatedRequest) (options : ExchangeOptions) :
    LeanIn.Task.Async (Except ExchangeError ExchangeHandle) := do
  let config := impl.config
  match Llm.DeepSeek.plan config.deployments admitted with
  | .error error => pure (.error (.refused error))
  | .ok plan =>
      let credentialResult ← LeanIn.Task.Async.ofIO
        (config.credentialStore (Llm.DeepSeek.credentialRef plan))
      match credentialResult with
      | .error error => pure (.error (.credential error))
      | .ok credential =>
          match Llm.DeepSeek.buildUpstreamRequest plan credential with
          | .error error => pure (.error (.refused error))
          | .ok upstream =>
              let deploymentOrigin :=
                Llm.Deployment.Origin.render (Llm.DeepSeek.origin plan)
              match Wire.requestFromUpstream deploymentOrigin upstream with
              | .error error => pure (.error error)
              | .ok request =>
                  match Http.Client.Origin.ofUrl? request.url with
                  | none => pure (.error .protocolFailure)
                  | some origin =>
                      let summary := Llm.DeepSeek.summary plan
                      let deploymentId := Llm.DeepSeek.deploymentId plan
                      let usageRole := Llm.DeepSeek.usageRole plan
                      let mode := Llm.DeepSeek.mode plan
                      let handle ← Exchange.start impl.executor config summary
                        deploymentId usageRole mode origin request options
                      pure (.ok handle)

private def openOpenAI {cap : Nat} (impl : ClientImpl cap)
    (admitted : Llm.Request.ValidatedRequest) (options : ExchangeOptions) :
    LeanIn.Task.Async (Except ExchangeError ExchangeHandle) := do
  let config := impl.config
  match Llm.OpenAI.plan config.deployments admitted with
  | .error error => pure (.error (.refused error))
  | .ok plan =>
      let credentialResult ← LeanIn.Task.Async.ofIO
        (config.openAICredentialStore (Llm.OpenAI.credentialRef plan))
      match credentialResult with
      | .error error => pure (.error (.credential error))
      | .ok credential =>
          match Llm.OpenAI.buildUpstreamRequest plan credential with
          | .error error => pure (.error (.refused error))
          | .ok upstream =>
              let deploymentOrigin :=
                Llm.Deployment.Origin.render (Llm.OpenAI.origin plan)
              match Wire.requestFromUpstream deploymentOrigin upstream with
              | .error error => pure (.error error)
              | .ok request =>
                  match Http.Client.Origin.ofUrl? request.url with
                  | none => pure (.error .protocolFailure)
                  | some origin =>
                      let summary := Llm.OpenAI.summary plan
                      let deploymentId := Llm.OpenAI.deploymentId plan
                      let usageRole := Llm.OpenAI.usageRole plan
                      let mode := Llm.OpenAI.mode plan
                      let handle ← Exchange.start impl.executor config summary
                        deploymentId usageRole mode origin request options
                      pure (.ok handle)

/-- Open one exchange: the direct client supports DeepSeek Chat Completions and OpenAI Chat
Completions and Responses. Admit the request, dispatch on the admitted provider and operation,
plan, look up the provider-selected credential once at dispatch, build a fresh prepared upstream
request, convert it to `Http.Request` and start one exchange with fresh per-exchange controls.
An unknown provider is refused at admission before any credential lookup. -/
def openExchange {cap : Nat} (client : Client cap) (input : Llm.Request.RequestInput)
    (options : ExchangeOptions := {}) :
    LeanIn.Task.Async (Except ExchangeError ExchangeHandle) := do
  let impl := clientImpl client
  let config := impl.config
  match Llm.Request.admit config.requestLimits input with
  | .error error => pure (.error (.refused error))
  | .ok admitted =>
      let summary := Llm.Request.summary admitted
      let provider := summary.provider
      let operation := summary.operation
      if provider == Llm.Deployment.ProviderId.deepSeek then
        match operation with
        | .chatCompletions => openDeepSeek impl admitted options
        | _ =>
            pure (.error (.refused
              ({ code := Llm.Error.ErrorCode.unsupportedParameter,
                 param := some "operation" } : Llm.Error.Error)))
      else if provider == Llm.Deployment.ProviderId.openAI then
        match operation with
        | .chatCompletions => openOpenAI impl admitted options
        | .responses => openOpenAI impl admitted options
        | _ =>
            pure (.error (.refused
              ({ code := Llm.Error.ErrorCode.unsupportedParameter,
                 param := some "operation" } : Llm.Error.Error)))
      else
        pure (.error (.refused
          ({ code := Llm.Error.ErrorCode.unsupportedParameter, param := some "provider" } :
            Llm.Error.Error)))

private partial def drainFinite (handle : ExchangeHandle) (acc : ByteArray) :
    LeanIn.Task.Async (Except ExchangeError ByteArray) := do
  match ← ExchangeHandle.next handle with
  | .error error => pure (.error error)
  | .ok none => pure (.ok acc)
  | .ok (some bytes) => drainFinite handle (acc ++ bytes)

/-- Read a bounded finite response to its single terminal observation. -/
def runFinite {cap : Nat} (client : Client cap) (input : Llm.Request.RequestInput)
    (options : ExchangeOptions := {}) :
    LeanIn.Task.Async (Except ExchangeError FiniteResult) := do
  match ← openExchange client input options with
  | .error error => pure (.error error)
  | .ok handle =>
      match ← ExchangeHandle.head handle with
      | .error error => pure (.error error)
      | .ok head =>
          match ← drainFinite handle ByteArray.empty with
          | .error error => pure (.error error)
          | .ok body =>
              let observation ← ExchangeHandle.result handle
              pure (.ok { head := head, body := body, observation := observation })

/-- Scoped streaming bracket: run `use`, then cancel the exchange if it is still live and
release its upstream stream once, returning the callback's result. -/
def withExchange {cap : Nat} {α : Type} (client : Client cap)
    (input : Llm.Request.RequestInput) (options : ExchangeOptions := {})
    (use : ExchangeHandle → LeanIn.Task.Async (Except ExchangeError α)) :
    LeanIn.Task.Async (Except ExchangeError α) := do
  match ← openExchange client input options with
  | .error error => pure (.error error)
  | .ok handle =>
      LeanIn.Task.Async.«finally» (use handle) (ExchangeHandle.cancel handle)

end Client

end LlmClientLeanin
