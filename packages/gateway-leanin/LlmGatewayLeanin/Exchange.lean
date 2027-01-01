import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Slot
import LeanIn.Task.Sync
import Std.Sync.Mutex
import LlmClientLeanin
import Llm.DeepSeek
import Llm.Instrumentation
import LlmGatewayLeanin.Config
import LlmGatewayLeanin.Error
import LlmGatewayLeanin.Delivery
import LlmGatewayLeanin.Handoff

/-!
# `LlmGatewayLeanin.Exchange`

The bounded exchange runner over the direct LeanIn client. It owns one dedicated carrier
executor, a bounded FIFO permit pool (`maxInFlight`), one `LlmClientLeanin.Client` built from the
immutable deployment registry, gateway request limits and credential lookup, and the per-exchange
handoff owner. A permit is reserved before a job is submitted; a full or stopped runner refuses
before any credential lookup or provider call.

The finite path runs exactly one `Client.runFinite` under the absolute exchange deadline and
publishes its single terminal result to the waiting handler; no exchange handle escapes the runner
and the client performs its own one terminal cleanup. The streaming path opens one exchange
handle on the runner executor and hands it to the gateway's per-exchange `Handoff` owner once the
upstream head is known. A background reaper and lazy claim/shutdown paths expire only their own
pending entries, cancel and reap the exchange once, release the permit once and emit the single
payload-free exchange record. Exchange failures map to the closed sanitised gateway rows:
credential-store failures to `provider_credential_failed`, deadlines to
`upstream_deadline_exceeded`, and every other failure to `upstream_failed`. A finite provider error
at a safe 4xx/5xx status other than 401/403 preserves only that status and a bounded safe
provider code-or-type, upstream 401/403 map to the gateway-side `upstream_credential_failed` row,
and every other non-success finite outcome stays `upstream_failed`.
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
  nextExchangeId : Nat := 0

/-- A bounded exchange runner: one carrier executor, one direct client, the permit pool and the
per-exchange handoff owner. The client is shared across jobs; each opened exchange has its own
fresh standalone and controls. -/
structure Runner where
  executor : LeanIn.Runtime.Executor 256
  carriers : LeanIn.Runtime.Carriers 256
  client : LlmClientLeanin.Client 256
  state : Std.Mutex RunnerState
  maxInFlight : Nat
  exchangeDeadlineMs : Nat
  clock : LeanIn.Runtime.Clock
  handoff : Handoff.HandoffOwner
  observer : Delivery.ExchangeObserver
  lifecycleHooks : Llm.Instrumentation.Hooks
  reaperStop : IO.Ref Bool
  reaperTask : IO.Ref (Option (_root_.Task (Except IO.Error Unit)))

namespace Runner

private def safeCredentialStore (config : GatewayConfig) :
    Llm.Deployment.CredentialRef →
      IO (Except LlmClientLeanin.CredentialError Llm.DeepSeek.Credential) :=
  fun reference => do
    try
      config.credentialStore reference
    catch _ =>
      pure (.error .refused)

/-- Release one previously reserved execution permit. -/
def release (runner : Runner) : IO Unit :=
  runner.state.atomically do
    let current ← get
    if current.inFlight == 0 then pure ()
    else set { current with inFlight := current.inFlight - 1 }

/-- Reserve one execution permit if the runner is accepting and below capacity. -/
def tryReserve (runner : Runner) : IO Bool :=
  runner.state.atomically do
    let current ← get
    if current.stopped || current.inFlight >= runner.maxInFlight then
      return false
    else do
      set { current with inFlight := current.inFlight + 1 }
      return true

/-- Allocate the next local gateway exchange id, unique per outbound submission. -/
def nextExchangeId (runner : Runner) : IO Nat :=
  runner.state.atomically do
    let current ← get
    set { current with nextExchangeId := current.nextExchangeId + 1 }
    return current.nextExchangeId

private def emitRecord (runner : Runner) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  try
    runner.observer {
      exchangeId := exchangeId
      observation := observation
      upstreamCompleted := observation.outcome == .success
      delivery := delivery
    }
  catch _ =>
    pure ()

/-- Emit a terminal record without releasing a permit (callers that still own the release). -/
def emitRecordOnly (runner : Runner) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit :=
  emitRecord runner exchangeId observation delivery

/-- Map a post-deposit delivery outcome to the closed gateway ingress-end outcome for a streaming
exchange. -/
def ingressOutcomeOfDelivery : Delivery.DeliveryOutcome → Llm.Instrumentation.IngressOutcome
  | .delivered => .completed
  | .closedEarly => .closedEarly
  | .limitBreach _ => .limitBreach
  | .deadline => .deadline
  | .notRun => .cancelled
  | .preCommitError | .failed => .failed

