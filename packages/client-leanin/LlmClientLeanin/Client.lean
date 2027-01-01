import Http.Client.Config
import Http.Value
import LeanIn.Runtime.Basic
import LeanIn.Task.Basic
import Llm.DeepSeek
import Llm.Deployment
import Llm.Instrumentation
import Llm.Request
import LlmClientLeanin.Error
import LlmClientLeanin.Config
import LlmClientLeanin.Wire
import LlmClientLeanin.Exchange

/-!
# `LlmClientLeanin.Client`

The owner-bound client value and its exchange entry points. A client holds only the caller's
executor and the trusted `ClientConfig`; no connection, credential or mutable exchange state is
shared between exchanges. `openExchange` admits, plans, looks up the credential exactly once at
dispatch, builds a fresh upstream request, converts it with `Wire` and starts one exchange with
its own fresh standalone and controls. Unless the options carry a caller-owned parent ingress
handle, `openExchange` starts a client ingress boundary at entry and ends it as refused on any
pre-dispatch error, or hands it to the exchange for its terminal end. `runFinite` reads a bounded
finite response to its one terminal observation, and `withExchange` brackets a streaming exchange
with cancellation.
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

/-- End an owned direct-client ingress boundary as refused on a pre-dispatch error return. When
the caller supplied the parent ingress handle, the client owns no ingress boundary and ends
nothing. -/
private def endRefusedIngress (config : ClientConfig)
    (ingressHandle : Llm.Instrumentation.IngressHandle) (ownsIngress : Bool) :
    LeanIn.Task.Async Unit := do
  if ownsIngress then
    LeanIn.Task.Async.ofIO
      (Llm.Instrumentation.Hooks.runIngressEnd config.lifecycleHooks ingressHandle
        { outcome := .refused, mode := none })
  else
    pure ()

/-- Open one exchange: start or adopt the ingress boundary, admit, plan, look up the credential
once at dispatch, build a fresh upstream request, convert it to `Http.Request` and start one
exchange with fresh per-exchange controls. -/
def openExchange {cap : Nat} (client : Client cap) (input : Llm.Request.RequestInput)
    (options : ExchangeOptions := {}) :
    LeanIn.Task.Async (Except ExchangeError ExchangeHandle) := do
  let impl := clientImpl client
  let config := impl.config
  let (ingressHandle, ownsIngress) ←
    match options.parentIngress with
    | some parent => pure (parent, false)
    | none => do
        let started ← LeanIn.Task.Async.ofIO
          (Llm.Instrumentation.Hooks.runIngressStart config.lifecycleHooks
            { surface := .client })
        pure (started, true)
  match Llm.DeepSeek.admit config.requestLimits input with
  | .error error => do
      endRefusedIngress config ingressHandle ownsIngress
      pure (.error (.refused error))
  | .ok admitted =>
      match Llm.DeepSeek.plan config.deployments admitted with
      | .error error => do
          endRefusedIngress config ingressHandle ownsIngress
          pure (.error (.refused error))
      | .ok plan =>
          let credentialResult ← LeanIn.Task.Async.ofIO
            (config.credentialStore (Llm.DeepSeek.credentialRef plan))
          match credentialResult with
          | .error error => do
              endRefusedIngress config ingressHandle ownsIngress
              pure (.error (.credential error))
          | .ok credential =>
              match Llm.DeepSeek.buildUpstreamRequest plan credential with
              | .error error => do
                  endRefusedIngress config ingressHandle ownsIngress
                  pure (.error (.refused error))
              | .ok upstream =>
                  let deploymentOrigin :=
                    Llm.Deployment.Origin.render (Llm.DeepSeek.origin plan)
                  match Wire.requestFromUpstream deploymentOrigin upstream with
                  | .error error => do
                      endRefusedIngress config ingressHandle ownsIngress
                      pure (.error error)
                  | .ok request =>
                      match Http.Client.Origin.ofUrl? request.url with
                      | none => do
                          endRefusedIngress config ingressHandle ownsIngress
                          pure (.error .protocolFailure)
                      | some origin =>
                          let summary := Llm.DeepSeek.summary plan
                          let deploymentId := Llm.DeepSeek.deploymentId plan
                          let usageRole := Llm.DeepSeek.usageRole plan
                          let mode := Llm.DeepSeek.mode plan
                          let handle ← Exchange.start impl.executor config summary
                            deploymentId usageRole mode origin request options
                            ingressHandle ownsIngress
                          pure (.ok handle)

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
