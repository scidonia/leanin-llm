import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Sync
import Std.Sync.Mutex
import LlmClientLeanin
import Llm.DeepSeek
import LlmGatewayLeanin.Config
import LlmGatewayLeanin.Error

/-!
# `LlmGatewayLeanin.Exchange`

The bounded finite exchange runner over the direct LeanIn client. It owns one dedicated carrier
executor, a bounded FIFO permit pool (`maxInFlight`) and one `LlmClientLeanin.Client` built from
the immutable deployment registry, gateway request limits and credential lookup. A permit is
reserved before a job is submitted; a full or stopped runner refuses before any credential lookup
or provider call. Each job runs exactly one `Client.runFinite` under the absolute exchange
deadline and publishes its single terminal result to the waiting handler; no exchange handle
escapes the runner and the client performs its own one terminal cleanup. Exchange failures map to
the closed sanitised gateway rows: credential-store failures to `provider_credential_failed`,
deadlines to `upstream_deadline_exceeded`, and every other failure to `upstream_failed`. A finite
provider error at a safe 4xx/5xx status other than 401/403 preserves only that status and a
bounded safe provider code-or-type, upstream 401/403 map to the gateway-side
`upstream_credential_failed` row, and every other non-success finite outcome stays
`upstream_failed`.
-/

namespace LlmGatewayLeanin

namespace Exchange

/-- Map a direct-client exchange error to a closed gateway error row without provider detail. -/
def mapClientError : LlmClientLeanin.ExchangeError → GatewayError
  | .credential _ => .providerCredentialFailed
  | .deadline => .upstreamDeadlineExceeded
  | _ => .upstreamFailed

/-- Whether an upstream status is a safe 4xx/5xx provider error status other than 401/403. -/
def isSafeProviderStatus (status : Nat) : Bool :=
  (400 ≤ status && status < 600) && status != 401 && status != 403

private def providerCode? (finite : LlmClientLeanin.FiniteResult) : Option String :=
  match finite.observation.outcome with
  | .providerError _ (some code) => some code
  | .providerError (some _) none =>
      match Llm.DeepSeek.parseFiniteSnapshot finite.body with
      | .ok snapshot =>
          Llm.DeepSeek.errorCodeOrType snapshot.errorEventCode snapshot.errorEventType
      | .error _ => none
  | _ => none

/-- Map a finite client result to either the success to relay or a closed sanitised gateway
error. A safe non-200 provider status other than 401/403 preserves the status with a generic
provider-shaped message/type and a bounded safe code-or-type; 401/403 map to the gateway-side
`upstream_credential_failed` row; every other non-success outcome maps to `upstream_failed`. -/
def mapFiniteResult (finite : LlmClientLeanin.FiniteResult) :
    Except GatewayError LlmClientLeanin.FiniteResult :=
  match finite.observation.outcome with
  | .success =>
      if finite.head.status == 200 then .ok finite else .error .upstreamFailed
  | .providerError (some status) _ =>
      if status == 401 || status == 403 then
        .error .upstreamCredentialFailed
      else if isSafeProviderStatus status then
        .error
          (.upstreamProviderError status
            (GatewayError.safeProviderCode (providerCode? finite)))
      else
        .error .upstreamFailed
  | _ => .error .upstreamFailed

private structure RunnerState where
  inFlight : Nat := 0
  stopped : Bool := false

/-- A bounded finite exchange runner: one carrier executor, one direct client and the permit
pool. The client is shared across jobs; each opened exchange has its own fresh standalone and
controls, and no handle escapes. -/
structure Runner where
  executor : LeanIn.Runtime.Executor 256
  carriers : LeanIn.Runtime.Carriers 256
  client : LlmClientLeanin.Client 256
  state : Std.Mutex RunnerState
  maxInFlight : Nat
  exchangeDeadlineMs : Nat

namespace Runner

private def safeCredentialStore (config : GatewayConfig) :
    Llm.Deployment.CredentialRef →
      IO (Except LlmClientLeanin.CredentialError Llm.DeepSeek.Credential) :=
  fun reference => do
    try
      config.credentialStore reference
    catch _ =>
      pure (.error .refused)