/-- Release the permit once, emit the terminal record and end the gateway ingress boundary once
for an exchange removed from the handoff owner or an exchange that was never deposited. The
ingress handle travels with the removed entry, so a repeated finalize or reap cannot end it a
second time. -/
private def finalizeRemoved (runner : Runner)
    (ingressHandle : Llm.Instrumentation.IngressHandle) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  release runner
  emitRecord runner exchangeId observation delivery
  Llm.Instrumentation.Hooks.runIngressEnd runner.lifecycleHooks ingressHandle
    { outcome := ingressOutcomeOfDelivery delivery, mode := some .stream }

/-- Remove an active claimed entry, release its permit once, emit its terminal record and end its
gateway ingress boundary. Only the first remove-and-finalize wins; a repeated finalize or a
finalize after shutdown reap is a no-op. -/
def finalizeClaimed (runner : Runner) (handoffId : Handoff.HandoffId) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  match ← Handoff.finish runner.handoff handoffId with
  | some entry => finalizeRemoved runner entry.ingressHandle exchangeId observation delivery
  | none => pure ()

/-- Remove an active entry and release its permit without a record when no observation could be
obtained. -/
def releaseClaimedOnly (runner : Runner) (handoffId : Handoff.HandoffId) : IO Unit := do
  match ← Handoff.finish runner.handoff handoffId with
  | some _ => release runner
  | none => pure ()

private def reapEntryAsync (runner : Runner) (entry : Handoff.Entry)
    (delivery : Delivery.DeliveryOutcome) : LeanIn.Task.Async Unit := do
  let _ ← LlmClientLeanin.ExchangeHandle.cancel entry.handle
  let observation ← LlmClientLeanin.ExchangeHandle.result entry.handle
  LeanIn.Task.Async.ofIO
    (finalizeRemoved runner entry.ingressHandle entry.exchangeId observation delivery)