/-- Create a runner with its dedicated carrier executor, starting one carrier loop. -/
def new (config : GatewayConfig) : IO Runner := do
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers executor 1
  let clientConfig : LlmClientLeanin.ClientConfig := {
    deployments := config.deployments
    requestLimits := config.requestLimits
    streamLimits := {}
    finiteMaxResponseBytes := config.maxResponseBytes
    maxResponseBytes := config.maxResponseBytes
    credentialStore := safeCredentialStore config
    hooks := config.hooks
    clock := config.clock
    caFile := config.caFile
    serverName := config.serverName
    connectTimeout := Std.Time.Millisecond.Offset.ofNat config.connectTimeoutMs
    drainDeadlineMs := config.drainDeadlineMs
  }
  let client := LlmClientLeanin.Client.new executor clientConfig
  let state ← Std.Mutex.new ({} : RunnerState)
  pure {
    executor := executor
    carriers := carriers
    client := client
    state := state
    maxInFlight := config.maxInFlight
    exchangeDeadlineMs := config.exchangeDeadlineMs
  }

/-- Reserve one execution permit if the runner is accepting and below capacity. -/
def tryReserve (runner : Runner) : IO Bool :=
  runner.state.atomically do
    let current ← get
    if current.stopped || current.inFlight >= runner.maxInFlight then
      return false
    else do
      set { current with inFlight := current.inFlight + 1 }
      return true

/-- Release one previously reserved execution permit. -/
def release (runner : Runner) : IO Unit :=
  runner.state.atomically do
    let current ← get
    if current.inFlight == 0 then pure ()
    else set { current with inFlight := current.inFlight - 1 }

/-- Stop accepting new work and drain the runner's carrier executor. -/
def shutdown (runner : Runner) : IO Unit := do
  runner.state.atomically do
    let current ← get
    set { current with stopped := true }
  try
    LeanIn.Runtime.Carriers.stop runner.carriers
  catch _ => pure ()
  try
    LeanIn.Runtime.Carriers.join runner.carriers
  catch _ => pure ()

/-- Reserve a permit, submit exactly one finite exchange job to the runner executor, and await
its single terminal result on the calling pinned lane. A capacity refusal or spawn failure makes
no credential lookup and no provider call. -/
def exchange (runner : Runner) (input : Llm.Request.RequestInput) :
    LeanIn.Runtime.Pinned (Except GatewayError LlmClientLeanin.FiniteResult) := do
  let reserved ← LeanIn.Runtime.Pinned.liftIO (tryReserve runner)
  if !reserved then
    pure (.error .upstreamFailed)
  else do
    let channel ← LeanIn.Runtime.Pinned.liftIO
      (LeanIn.Task.Sync.Channel.new
        (Except GatewayError LlmClientLeanin.FiniteResult) 1)
    let outcomeRef ← LeanIn.Runtime.Pinned.liftIO
      (IO.mkRef (none : Option (Except GatewayError LlmClientLeanin.FiniteResult)))
    let deadlineMs := runner.exchangeDeadlineMs
    let job : LeanIn.Task.Async Unit := do
      let body : LeanIn.Task.Async Unit := do
        let result ← LlmClientLeanin.Client.runFinite runner.client input
          { deadlineMs := some deadlineMs }
        let mapped : Except GatewayError LlmClientLeanin.FiniteResult :=
          match result with
          | .ok finite => .ok finite
          | .error error => .error (mapClientError error)
        LeanIn.Task.Async.ofIO (outcomeRef.set (some mapped))
      let fin : LeanIn.Task.Async Unit := do
        let mapped ← LeanIn.Task.Async.ofIO do
          let outcome? ← outcomeRef.get
          let outcome := outcome?.getD (.error .upstreamFailed)
          release runner
          pure outcome
        let _ ← LeanIn.Task.Sync.Channel.send channel mapped
        pure ()
      LeanIn.Task.Async.«finally» body fin
    let spawned ← LeanIn.Runtime.Pinned.liftIO do
      try
        let _ ← LeanIn.Runtime.Handle.spawn
          (LeanIn.Runtime.handle runner.executor) .normal job
        pure true
      catch _ =>
        release runner
        pure false
    if !spawned then
      pure (.error .upstreamFailed)
    else do
      match ← LeanIn.Runtime.Pinned.awaitTask (LeanIn.Task.Sync.Channel.recv channel) with
      | .value result => pure result
      | .closed => pure (.error .upstreamFailed)
      | .empty => pure (.error .upstreamFailed)

end Runner

end Exchange

end LlmGatewayLeanin