private def spawnReapAsync (runner : Runner) (entry : Handoff.Entry)
    (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  try
    let _ ← LeanIn.Runtime.Handle.spawn (LeanIn.Runtime.handle runner.executor) .normal
      (reapEntryAsync runner entry delivery)
    pure ()
  catch _ =>
    pure ()

private def reapEntryBlocking (runner : Runner) (entry : Handoff.Entry)
    (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  let action : LeanIn.Task.EAsync IO.Error Unit :=
    LeanIn.Task.EAsync.ofAsync (reapEntryAsync runner entry delivery)
  let stopCell ← LeanIn.Task.Join.new (α := Unit)
  let stopToken ← LeanIn.Task.Cancel.new
  let stop : LeanIn.Task.Task Unit := { cell := stopCell, token := stopToken }
  let _ ← LeanIn.Runtime.Handle.submit (LeanIn.Runtime.handle runner.executor) stop action
  pure ()

/-- Reap every pending entry whose own handoff deadline passed, blocking until each exchange is
cancelled, observed and recorded once. Used by the independent reaper loop and shutdown. -/
private def reapExpiredNow (runner : Runner) : IO Unit := do
  let entries ← Handoff.reapExpired runner.handoff
  for entry in entries do
    try
      reapEntryBlocking runner entry .notRun
    catch _ =>
      pure ()

/-- Spawn reaps for every pending entry whose handoff deadline already passed; used as the lazy
reap on deposit without blocking the connection lane. -/
def reapExpiredAsync (runner : Runner) : IO Unit := do
  let entries ← Handoff.reapExpired runner.handoff
  for entry in entries do
    spawnReapAsync runner entry .notRun

private partial def reaperLoop (runner : Runner) : IO Unit := do
  if ← runner.reaperStop.get then
    pure ()
  else do
    try reapExpiredNow runner catch _ => pure ()
    IO.sleep 5
    reaperLoop runner

private def runOnRunnerAsync {α : Type} (runner : Runner)
    (action : LeanIn.Task.Async α) : LeanIn.Runtime.Pinned α := do
  let channel ← LeanIn.Runtime.Pinned.liftIO (LeanIn.Task.Sync.Channel.new α 1)
  let spawned ← LeanIn.Runtime.Pinned.liftIO do
    try
      let _ ← LeanIn.Runtime.Handle.spawn (LeanIn.Runtime.handle runner.executor) .normal do
        let value ← action
        let _ ← LeanIn.Task.Sync.Channel.send channel value
        pure ()
      pure true
    catch _ => pure false
  if !spawned then
    throw (.userError "the gateway runner executor refused streaming work")
  else
    match ← LeanIn.Runtime.Pinned.awaitTask (LeanIn.Task.Sync.Channel.recv channel) with
    | .value value => pure value
    | .closed => throw (.userError "the gateway runner channel closed")
    | .empty => throw (.userError "the gateway runner channel reported empty")

/-- Short bounded settle window used when downstream delivery stops: an upstream exchange whose clean
end is already in flight is allowed to settle first-wins before the exchange is cancelled. -/
def closeSettleGraceMs : Nat := 50

private def recoverClaimedAsync (runner : Runner) (entry : Handoff.Entry)
    (deliveryFor : Llm.Lifecycle.Observation → Delivery.DeliveryOutcome) :
    LeanIn.Task.Async Unit := do
  let slot ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Slot.new : IO (LeanIn.Task.Slot (Option Llm.Lifecycle.Observation)))
  let _ ← LeanIn.Task.Async.spawn (do
    let observation ← LlmClientLeanin.ExchangeHandle.result entry.handle
    LeanIn.Task.Async.ofIO do
      let _ ← LeanIn.Task.Slot.complete slot (some observation)
      pure ())
  let _ ← LeanIn.Task.Async.spawn (do
    let _ ← runner.clock.sleep (Std.Time.Millisecond.Offset.ofNat closeSettleGraceMs)
    LeanIn.Task.Async.ofIO do
      let _ ← LeanIn.Task.Slot.complete slot (none : Option Llm.Lifecycle.Observation)
      pure ())
  let chosen ← LeanIn.Task.Slot.await slot
  let observation ← match chosen with
    | some observation => pure observation
    | none => do
        let _ ← LlmClientLeanin.ExchangeHandle.cancel entry.handle
        LlmClientLeanin.ExchangeHandle.result entry.handle
  LeanIn.Task.Async.ofIO
    (finalizeClaimed runner entry.id entry.exchangeId observation (deliveryFor observation))

/-- Recover a claimed exchange whose downstream delivery stopped: wait a bounded settle window for
also an in-flight upstream clean end to win first, otherwise cancel the exchange once, and emit the
single terminal record with the observation-derived delivery outcome. -/
def recoverClaimed (runner : Runner) (entry : Handoff.Entry)
    (deliveryFor : Llm.Lifecycle.Observation → Delivery.DeliveryOutcome) :
    LeanIn.Runtime.Pinned Unit :=
  LeanIn.Runtime.Pinned.handle
    (runOnRunnerAsync runner (recoverClaimedAsync runner entry deliveryFor))
    (fun _ => pure ())

/-- Create a runner with its dedicated carrier executor and the independent handoff reaper. -/
def new (config : GatewayConfig) : IO Runner := do
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers executor 1
  let clientConfig : LlmClientLeanin.ClientConfig := {
    deployments := config.deployments
    requestLimits := config.requestLimits
    streamLimits := config.streamLimits
    finiteMaxResponseBytes := config.maxResponseBytes
    maxResponseBytes := config.maxResponseBytes
    credentialStore := safeCredentialStore config
    hooks := config.hooks
    lifecycleHooks := config.lifecycleHooks
    clock := config.clock
    caFile := config.caFile
    serverName := config.serverName
    connectTimeout := Std.Time.Millisecond.Offset.ofNat config.connectTimeoutMs
    drainDeadlineMs := config.drainDeadlineMs
  }
  let client := LlmClientLeanin.Client.new executor clientConfig
  let state ← Std.Mutex.new ({} : RunnerState)
  let handoff ← Handoff.new config.clock config.handoffDeadlineMs config.maxPendingHandoffs
  let reaperStop ← IO.mkRef false
  let reaperTaskRef ← IO.mkRef
    (none : Option (_root_.Task (Except IO.Error Unit)))
  let runner : Runner := {
    executor := executor
    carriers := carriers
    client := client
    state := state
    maxInFlight := config.maxInFlight
    exchangeDeadlineMs := config.exchangeDeadlineMs
    clock := config.clock
    handoff := handoff
    observer := config.onExchange
    lifecycleHooks := config.lifecycleHooks
    reaperStop := reaperStop
    reaperTask := reaperTaskRef
  }
  let task ← IO.asTask (reaperLoop runner) _root_.Task.Priority.dedicated
  reaperTaskRef.set (some task)
  pure runner

/-- Stop accepting new work, stop and join the reaper, reap every still-live pending or claimed
handoff entry once, then drain the runner's carrier executor. -/
def shutdown (runner : Runner) : IO Unit := do
  Handoff.stopAccepting runner.handoff
  runner.state.atomically do
    let current ← get
    set { current with stopped := true }
  runner.reaperStop.set true
  match ← runner.reaperTask.get with
  | some task =>
      try
        let _ ← IO.wait task
        pure ()
      catch _ => pure ()
  | none => pure ()
  let remaining ← Handoff.takeAll runner.handoff
  for entry in remaining do
    let delivery : Delivery.DeliveryOutcome :=
      match entry.phase with
      | .pending => .notRun
      | .claimed => .closedEarly
    try
      reapEntryBlocking runner entry delivery
    catch _ =>
      pure ()
  try
    LeanIn.Runtime.Carriers.stop runner.carriers
  catch _ => pure ()
  try
    LeanIn.Runtime.Carriers.join runner.carriers
  catch _ => pure ()

/-- Reserve a permit, submit exactly one finite exchange job to the runner executor, and await
its single terminal result on the calling pinned lane. A capacity refusal or spawn failure makes
no credential lookup and no provider call. -/
def exchange (runner : Runner) (input : Llm.Request.RequestInput)
    (parentIngress : Option Llm.Instrumentation.IngressHandle := none) :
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
          { deadlineMs := some deadlineMs, parentIngress := parentIngress }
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

/-- Open one streaming exchange handle on the runner executor, mapping pre-dispatch failures to
closed gateway errors. -/
def openStreaming (runner : Runner) (input : Llm.Request.RequestInput)
    (options : LlmClientLeanin.ExchangeOptions := {}) :
    LeanIn.Runtime.Pinned (Except GatewayError LlmClientLeanin.ExchangeHandle) :=
  LeanIn.Runtime.Pinned.handle
    (do
      let result ← runOnRunnerAsync runner
        (LlmClientLeanin.Client.openExchange runner.client input options)
      match result with
      | .ok handle => pure (.ok handle)
      | .error error => pure (.error (mapClientError error)))
    (fun _ => pure (.error .upstreamFailed))

/-- Await the upstream response head on the runner executor. -/
def awaitHead (runner : Runner) (handle : LlmClientLeanin.ExchangeHandle) :
    LeanIn.Runtime.Pinned (Except LlmClientLeanin.ExchangeError LlmClientLeanin.ResponseHead) :=
  LeanIn.Runtime.Pinned.handle
    (runOnRunnerAsync runner (LlmClientLeanin.ExchangeHandle.head handle))
    (fun _ => pure (.error .transportFailure))

/-- Pull one native upstream response chunk through the client exchange. -/
def next (runner : Runner) (handle : LlmClientLeanin.ExchangeHandle) :
    LeanIn.Runtime.Pinned (Except LlmClientLeanin.ExchangeError (Option ByteArray)) :=
  LeanIn.Runtime.Pinned.handle
    (runOnRunnerAsync runner (LlmClientLeanin.ExchangeHandle.next handle))
    (fun _ => pure (.error .transportFailure))

/-- Await the client's single terminal observation. -/
def result (runner : Runner) (handle : LlmClientLeanin.ExchangeHandle) :
    LeanIn.Runtime.Pinned Llm.Lifecycle.Observation :=
  runOnRunnerAsync runner (LlmClientLeanin.ExchangeHandle.result handle)

/-- First-wins cancellation of the client exchange, waiting for its one cleanup release. -/
def cancel (runner : Runner) (handle : LlmClientLeanin.ExchangeHandle) :
    LeanIn.Runtime.Pinned Unit :=
  LeanIn.Runtime.Pinned.handle
    (runOnRunnerAsync runner (LlmClientLeanin.ExchangeHandle.cancel handle))
    (fun _ => pure ())

/-- Cancel the exchange if still live and return its single terminal observation, or `none` when
the runner route is unavailable. -/
def observationOf (runner : Runner) (handle : LlmClientLeanin.ExchangeHandle) :
    LeanIn.Runtime.Pinned (Option Llm.Lifecycle.Observation) := do
  cancel runner handle
  LeanIn.Runtime.Pinned.handle
    (do
      let observation ← result runner handle
      pure (some observation))
    (fun _ => pure none)

/-- Reap an entry already removed by an expired claim from a pinned producer lane. -/
def reapExpiredClaim (runner : Runner) (entry : Handoff.Entry)
    (delivery : Delivery.DeliveryOutcome) : LeanIn.Runtime.Pinned Unit := do
  cancel runner entry.handle
  let observation ← result runner entry.handle
  LeanIn.Runtime.Pinned.liftIO
    (finalizeRemoved runner entry.ingressHandle entry.exchangeId observation delivery)

end Runner

end Exchange

end LlmGatewayLeanin
